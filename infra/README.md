# Infrastructure

AWS infrastructure for STRATO deployments, as CDK apps. Each directory has
its own README.

| Directory | What it is |
| --- | --- |
| [ha-node](ha-node/README.md) | The high-availability STRATO deployment: one node split into a data plane, core cells, an API tier and an app tier, with `scripts/ha.sh` to deploy one environment. [ha-node/TOPOLOGY.md](ha-node/TOPOLOGY.md) draws one environment. |
| [node-failover](node-failover/README.md) | For full STRATO nodes behind one load balancer: a function that moves the weight off a failed node. |
