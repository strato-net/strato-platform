# STRATO Ethereum Deployment

Modular Hardhat setup for deploying STRATO contracts to Ethereum networks with UUPS upgradeable proxy support.

## Quick Start

1. **Install dependencies:**

   ```bash
   npm install
   ```

2. **Setup environment:**

   ```bash
   cp env.example .env
   # Edit .env with your actual values
   ```

3. **Compile contracts:**

   ```bash
   npm run compile
   ```

4. **Deploy to Sepolia testnet:**
   ```bash
   CONTRACT_NAME=DepositRouter INIT_PARAMS='["0xYOUR_PERMIT2", "0xYOUR_GNOSIS_SAFE", "0xYOUR_OWNER"]' npm run deployWithProxy:sepolia
   ```

## Network-driven deployment

Set `DEPLOY_ENV` to `testnet` or `prod` and `NETWORK` to `ethereum`, `base`,
`linea`, `robinhood`, or `hyperevm`. HyperEVM has no supported testnet target,
so `DEPLOY_ENV=testnet NETWORK=hyperevm` fails before invoking Hardhat.

```bash
export DEPLOY_ENV=testnet NETWORK=base
```

Deploy or preview the EAB vault/router pair:

```bash
npm run network:deploy-external -- --rollout-dir "$ROLLOUT_DIR"
```

```bash
npm run network:deploy-external -- --rollout-dir "$ROLLOUT_DIR" --execute
```

Deploy a native representation proxy or implementation using the existing
`CONTRACT_NAME`, `INIT_PARAMS`, and `PRIVATE_KEY` environment variables:

```bash
CONTRACT_NAME=StratoNativeRepresentationBridge INIT_PARAMS='["0xSAFE_ADDRESS"]' npm run network:deploy-proxy
```

### Native refund-safety upgrade cutover

Before upgrading an existing `StratoNativeRepresentationBridge` to a version
that stores redemption commitments, pause redemptions and complete a read-only
reconciliation proving that no pre-upgrade redemption can still require a
refund. Every pre-upgrade redemption must be permanently settled or already
refunded on both STRATO and the external chain; an empty UI queue alone is not
sufficient evidence.

Do not upgrade while any pre-upgrade redemption remains refundable. Historical
redemption IDs have no stored commitment and are intentionally non-refundable
after this upgrade. Review the generated Safe JSON before execution, and keep
redemptions paused until the Safe has upgraded the proxy, granted itself
`REFUND_APPROVER_ROLE`, and verified the new implementation and role on-chain.
New redemptions then store the commitment required by `refundRedemption`.

```bash
CONTRACT_NAME=DepositRouter npm run network:deploy-implementation
```

Verify a deployment on the selected network:

```bash
npm run network:verify -- <DEPLOYED_CONTRACT_ADDRESS>
```

Production EAB execution still requires
`CONFIRM_EXTERNAL_BRIDGE_DEPLOY=<TARGET_CHAIN_ID>`. Legacy network-specific
scripts remain available for compatibility.

## Available Scripts

| Script                            | Description                                    |
| --------------------------------- | ---------------------------------------------- |
| `npm run compile`                 | Compile all contracts                          |
| `npm run deployWithProxy:sepolia` | Deploy contract with proxy to Sepolia testnet  |
| `npm run deployWithProxy:mainnet` | Deploy contract with proxy to Ethereum mainnet |
| `npm run verify:sepolia`          | Verify contract on Sepolia Etherscan           |
| `npm run verify:mainnet`          | Verify contract on Mainnet Etherscan           |
| `npm run scan:sepolia`            | Scan token configurations on Sepolia testnet   |
| `npm run scan:mainnet`            | Scan token configurations on Ethereum mainnet  |

## Utility Scripts

### ExternalAssetDepositRouter configuration verification

Pass the finalized rollout manifest to verify the deployed ExternalAssetDepositRouter
against every generated token and route:

```bash
ROLLOUT_MANIFEST=/secure/path/eab-rollout/external-bridge-rollout-manifest-11155111.json npm run scan:sepolia
```

The command checks the chain, deployed bytecode, paused state, Safe owner,
vault, token minimums, token permissions, every expected route, and every
route observed since deployment. It exits nonzero on missing, mismatched, or
unexpected enabled routes. `DEPOSIT_ROUTER_ADDRESS` is optional in manifest
mode; when supplied, it must match the manifest. Without
`ROLLOUT_MANIFEST`, the command prints a non-validating token summary for the
address in `DEPOSIT_ROUTER_ADDRESS`.

### Legacy backing reconciliation

Before moving legacy Safe custody to an ExternalBridgeVault, stop intake, drain
all legacy activity and pause both sides of MercataBridge. The read-only command
discovers every chain configured on that MercataBridge, so the reviewed input
must include every discovered chain:

```json
{
  "version": 1,
  "stratoNodeUrl": "https://<STRATO_HOST>",
  "mercataBridge": "0x0000000000000000000000000000000000001008",
  "stratoCutoffBlock": "REVIEWED_STRATO_BLOCK",
  "dataDirectory": "/secure/legacy-bridge-data",
  "chains": {
    "1": {
      "cutoffBlock": "REVIEWED_FINAL_EXTERNAL_BLOCK",
      "confirmations": 12,
      "safeTransactionServiceUrl": "https://safe-transaction-mainnet.safe.global",
      "approvedDepositRouters": ["0x..."],
      "additionalCustodyAddresses": [],
      "additionalHotWalletAddresses": [],
      "retainedReserves": {
        "0xEXTERNAL_TOKEN": "RAW_TOKEN_AMOUNT"
      }
    }
  }
}
```

Set `CHAIN_<CHAIN_ID>_RPC_URL` for every discovered chain and `SAFE_API_KEY` when
the selected Safe Transaction Service requires it. STRATO authentication uses
`ACCESS_TOKEN` when set, otherwise the deployment OAuth variables. Run:

```bash
npm run bridge:reconcile-backing -- --input /secure/legacy-backing-input.json --output /secure/backing-reconciliation.json
```

The JSON file supplies the reviewed cutoffs, confirmation decisions, Safe
Transaction Service URLs, historical router/custody addresses, and retained
reserves. RPC URLs and credentials come only from the environment. Contract
chains, routes, current custody addresses, deposits, and withdrawals are
discovered from MercataBridge/Cirrus. `dataDirectory` must be an archive of the
stopped legacy service containing `lastProcessedBlocks.json`,
`depositDeadLetters.json`, and `withdrawalProposals.json`; archive an empty
object (`{}`) when either journal was never created. A missing source file makes
the result `REVIEW_REQUIRED`.

The output is created with mode `0600` and is never overwritten. `PASSED`
requires both legacy bridge sides paused, drained queues, no executable
bridge-tagged Safe proposals, complete external receipt evidence, caught-up
local/on-chain checkpoints, and adjusted custody equal to verified completed
deposit inflows minus verified completed withdrawal payouts. Every observed
withdrawal payout must also exactly equal its recorded `externalTokenAmount`;
underpayments, overpayments, and missing expected amounts fail the gate. Exit
status `0` means `PASSED`, `2` means `REVIEW_REQUIRED`, and `1` means `FAILED`.

The report always contains `proposedMigrationAmount`. An unexplained excess is
`REVIEW_REQUIRED`; a deficit or missing evidence is `FAILED`. Do not use any
proposed migration amount unless the overall report status is `PASSED`. The
command never creates or submits a Safe transaction.

## Environment Setup

**Required .env file:**

```bash
# Network RPC URLs
SEPOLIA_RPC_URL=https://sepolia.infura.io/v3/YOUR_INFURA_KEY
MAINNET_RPC_URL=https://mainnet.infura.io/v3/YOUR_INFURA_KEY

# Deployment wallet private key (DO NOT COMMIT THE REAL ONE)
PRIVATE_KEY=0x1234567890abcdef...

# Etherscan API key for verification
ETHERSCAN_API_KEY=YOUR_ETHERSCAN_API_KEY

# ExternalAssetDepositRouter proxy address (for EAB utility scripts)
DEPOSIT_ROUTER_ADDRESS=0x1234567890123456789012345678901234567890
```

## Deployment

**Deploy to Sepolia:**

```bash
CONTRACT_NAME=<contractname> INIT_PARAMS='["param1", "param2", ...]' npm run deployWithProxy:sepolia
```

**Deploy to Mainnet:**

```bash
CONTRACT_NAME=<contractname> INIT_PARAMS='["param1", "param2", ...]' npm run deployWithProxy:mainnet
```

**DepositRouter Example:**

```bash
CONTRACT_NAME=DepositRouter INIT_PARAMS='["0xPERMIT2_ADDRESS", "0xGNOSIS_SAFE_ADDRESS", "0xOWNER_ADDRESS"]' npm run deployWithProxy:sepolia
```

## Verification

After deployment, verify the implementation contract on Etherscan:

```bash
npm run verify:sepolia -- 0xIMPLEMENTATION_ADDRESS
```

## External Asset Bridge Rollout

`ExternalBridgeVault` holds route-local external liquidity. Its initializer
assigns default administration, upgrades, policy, pause, unpause, attestation
administration, and large-withdrawal approval explicitly. The new
`ExternalAssetDepositRouter` is owned by the Safe. The independent
`DepositRouter` 4.0.0 remains the Mercata solver router.

For new deployments, follow the canonical operator runbook at
[`EAB_DEPLOYMENT.md`](../../EAB_DEPLOYMENT.md) and use
`external:rollout init|bootstrap|preflight|generate|approve|verify|activate`. The standalone
`external:rollout:prepare|finalize|generate` flow below is retained for legacy
artifacts and is not the new-deployment workflow. Review chain, token and limit
policy with
[`EAB_PRODUCTION_CONFIG_GUIDELINES.md`](../../EAB_PRODUCTION_CONFIG_GUIDELINES.md).

Generated Safe batches can use the hosted Safe workflow or direct execution.
For direct execution, use `safe:batch inspect`, one `safe:batch sign` per
required owner, then
`safe:batch execute` with every signature file and the reviewed Safe
transaction hash. Direct execution validates the chain, Safe, calls, nonce,
owners, threshold, executor gas, simulation, receipt, and Safe
`ExecutionSuccess` event. See the canonical runbook for credentials and
recovery.

### Pair deployment

The pair deployer creates one `ExternalBridgeVault` proxy and one new
`ExternalAssetDepositRouter` proxy, verifies their initial wiring and roles, and records the
deployment blocks in a network-specific artifact. Set
`CHAIN_<ID>_DEPLOYMENT_CONFIRMATIONS` to the approved finality depth for each
network; deployment artifacts are written only after both transactions reach
that depth.

```bash
npm run deployExternalBridge:sepolia
npm run deployExternalBridge:baseSepolia
npm run deployExternalBridge:lineaSepolia
npm run deployExternalBridge:mainnet
npm run deployExternalBridge:base
npm run deployExternalBridge:linea
```

Each command is preflight-only unless `--execute` is supplied. Production
execution also requires the exact destination chain ID:

```bash
npm run deployExternalBridge:sepolia -- --execute
npm run deployExternalBridge:baseSepolia -- --execute
npm run deployExternalBridge:lineaSepolia -- --execute
CONFIRM_EXTERNAL_BRIDGE_DEPLOY=1 npm run deployExternalBridge:mainnet -- --execute
CONFIRM_EXTERNAL_BRIDGE_DEPLOY=8453 npm run deployExternalBridge:base -- --execute
CONFIRM_EXTERNAL_BRIDGE_DEPLOY=59144 npm run deployExternalBridge:linea -- --execute
```

Set the network RPC URL and `PRIVATE_KEY`. Safe, vault-role, and Permit2
variables are prefixed with the destination chain ID, for example
`CHAIN_11155111_SAFE_ADDRESS` and
`CHAIN_11155111_VAULT_DEFAULT_ADMIN_ADDRESS`. Confirmation depth uses the same
prefix, for example `CHAIN_11155111_DEPLOYMENT_CONFIRMATIONS`. Preflight checks the network,
signer balance, Safe and Permit2 bytecode, and UUPS implementation safety
without submitting transactions. Production output is written to
`deployments/ExternalBridgePair_<network>_*.json`; testnets use
`ExternalBridgeTestnetPair_<network>_*.json`.

### 1. Development

Compile and run the contract and rollout-plan tests:

```bash
npm run compile
npx hardhat test test/ExternalBridgeVault.js test/ExternalAssetDepositRouter.test.js
npm run external:deploy:test
npm run external:vault:ops:test
npm run external:rollout:test
```

### All-token configuration generator

Use the manifest-first workflow in `EAB_DEPLOYMENT.md`. Deployment and route
discovery can write their stable artifacts directly into the rollout directory;
`external:rollout init` then expands the draft manifest in place.

`external:rollout:prepare`, `external:rollout:finalize`, and
`external:rollout:generate` are deprecated compatibility commands.

After Safe configuration, verify ExternalAssetDepositRouter against the generated manifest:

```bash
cd app/ethereum && ROLLOUT_MANIFEST=/secure/path/eab-rollout/external-bridge-rollout-manifest-11155111.json npm run scan:sepolia
```

Use the matching scanner for the manifest network:
`scan:sepolia`, `scan:baseSepolia`, `scan:lineaSepolia`, `scan:mainnet`,
`scan:base`, or `scan:linea`.

After the corresponding AdminRegistry votes execute, verify STRATO
initialization, routes and approved actions:

Commands using `--execute` or a `verify-*` step require
`GLOBAL_ADMIN_NAME`, `GLOBAL_ADMIN_PASSWORD`, `OAUTH_CLIENT_SECRET`,
`OAUTH_CLIENT_ID`, `OAUTH_URL`, and `NODE_URL`.
Before a `routes --execute` run submits any vote, it verifies that every
deposit- or withdrawal-enabled route references an `ACTIVE` STRATO token.
If execution stops after earlier calls succeeded, resolve the failure and rerun
the same administrator with `--start-call <FAILED_CALL_NUMBER>`. The failure
message and partial output JSON record that one-based call number.

```bash
cd app/contracts && npm run configure:external-bridge -- --config <EAB_ROLLOUT_DIRECTORY>/external-bridge-11155111.json --step verify-initialize --output-dir <EAB_ROLLOUT_DIRECTORY>
cd app/contracts && npm run configure:external-bridge -- --config <EAB_ROLLOUT_DIRECTORY>/external-bridge-11155111.json --step verify-routes --output-dir <EAB_ROLLOUT_DIRECTORY>
cd app/contracts && npm run configure:external-bridge -- --config <EAB_ROLLOUT_DIRECTORY>/external-bridge-11155111.json --step verify-actions --output-dir <EAB_ROLLOUT_DIRECTORY>
```

Route and action plans are symmetric: they emit explicit true or false values
for rebase requirements and AUTO_ROUTE settings, so the same commands support
initial rollout, policy changes and rollback. Route and action verification are
independent, so `verify-routes` remains valid after AUTO_ROUTE activation.

### 2. Testnet

Deploy one vault proxy per external chain. Supply the default administrator,
upgrader, policy administrator, guardian, unpauser, attestation administrator,
and large-withdrawal approver in that order:

```bash
CONTRACT_NAME=ExternalBridgeVault \
INIT_PARAMS='["0xDEFAULT_ADMIN","0xUPGRADER","0xPOLICY_ADMIN","0xGUARDIAN","0xUNPAUSER","0xATTESTATION_ADMIN","0xLARGE_WITHDRAWAL_APPROVER"]' \
npm run deployWithProxy:sepolia
```

Record both new proxy addresses in the rollout configuration. Do not upgrade or
repurpose an existing `DepositRouter` proxy for EAB.

Dry-run the vault configuration and router destination update:

```bash
npm run external:vault:ops -- \
  --config /absolute/path/external-bridge-vault.json \
  --chains 11155111 \
  --step all
```

The plan verifies Safe and guardian roles and reports router ownership,
migration balances, and whether service validator keys derive to configured
signer addresses. Apply mode fails closed on role, ownership, signer, or
liquidity mismatches. Review the JSON output, then propose the Safe
transactions:

```bash
npm run external:vault:ops -- \
  --config /absolute/path/external-bridge-vault.json \
  --chains 11155111 \
  --step configure \
  --apply

npm run external:vault:ops -- \
  --config /absolute/path/external-bridge-vault.json \
  --chains 11155111 \
  --step router \
  --apply
```

Execute the proposals in nonce order. Verify the resulting on-chain state:

```bash
npm run external:vault:ops -- \
  --config /absolute/path/external-bridge-vault.json \
  --chains 11155111 \
  --step verify
```

After successful verification, set only the intended `migrateAmount` values,
dry-run `--step liquidity`, then repeat with `--apply`. ERC-20 transfers and
native-asset transfers are proposed from the Safe directly to the vault.

Finally, use the existing STRATO contract-update flow to set each chain's vault
address and routes on `ExternalAssetBridge`. The bridge service reads vault
addresses from STRATO and requires these environment variables per chain:

```bash
CHAIN_11155111_RPC_URL=https://...
CHAIN_11155111_VAULT_AUTHORIZATION_SIGNER_ADDRESSES=0x...,0x...
CHAIN_11155111_EXTERNAL_BRIDGE_VERIFIER_URLS=https://verifier-1.example,https://verifier-2.example,https://verifier-3.example
CHAIN_11155111_EXTERNAL_BRIDGE_EXECUTOR_ADDRESS=0x...
CHAIN_11155111_EXTERNAL_BRIDGE_EXECUTOR_KMS_KEY_ID=alias/eab-executor
CHAIN_11155111_EXTERNAL_BRIDGE_EXECUTOR_KMS_REGION=us-east-1
```

It calls the verifiers with short-lived tokens signed by its KMS access key
(`RUNTIME_ACCESS_ADDRESS`, `RUNTIME_ACCESS_KMS_KEY_ID`,
`RUNTIME_ACCESS_KMS_REGION`). Each verifier sets `RUNTIME_ACCESS_ADDRESS` to
that address and `VERIFIER_PUBLIC_URL` to its own URL from the list above.

Production deployments must use the KMS/HSM executor configuration above. The
`CHAIN_11155111_EXTERNAL_BRIDGE_EXECUTOR_PRIVATE_KEY` setting is only a local or
test fallback.

### 3. Production

Repeat the testnet sequence without changing contract versions. Use production
Safe, guardian, RPC, validator, policy, and token addresses. Start with
`migrateAmount: "0"`, execute and verify configuration and router proposals,
then migrate one explicitly reviewed asset at a time. Do not disable the legacy
custody path or transfer its remaining balance until deposits and withdrawals
complete successfully against the new vault.

## Advanced Configuration

**Optional environment variables:**

- `INIT_METHOD` - Initializer function name (default: "initialize")
- `PROXY_KIND` - Type of proxy (default: "uups")
- `SAVE_DEPLOYMENT` - Save deployment info (default: true)

**Example with custom settings:**

```bash
CONTRACT_NAME=DepositRouter \
INIT_PARAMS='["0xPERMIT2", "0xSAFE", "0xOWNER"]' \
INIT_METHOD=initialize \
PROXY_KIND=uups \
npm run deployWithProxy:sepolia
```

## Troubleshooting

**Common Issues:**

### "Contract not found"

**Solution:** Run `npm run compile` and check contract name

### "Invalid INIT_PARAMS"

**Solution:** Verify JSON array format: `'["addr1", "addr2"]'`

### "Network error"

**Solution:** Check RPC URL and internet connection

### "Unable to update lock within the stale threshold"

**Solution:** Remove stale lock files:

```bash
rm -rf .openzeppelin/chain-*.lock
```

**Debug Tips:**

### 💡 Pre-deployment Checklist

- Always run `npm run compile` before deployment
- Contract names are case-sensitive
- Use single quotes around INIT_PARAMS JSON: `'["param1", "param2"]'`
- Check your `.env` file for correct values
- Ensure sufficient ETH balance for gas fees

### Resuming External Bridge deployments

`deployExternalBridge.js --execute` persists a fsynced checkpoint at `deployments/<artifactPrefix>_checkpoint.json` before submission, after receiving each proxy transaction hash, after validating each proxy, and after publishing the final artifacts. Re-run the same command with the same chain, signer, contract build, role addresses, and confirmation count to resume. The script verifies receipts, deployed code, implementation addresses, vault roles, and router wiring before continuing. Preserve the checkpoint and OpenZeppelin manifest together.

An existing canonical artifact without a matching checkpoint blocks deployment; do not delete it to retry. Reconcile/import the prior deployment first. A failure inside proxy submission before its hash is saved leaves a `deploying` step: inspect the deployer's transactions and the OpenZeppelin manifest, then record the confirmed proxy and transaction hash in that step before resuming. Never clear that step until absence of a deployment has been established. After a process crash, remove the checkpoint's `.lock` only after confirming no deployment process remains. A rerun cannot overwrite a canonical artifact identifying a different proxy pair.
