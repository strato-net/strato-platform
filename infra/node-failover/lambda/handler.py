"""Keeps one healthy STRATO node active behind a load balancer that forwards to one target group per node.

A run lasts a minute: it reads which target group has the weight, then asks every node's /health
every few seconds. When the active node stays bad, the weight moves to a healthy node on the same
STRATO version; when there is none, nothing moves and a critical alert goes out.
"""
import json
import os
import ssl
import threading
import time
import urllib.request

import boto3
from botocore.config import Config

LISTENER_ARN = os.environ["LISTENER_ARN"]
TOPIC_ARN = os.environ["TOPIC_ARN"]
STATE_PARAM = os.environ["STATE_PARAM"]
ENV_NAME = os.environ["ENV_NAME"]
PROBE_SECONDS = int(os.environ["PROBE_SECONDS"])  # the nodes are asked this often
FAIL_PROBES = int(os.environ["FAIL_PROBES"])  # answers in a row that are missing or not HEALTHY before acting
REPEAT_SECONDS = int(os.environ["REPEAT_SECONDS"])  # a standing "not switched" alert repeats this often
ANSWER_SECONDS = 3  # a node that has not sent its whole answer by then counts as DOWN
STATE_BYTES = 4096  # the most a standard parameter holds

elbv2 = boto3.client("elbv2")
ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")
# An alert that fails is tried again by the next run, so one short attempt is enough and a slow
# SNS cannot eat the time the run needs for probing and saving its state.
sns = boto3.client("sns", config=Config(connect_timeout=2, read_timeout=3, retries={"total_max_attempts": 1}))

# A node is asked by its IP address, as the load balancer's health check asks it, so the
# certificate cannot match and is not checked: an answer is as trustworthy as the network path.
TLS = ssl._create_unverified_context()

ICONS = {"SWITCHED": ":warning:", "CRITICAL": ":rotating_light:", "RESOLVED": ":white_check_mark:"}

# The probe still running for each node and address, kept across rounds and warm invocations.
asking = {}


def name(target_group_arn):
    return target_group_arn.split("/")[1]


def forward():
    (action,) = elbv2.describe_listeners(ListenerArns=[LISTENER_ARN])["Listeners"][0]["DefaultActions"]
    return action["ForwardConfig"]


def weighted(config):
    return {name(t["TargetGroupArn"]): t["Weight"] for t in config["TargetGroups"]}


def address(target_group_arn):
    """Where the target group's one node listens, or None when it has no node or the node no public
    address (stopped). An AWS API error fails the run instead: it says nothing about the node."""
    try:
        (group,) = elbv2.describe_target_groups(TargetGroupArns=[target_group_arn])["TargetGroups"]
        (health,) = elbv2.describe_target_health(TargetGroupArn=target_group_arn)["TargetHealthDescriptions"]
        instance = ec2.describe_instances(InstanceIds=[health["Target"]["Id"]])["Reservations"][0]["Instances"][0]
        return f"{group['Protocol'].lower()}://{instance['PublicIpAddress']}:{health['Target']['Port']}"
    except (ValueError, IndexError, KeyError) as error:
        print(f"{name(target_group_arn)}: {error!r}")
        return None


def probe(url):
    """What a node says about itself; DOWN when it does not answer."""
    try:
        with urllib.request.urlopen(f"{url}/health", timeout=ANSWER_SECONDS, context=TLS) as response:
            body = json.load(response)
        return {"status": body.get("healthStatus") or "UNKNOWN", "version": body.get("version")}
    except Exception as error:
        return {"status": "DOWN", "version": None, "error": repr(error)}


def probe_all(urls):
    """Every node's answer, asked at once. urlopen's timeout bounds each socket read, not the whole
    answer, so a node still sending at the deadline counts as DOWN. Its thread is left to finish on
    its own: it is a daemon, nothing waits for it and its late answer is dropped. Until it finishes
    the node is not asked again and stays DOWN, so a node holds at most one thread and socket."""
    answers = {}

    def ask(node, url):
        answers[node] = probe(url)

    threads = []
    for node, url in urls.items():
        if (node, url) in asking and asking[node, url].is_alive():
            continue
        asking[node, url] = threading.Thread(target=ask, args=(node, url), daemon=True)
        asking[node, url].start()
        threads.append(asking[node, url])
    deadline = time.monotonic() + ANSWER_SECONDS
    for thread in threads:
        thread.join(max(0, deadline - time.monotonic()))
    late = {"status": "DOWN", "version": None, "error": f"no whole answer within {ANSWER_SECONDS} s"}
    return {node: answers.get(node, late) for node in urls}


def send(alert):
    """Publishes the alert; False when it could not be sent."""
    kind, _, text = alert.partition(": ")
    title = f"{ICONS[kind]} {kind} | {ENV_NAME} node failover"
    # The shape AWS Chatbot renders in Slack; plain text on a topic is dropped by it.
    message = {
        "version": "1.0",
        "source": "custom",
        "content": {"textType": "client-markdown", "title": title, "description": text},
        "metadata": {"enableCustomActions": False},
    }
    try:
        sns.publish(TopicArn=TOPIC_ARN, Subject=title, Message=json.dumps(message))
        return True
    except Exception as error:
        print(f"alert not sent: {error!r}")
        return False


def save(state, unsent):
    """Writes the state with the alerts not sent yet and returns those kept: the oldest are dropped
    while the whole does not fit in the parameter."""
    while True:
        record = json.dumps({**state, "unsent": unsent} if unsent else state)
        if not unsent or len(record.encode()) <= STATE_BYTES:
            break
        print(f"no room in the state, dropped: {unsent[0]}")
        unsent = unsent[1:]
    ssm.put_parameter(Name=STATE_PARAM, Value=record, Type="String", Overwrite=True)
    return unsent


def decide(state, active, nodes, now):
    """The new state, the node to switch to (or None) and the alert to send (or None).

    state keeps: active (the node with the weight), version (the active node's, from its last
    HEALTHY answer), bad (probes in a row it was not HEALTHY), alerted (when the standing alert
    last went out), good (probes in a row it was HEALTHY since then).
    """
    if state.get("active") != active:  # first run, or the weight was moved by hand: follow it quietly
        state = {"active": active}
    node = nodes[active]
    if node["status"] == "HEALTHY":
        healthy = {"active": active, "version": node["version"]}
        if "alerted" not in state:
            return healthy, None, None
        # A node that fails on and off stays alerted, so its alert repeats only every REPEAT_SECONDS.
        good = state.get("good", 0) + 1
        if good < FAIL_PROBES:
            return {**healthy, "alerted": state["alerted"], "good": good}, None, None
        return healthy, None, f"RESOLVED: active node {active} is HEALTHY again."

    state = {**state, "bad": state.get("bad", 0) + 1}
    state.pop("good", None)
    if state["bad"] < FAIL_PROBES:
        return state, None, None

    version = state.get("version")
    summary = "\n".join(
        f"• {n}: *{x['status']}* {x['version'] or 'version unknown'}" for n, x in sorted(nodes.items())
    )
    for standby, x in sorted(nodes.items()):
        if standby != active and x["status"] == "HEALTHY" and version and x["version"] == version:
            alert = f"SWITCHED: active node {active} is {node['status']}, the weight moved to *{standby}*.\n{summary}"
            return {"active": standby, "version": version}, standby, alert

    if now - state.get("alerted", 0) < REPEAT_SECONDS:
        return state, None, None
    alert = (
        f"CRITICAL: active node {active} is {node['status']} and no other node is HEALTHY on its version "
        f"({version or 'unknown'}). *Not switched.*\n{summary}"
    )
    return {**state, "alerted": now}, None, alert


def handler(event, context):
    started = time.time()
    before = forward()
    with_weight = [name(t["TargetGroupArn"]) for t in before["TargetGroups"] if t["Weight"] > 0]
    if len(with_weight) != 1:
        print(f"{len(with_weight)} target groups have weight: leaving the listener alone")
        return
    (active,) = with_weight
    urls = {name(t["TargetGroupArn"]): address(t["TargetGroupArn"]) for t in before["TargetGroups"]}
    state = json.loads(ssm.get_parameter(Name=STATE_PARAM)["Parameter"]["Value"])
    # Alerts not sent yet, kept with the state. One is published per probe, and none for the rest
    # of the run once SNS has failed: the next run tries again. So SNS can hold up the probing by
    # one short attempt per probe at most, and a failing SNS only once a run.
    unsent = state.pop("unsent", [])
    sns_up = True

    for tick in range(60 // PROBE_SECONDS):
        time.sleep(max(0, started + tick * PROBE_SECONDS - time.time()))
        if time.time() - started >= 60:  # slow probes: the next run goes on from the saved state
            break
        nodes = probe_all(urls)
        old = state
        state, switch_to, alert = decide(old, active, nodes, int(time.time()))
        if state == old and not alert and not (unsent and sns_up):
            continue
        print(json.dumps({"active": active, "nodes": nodes, "state": state, "switchTo": switch_to}))
        if (switch_to or alert) and weighted(forward()) != weighted(before):
            print("the listener changed during the run: leaving it to the next run")
            return

        if switch_to:
            weights = [
                {"TargetGroupArn": t["TargetGroupArn"], "Weight": int(name(t["TargetGroupArn"]) == switch_to)}
                for t in before["TargetGroups"]
            ]
            # Target group stickiness goes off: it would keep clients on the failed node.
            before, active = {"TargetGroups": weights, "TargetGroupStickinessConfig": {"Enabled": False}}, switch_to
            elbv2.modify_listener(
                ListenerArn=LISTENER_ARN, DefaultActions=[{"Type": "forward", "ForwardConfig": before}]
            )
        if alert:
            # Saved before it is published, so neither a switch nor its alert depends on SNS.
            try:
                unsent = save(state, unsent + [alert])
            except Exception:
                if switch_to:  # unrecorded, the moved weight looks like a manual move to the next run
                    send(alert)
                raise
        if unsent and sns_up:
            sns_up = send(unsent[0])
            if sns_up:
                unsent = unsent[1:]
        unsent = save(state, unsent)
    if not sns_up:  # counts as a failed run, so the -failing alarm sees alerts that keep failing
        raise RuntimeError(f"{len(unsent)} alerts not sent yet: {unsent}")
