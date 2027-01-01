# Node Configuration

A node is configured once, when `strato-up` (through `strato-setup`) creates its directory:

- **Command-line flags** set the node's settings.
- **A few environment variables** cover secrets, runtime tuning and optional app settings.

If the directory already exists, `strato-setup` ignores all flags and prints a warning. To change a flag, create a new node directory (see [Operations](operations.md#clean-restart)).

## Flags

Write flags as `--flag=value`, after the node directory:

```bash
strato-up mynode --network=helium --sslDir=/path/to/ssl --snapshot
```

### Common flags

| Flag | Default | Meaning |
|---|---|---|
| `--network` | `upquark` | Network to join: `upquark` (mainnet), `helium` (testnet) or `lithium` (local development, no bootnodes). See [Networks](../platform/networks.md). |
| `--sslDir` | *(empty)* | Directory holding `server.pem` and `server.key`. Setting it enables HTTPS on 443 and redirects HTTP to HTTPS. |
| `--localAuth` | `false` | Use the bundled identity provider (Ory Kratos and Hydra) and a node-local Vault instead of external Keycloak and the shared Vault. |
| `--httpPort` | `8081` | nginx HTTP port. |
| `--p2pPort` | `30303` | TCP port `strato-p2p` listens on; `ethereum-discover` advertises it to peers. With `--dockerMode=all` the `strato` container publishes it. |
| `--discoveryPort` | `30303` | UDP port `ethereum-discover` listens on, published the same way. |
| `--nodeHost` | *(the machine's host name)* | The node's public host name. The node URL, the auth cookie domain and, with `--localAuth`, the OpenID discovery URL are built from it. See [Host name](#host-name). |
| `--dockerMode` | `services` | What runs in Docker. `services`: only the service containers, the node processes run on the host under `convoke`. `all`: the node processes too, in a `strato` container of the generated `docker-compose.yml`; `strato-up` then starts and stops the compose project. See [Run from prebuilt images](prebuilt.md). |
| `--repoUrl` | *(empty)* | Registry prefix of the node's images in `docker-compose.yml`, for example `ghcr.io/strato-net/strato-platform/`. `strato-up --prebuilt` sets it. |
| `--vaultUrl` | `https://vault.strato.nexus/strato/v2.3` | Vault that holds the node key and user keys. Ignored with `--localAuth`, which uses the node-local Vault. |
| `--vaultTimeoutSec` | `12` | HTTP response timeout, in seconds, for Vault key and signature requests. |
| `--jsonrpc` | `true` | Run the Ethereum JSON-RPC server (`ethereum-jsonrpc`, port 8545) and expose it at `/rpc`. |
| `--role` | `node` | What the directory runs: `node` (everything), `core`, `api`, `validator` (a lite validator with only the chain processes, their stores and apex) or `api-node` (a full node without the app, SMD and Swagger docs). See [Validator mode](#validator-mode) and [API node](#api-node). |
| `--monitoring` | `true` | API node only: `false` drops the `prometheus` and `apex` containers, and with them `/health`. Refused with any other `--role`. See [API node](#api-node). |
| `--publicStratoRpc` | `false` | Allow the `strato_*` simulation and trace methods on the public `/rpc` endpoint. |
| `--generateKey` | `true` | During setup, create a node key in the Vault if none exists. When `false`, setup waits for the key to be inserted manually. |

### Snapshot flags

These flags are handled by `strato-up` itself and are not passed to `strato-setup`:

| Flag | Meaning |
|---|---|
| `--snapshot` | Restore the latest published snapshot for `--network` before starting. |
| `--snapshot=<timestamp>` | Restore a specific published snapshot. The timestamp format is `YYYYMMDD-HH:mm:ssZ`. |
| `--snapshot-source=<file-or-s3-uri>` | Restore from an explicit archive. Takes precedence over `--snapshot`. |

### Peer and transaction limits

| Flag | Default | Meaning |
|---|---|---|
| `--minPeers` | `10` | Peer count at which discovery stops looking for more peers. |
| `--maxConn` | `20` | Maximum number of P2P client connections. |
| `--connectionTimeout` | `120` | Seconds to tolerate a peer that isn't sending anything useful. |
| `--maxTxsPerBlock` | `500` | Maximum transactions in a block. |
| `--mempoolLivenessCutoff` | `60` | Maximum age, in seconds, of a transaction kept in the mempool. |
| `--txSizeLimit` | `2097152` | Maximum length of an RLP-encoded transaction, in bytes (2 MiB). |

### Consensus and VM flags

| Flag | Default | Meaning |
|---|---|---|
| `--blockstanbul_block_period_ms` | `1000` | Minimum delay between block creations. |
| `--blockstanbul_round_period_s` | `3600` | Seconds without progress before a forced PBFT round change. This is only a backstop, because a missed proposal is detected within seconds. |
| `--blockstanbul_max_timestamp_drift_s` | `15` | Seconds a proposed block's timestamp may run ahead of this node's clock before the node refuses to vote for it. Local policy, not consensus; see [Consensus](../platform/consensus.md#block-timestamps). |
| `--stakingActivationBlock` | `-1` | Block from which stake-weighted proposer selection applies. `-1` means the network default. Every node of a network must agree, so don't override it on a public network. |
| `--svmTrace` | `false` | Verbose SolidVM logging. |
| `--sqlDiff` | `true` | Write account state and storage to the SQL database. |
| `--disableSqlIndexing` | `false` | Skip constructing SQL indexing messages in vm-runner, including state diffs, pending transactions, balance/nonce updates and receipt indexing payloads. Keep blocks and best-block updates for Redis. |
| `--disableCirrusIndexing` | `false` | Skip constructing Cirrus actions and code-collection messages in vm-runner. Keep transaction results. |
| `--shadowConsensusFromState` | `false` | Passed on to vm-runner. Before the consensus-from-state fork, once staking is active, also read governance's validators and weights after every block and log a warning wherever they would have given a different validator set or weights than the block's events. Only helium blocks 250,000 to 1,199,999 and forktest blocks below 10,000 are affected. It costs 1 + 2n governance storage reads per block (n validators) and changes nothing that is written to the chain. |

For how the consensus settings are used, see [Consensus](../platform/consensus.md).

## ethconf.yaml

`strato-setup` writes the resolved configuration to `mynode/.ethereumH/ethconf.yaml` and makes it read-only. This file is the node's single source of truth:

- The node processes read it directly.
- It is mounted read-only into the containers at `/config/ethconf.yaml`.

Main sections:

| Section | Contains |
|---|---|
| `networkConfig` | `network`, `role` (what the directory was set up as, `node` unless `--role` was given), `networkID`, `chainId`, `httpPort`, `txSizeLimit`, `blockPeriodMs`, `roundPeriodS`, `maxTimestampDriftS`, and the staking activation settings |
| `urlConfig` | `nodeUrl` (from the host name), `vaultUrl`, `vaultTimeoutSec`, `cookieRealm` |
| `p2pConfig`, `discoveryConfig` | Peer limits and timeouts |
| `quarryConfig` | Block building: `maxTxsPerBlock`, `mempoolLivenessCutoff` |
| `sqlConfig`, `cirrusConfig`, `redisBlockDBConfig` | Database connections |
| `apiConfig` | `strato-api` port (`3000`) and bind address |
| `vmConfig` | `sqlDiff`, plus the transaction-simulation setting `simMaxConcurrent` (default `8`) |

### Node directory layout

| Path | Contents |
|---|---|
| `.ethereumH/` | `ethconf.yaml` and the node's chain databases |
| `secrets/` | `postgres_password`, `oauth_credentials.yaml`, `ssl/` (copied certificate and key); with `--localAuth`, also `vault_password` and the local-auth secrets |
| `docker-compose.yml` | The generated container definitions, pinned to the image tags of the build that created the node |
| `commands.txt` | The node processes `convoke` runs, with their runtime flags |
| `genesis.json` | The genesis block |
| `postgres/`, `redis/`, `jlog/`, `prometheus/` | Data. `jlog/` holds the embedded streaming log. |
| `logs/` | Process and container logs (see [Operations](operations.md#logs)) |

## Environment variables

All environment variables are optional.

| Variable | Read by | Effect |
|---|---|---|
| `postgres_password` | `strato-setup` | Postgres password for a new node. By default a random 32-character password is generated. |
| `STRATO_SEQUENCER_RTS`, `STRATO_VMRUNNER_RTS` | `strato-setup` | Replace the computed GHC runtime flags for `strato-sequencer` / `vm-runner`. The value is placed verbatim between `+RTS` and `-RTS`. |
| `STRATO_LOGROTATE_INTERVAL_SEC` | `strato-logrotate` | Seconds between rotation runs (default `600`). |
| `STRATO_LOGROTATE_MAX_SIZE` | `strato-logrotate` | Rotate early when a log exceeds this size (default `100M`). |
| `STRATO_LOGROTATE_MIN_SIZE` | `strato-logrotate` | Leave logs smaller than this alone at the daily rotation (default `10M`). |
| `STRATO_LOGROTATE_RETENTION_DAYS` | `strato-logrotate` | Delete rotated logs older than this (default `7`). |
| `STRATO_SNAPSHOT_BUCKET` | `strato-snapshot` | Snapshot bucket (default `strato-snapshots`). |
| `STRATO_SNAPSHOT_REGION` | `strato-snapshot` | Bucket region used to build the download URL (default `us-east-1`). |
| `STRATO_SNAPSHOT_WORKDIR` | `strato-snapshot` | Extraction directory (default `./.snapshot-work`). |
| `STRATO_SNAPSHOT_DOWNLOAD_DIR` | `strato-snapshot` | Download cache (default `./.snapshot-downloads`). |
| `LOCAL_AUTH_ADMIN_USERNAME` | `strato-up`, `strato-user-add` | First admin username with `--localAuth` (default `admin`). |
| `OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET` | `strato-setup` | With `--localAuth` only: fixed client credentials for the local identity provider. Random values are generated otherwise. |
| `RPC_RATE_LIMIT_PER_IP` | `nginx` | Requests per second `/rpc` accepts from one client address (default `25`). Requests over the limit get HTTP 429. |
| `RPC_RATE_LIMIT_TOTAL` | `nginx` | Requests per second `/rpc` accepts from all clients together (default `200`). |

Where these variables take effect:

- **`strato-setup` variables** matter only when a node directory is created.
- **`strato-logrotate` variables** are read at runtime, so set them in the environment you run `strato-up` from. With `--dockerMode=all` they reach the `strato` container the way the app variables do below, so give them on every `strato-up`.
- **`nginx` variables** reach the `nginx` container the same way, and the container reads them when it is created. To change a limit, run `strato-down`, then `strato-up` with the new values.
- **App variables:** the generated `docker-compose.yml` also passes app settings through from your environment, such as the `RPC_URL_*` external-chain RPC endpoints. Docker Compose substitutes them each time the containers start, so pass the same variables on every `strato-up`.

## Host name

`strato-setup` builds the node URL (`urlConfig.nodeUrl`), the auth cookie domain (`urlConfig.cookieRealm`) and, with `--localAuth`, the OpenID discovery URL from one host name: `--nodeHost`, or the machine's `hostname` when the flag is not given. The name has to meet two rules:

- **Without `--sslDir`, no dot.** The node processes accept a plain-HTTP discovery URL only for `localhost` or a single-label name such as `stratonode`. A dotted name such as `node.example.com` needs `--sslDir` and a certificate the browsers and the node processes trust.
- **Resolvable from the host and the browsers.** The name must resolve to the machine on the machine itself (DNS or `/etc/hosts`) and from every browser that uses the node. The containers need no DNS for it: the generated `docker-compose.yml` aliases it to the Docker host gateway, so they reach nginx through the host's published port.

## Local auth mode

`--localAuth` makes the node self-contained for identity:

- **Identity provider.** A `local-auth` container runs Ory Kratos (users and passwords) and Ory Hydra (OAuth2 and OIDC). nginx serves it under `/auth/`.
- **Vault.** A node-local Vault (`blockapps-vault-wrapper-server`, port 8093) runs as a host process. nginx exposes it at `/vault/`. The node's `vaultUrl` points there instead of the shared Vault.
- **Secrets.** `strato-setup` generates the Vault password, the Hydra and Kratos secrets, and the OAuth client credentials into `secrets/`. `strato-login` is not needed.
- **First admin.** On the first `strato-up`, the admin user and the node's operator key are created together from a BIP-39 recovery phrase.
- **More users.** Add users with `strato-user-add` (see [Operations](operations.md#add-users-local-auth)).

Without `--sslDir`, the machine's host name must be a single label (no dot): the node processes accept a plain-HTTP discovery URL only for `localhost` or an unqualified name. That name must resolve to the host on the machine itself and from the browsers that use the node, through DNS or an `/etc/hosts` entry; inside the containers, nginx reaches the identity provider by its container name, so the name does not need to resolve there. With a dotted name, `--sslDir` and a certificate the browsers and the node processes trust are required.

!!! warning "Local-auth keys live only in the node directory"
    With `--localAuth`, the node key and user keys are stored in the node's own Postgres `oauth` database. Snapshots never include that database, so removing the node directory deletes the keys. To recover them, keep the recovery phrases.

## Validator mode

`--role=validator` sets up a lite validator: a node that takes part in consensus and does nothing else.

```bash
make validator   # the executables plus the apex and prometheus images, nothing else
strato-up myvalidator --role=validator --network=helium --snapshot
```

What runs:

| Host processes | Containers |
|---|---|
| `ethereum-discover`, `strato-p2p`, `strato-sequencer`, `vm-runner`, `strato-indexer`, `strato-network-monitor`, `strato-logrotate` | `postgres`, `redis`, `prometheus`, `apex` |

What doesn't: the app, SMD, nginx, PostgREST, Swagger docs, `slipstream` (so no `cirrus` database, which is most of a full node's disk), `strato-api` and `ethereum-jsonrpc`. The indexer keeps the SQL block index, the block and transaction tables of the `eth` database that `strato-p2p` serves peers from and `vm-runner` starts from, and no account state: `vm-runner` neither mirrors state into SQL nor publishes the balance and nonce updates that stand in for the mirror elsewhere (`--publishAddressState=false`), so `address_state_ref` stays empty. It does not publish the `vmevents` stream either: nothing would read it, and JLog only trims what a reader has passed.

- **Identity.** The node key still comes from the Vault, so [store your OAuth credentials](install.md#4-store-your-oauth-credentials) first. `--localAuth` is refused.
- **Snapshots.** `--snapshot` restores the chain state, Redis, JLog and the `eth` database; only the cirrus dump is skipped (`strato-snapshot restore --databases eth`).
- **Monitoring.** apex serves `/health` and `/status` on port 80 over plain HTTP, so the network monitor can watch the validator: register it there as protocol `http` with host `<host>`. Port 80 is one of the few a CDN such as Cloudflare proxies, so the endpoint can sit behind one. There is no nginx and no TLS on a validator, and port 80 serves apex alone: `/health`, `/status`, `/_ping` and the Prometheus `/metrics`. apex registers neither its `/user` key endpoint nor the SMD socket rooms on a validator, and there is no `/rpc`. `/health` carries only public data (block, PBFT view, node address, health flags), but restrict the port to the monitor's address all the same. `strato-ps` shows the sync position locally.
- **Ports.** 30303 (TCP and UDP) for peers, or `--p2pPort` and `--discoveryPort`, and 80 for the monitor.
- **Resources.** The host still needs the validator minimum of 8 GB of RAM. What you save is Cirrus's disk and the app's memory; the `eth` block tables (a few GB) stay.
- **Changing your mind.** The role is fixed when the directory is created, like every other flag. To turn a validator into a full node, create a new directory.

## API node

`--role=api-node` sets up a full node without the services that only serve people. It syncs and serves the chain and every API, and runs no app, SMD or Swagger docs.

```bash
make api-node    # the executables plus the nginx, apex, prometheus and postgrest images; add local-auth for --localAuth
strato-up myapinode --role=api-node --network=helium --sslDir=/path/to/ssl --snapshot
```

What runs:

| Host processes | Containers |
|---|---|
| The same as a full node: `ethereum-discover`, `strato-p2p`, `strato-sequencer`, `vm-runner`, `strato-indexer`, `slipstream`, `strato-api`, `ethereum-jsonrpc`, `strato-network-monitor`, `strato-logrotate` | `postgres`, `redis`, `nginx`, `postgrest`, `prometheus`, `apex` |

What doesn't: `app-backend`, `app-ui`, `smd` and `docs`. Everything the APIs depend on stays. `slipstream` and PostgREST stay because transaction results, `eth_getLogs` and `/cirrus/search` come from Cirrus. nginx stays because it terminates TLS, checks the caller's token on every API route, rate-limits and guards `/rpc`. `prometheus` and `apex` stay because they produce `/health`.

What answers:

| Path | Response |
|---|---|
| `/strato-api/`, `/bloc/v2.2/`, `/rpc`, `/cirrus/search/`, `/health`, `/apex-api/`, `/metrics` | As on a full node |
| `/` (after its usual redirect to `/dashboard/`), `/smd/` | 404, or a redirect when `--appUrl` or `--smdUrl` is given |
| `/docs/` | 502 (a browser is sent through the login first, as on a full node) |

- **`--monitoring=false`** drops `prometheus` and `apex`, for operators who scrape the node processes themselves. `/health` and `/apex-api/` then answer 502, and the network monitor cannot watch the node. The flag is refused with any other `--role`.
- **Identity, snapshots, ports.** As on a full node: the node key comes from the Vault, `--snapshot` restores the chain state and the `eth` and `cirrus` databases, and the node listens on the peer ports (30303, or `--p2pPort` and `--discoveryPort`), `--httpPort` and 443.
- **`--localAuth`** works as on a full node: the `local-auth` container and the node-local Vault are added, nginx serves `/auth/` and `/vault/`, and the first `strato-up` creates the admin user. The login pages come from the `local-auth` container, so they do not need the app; after a browser login the user lands on `/`, which answers 404 unless `--appUrl` is set. See [Local auth mode](#local-auth-mode).
- **Resources.** An API node needs the same host as a full node. On a testnet node, the app, SMD and docs containers use about 170 MB of memory between them and prometheus and apex about 350 MB more, while Postgres, Redis, `vm-runner` and `strato-p2p` use several GB and Cirrus is the disk. What you get is a faster build and fewer containers, not a smaller machine.

## JSON-RPC and the STRATO RPC extensions

- **JSON-RPC server.** `--jsonrpc` (on by default) starts `ethereum-jsonrpc` and exposes it through nginx at `/rpc`.
- **Guarded methods.** On that public route, nginx rejects every `strato_*` method with HTTP 403. These are the simulation, trace and proof extensions. Standard `eth_*` methods and `debug_traceBlockByHash` are allowed.
- **Rate limits.** nginx accepts 25 requests per second from one client address on `/rpc` and 200 per second from all clients together, and answers HTTP 429 above that. Set `RPC_RATE_LIMIT_PER_IP` and `RPC_RATE_LIMIT_TOTAL` to change the limits (see [Environment variables](#environment-variables)).
- **Opening them up.** Start the node with `--publicStratoRpc=true` to allow the `strato_*` methods on `/rpc`. Bloc's transaction simulation endpoint is not affected by this flag.
- **Turning JSON-RPC off.** Start the node with `--jsonrpc=false` to remove the process and the `/rpc` route.

For the method reference, see [JSON-RPC](../reference/json-rpc.md).

## SSL

With `--sslDir`, `strato-setup` copies `server.pem` and `server.key` into `mynode/secrets/ssl/`, which is mounted into the nginx container.

nginx then does the following:

- It listens on 443 with TLS 1.2 and 1.3.
- It redirects requests on `--httpPort` to HTTPS.

Docker publishes both the HTTP port and 443.

Without `--sslDir`, the node serves plain HTTP on `--httpPort` only. Don't use that for a public node.
