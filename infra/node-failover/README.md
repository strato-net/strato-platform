# Node failover

CDK app for full STRATO nodes that share one Application Load Balancer, one
target group per node, where exactly one target group has weight 1 and the
others 0. It is not part of an HA environment and `scripts/ha.sh` does not
deploy it.

`node-failover-<env>` is a Lambda function that starts every minute and runs
for most of it, one run at a time. It reads which target group has the weight,
asks every node's `/health` on the node's public address, with its target
group's protocol and port, every `probeSeconds` (default 5), and moves the
weight when the active node stays bad. With the defaults a node
that stops answering is replaced 10 to 18 seconds later.

## Rules

- A node is good when `/health` answers with `healthStatus: HEALTHY`.
- The answer is not authenticated: a node is asked by its address and its
  certificate is not checked, as the load balancer's own health check does not
  check it. Someone on the network path between the function and a node could
  fake an answer; requests still reach only the registered nodes.
- The active node has failed after `failProbes` probes in a row (default 3)
  that got no whole answer within 3 seconds or an answer other than `HEALTHY`. One
  `HEALTHY` answer resets the count.
- The weight moves only to a node that is `HEALTHY` and reports the same
  `version` as the active node did in its last `HEALTHY` answer. With several
  such nodes the first target group by name is taken.
- With no such node nothing moves. That includes an active node that has not
  been `HEALTHY` since it got the weight: it has no such version yet.
- A switch also turns off target group stickiness on the listener, if it was
  on: it would keep clients on the failed node until their cookie expires.
- The weight never moves back by itself.
- A listener with no weight, or with weight on more than one target group, is
  left alone.
- A run reads the weights when it starts and again before it switches or
  alerts. Weights changed in between are left to the next run.

## Alerts

Every alert goes to the topic of `-c topicArn`, in the shape AWS Chatbot
renders in Slack.

| Alert | When |
| --- | --- |
| `SWITCHED` | The function moved the weight. |
| `CRITICAL` | The active node has failed and no other node is `HEALTHY` on its version. Repeats every `repeatSeconds` (default 900) while that lasts. |
| `RESOLVED` | The active node has answered `HEALTHY` `failProbes` times in a row after a `CRITICAL`. A node that fails on and off gets no `RESOLVED` and its `CRITICAL` repeats only every `repeatSeconds`. |

A standby node that is down or on another version raises nothing while the
active node is good. An alert is saved in the state before it is published; one
that cannot be published stays there and the next run tries again. Alerts go
out one per probe, and none for the rest of a run after one has failed, so SNS
cannot hold up the probing. When the waiting alerts no longer fit in the
parameter's 4 KB, the oldest are dropped. A run in which an alert could not be
published counts as failed. Two alarms report to the same topic:
`node-failover-<env>-failing` when the function fails five minutes in a row,
and `node-failover-<env>-not-running` when it has not run for five minutes or
more, and again when it runs.

## Switching by hand

Change the weights on the listener as before. The function sees that the
weight sits elsewhere than where it last saw it, takes the new node as the
active one and sends nothing. This is the release procedure: upgrade a
standby node, move the weight to it, upgrade the others.

To stop the function for a while, disable its schedule, and enable it again
afterwards. `-not-running` reports a few minutes after the schedule is
disabled, and reports OK once it is enabled again:

```sh
aws events disable-rule --name node-failover-<env>
aws events enable-rule --name node-failover-<env>
```

## State

Parameter `/node-failover/<env>/state` holds the active node, its version, the
count of bad probes, the time of the last `CRITICAL` and, after it, the count
of `HEALTHY` probes, and the alerts not sent yet. Whenever that
changes, the function logs what every node answered to
`/aws/lambda/node-failover-<env>`.

## Deploy

```sh
cd node-failover && npm ci
npx cdk deploy -c envName=testnet \
  -c listenerArn=arn:aws:elasticloadbalancing:... \
  -c topicArn=arn:aws:sns:...
```

On the first deploy `-not-running` reports once, and reports OK after the
first run, a few minutes later.

Optional: `-c probeSeconds=5 -c failProbes=3 -c repeatSeconds=900`.
`probeSeconds` divides the minute and is longer than a probe: 4, 5, 6, 10, 12,
15, 20, 30 or 60. `failProbes` is a whole number from 1 to 60, `repeatSeconds`
from 60 to 86400.
