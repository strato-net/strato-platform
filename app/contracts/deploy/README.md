# Deploy Directory

This directory contains deployment and upgrade scripts for the STRATO contract system on BlockApps STRATO.

## Overview

The deploy directory provides a toolkit for deploying and managing STRATO smart contracts, including:
- Initial deployment of the full STRATO code collection
- Proxy contract upgrades for existing deployments
- Authentication and configuration management
- Utility functions for contract interactions

## Files

### Main Scripts

#### `deploy.js`
Main deployment script that deploys the complete STRATO code collection.

**Usage**:
```bash
npm run deploy
```

**Required Environment Variables**:
- `GLOBAL_ADMIN_NAME` - Username of the deployer
- `GLOBAL_ADMIN_PASSWORD` - Password of the deployer
- `NODE_URL` - STRATO node URL
- `OAUTH_URL` - OAuth discovery URL
- `OAUTH_CLIENT_ID` - OAuth client ID
- `OAUTH_CLIENT_SECRET` - OAuth client secret

**Output**: Prints all deployed contract addresses, including `SaveUSDSTVault`, `StratoNativeBridge`, and `StratoNativeCustodyVault`, and provides ready-to-paste `.env` snippets.

**Native bridge role seeding**:
- During full `STRATO` deployment, the native STRATO contracts now take explicit `bridgeOperator`, `admin`, and `guardian` addresses in `initialize(...)`.
- The bundled `BaseCodeCollection` deploy seeds those direct-call roles to the deploying admin account (`tx.origin`) rather than the proxy owner.
- This avoids the native runtime roles pointing at `AdminRegistry`, whose governance execution path does not satisfy the native bridge's direct role checks.
- After deployment, rotate these roles as needed using the native bridge and custody vault setter functions once your intended operator, admin, and guardian addresses are known.

#### `upgrade.js`
Script for upgrading existing proxy contracts to new implementations.

**Usage**:
```bash
node upgrade.js --proxy-address <address> --contract-name <name> --contract-file <file>
```

**Required Arguments**:
- `--proxy-address` - Address of the proxy contract to upgrade
- `--contract-name` - Name of the implementation contract (e.g., PoolFactory)
- `--contract-file` - Path to contract file from (e.g., Pools/PoolFactory.sol)

**Optional Arguments**:
- `--constructor-args` - JSON string of constructor arguments
  - These will be applied only to the implementation contract, not the proxy
  - This argument is required if the format of the newly deployed constructor differs from `constructor(address initialOwner)`;
    - its default is `{"initialOwner":"deadbeef"}`; this value will be ignored by the proxy
- `+OVERRIDE-CHECKS` - Skip contract name verification check
  - This flag is currently recommended due to a high false positive rate in the checker

**Required Environment Variables**:
- `GLOBAL_ADMIN_NAME` - Username of the upgrader
- `GLOBAL_ADMIN_PASSWORD` - Password of the upgrader
- `NODE_URL` - STRATO node URL
- `OAUTH_URL` - OAuth discovery URL
- `OAUTH_CLIENT_ID` - OAuth client ID
- `OAUTH_CLIENT_SECRET` - OAuth client secret

**Output**:

When successful, the upgrade script will give output in one of the following styles depending on whether additional governance votes are needed to approve the upgrade:

```
====== Upgrade Successful ======
Proxy Address: 1002
New Implementation: c3b1d56051f8173209a4ac455c80bb2ec4b25deb
================================
```

```
======  Upgrade  Pending  ======
Proxy Uploaded and Upgrade Requested.
Governance Vote Required.
Vote Issue ID: 56ec75ebe9c78448bead9e285fb2d63ad7725cd0ee3592dcbe9005f8a814734d
Proxy Address: 100c
New Implementation: eb315fdcfed2e7bee070f65195046b18895bb2db
================================
```

If Upgrade Pending is observed, the Vote Issue ID may be used to locate the issue in the Vote on Issues tab of the governance interface. In the above example, the issue `56ec75ebe9c78448bead9e285fb2d63ad7725cd0ee3592dcbe9005f8a814734d` will be a proposal to call `Proxy(100c).setLogicContract(eb315fdcfed2e7bee070f65195046b18895bb2db)`.

**Examples**:
```bash
node upgrade.js \
  --proxy-address 100a \
  --contract-name PoolFactory \
  --contract-file Pools/PoolFactory.sol

npm run upgrade -- \
  --proxy-address 1002 \
  --contract-name PriceOracle \
  --contract-file Lending/PriceOracle.sol \
  --constructor-args '{"_owner":"deadbeef"}' \
  +OVERRIDE-CHECKS
```

It may be scripted in a manner such as the following:
```bash
#!/bin/bash
set -e

# Define upgrade triples: proxy_address contract_name contract_file
# Note that constructor arguments must follow the correct format but are otherwise ignored
# (They are set in the implementation contract's storage, not the proxy)
UPGRADES=(
  1002 PriceOracle Lending/PriceOracle.sol '{"_owner": "deadbeef"}'
  1003 CollateralVault Lending/CollateralVault.sol '{"initialOwner": "deadbeef"}'
  1004 LiquidityPool Lending/LiquidityPool.sol '{"_owner": "deadbeef"}'
  1005 LendingPool Lending/LendingPool.sol '{"initialOwner": "deadbeef"}'
  1006 PoolConfigurator Lending/PoolConfigurator.sol '{"initialOwner": "deadbeef"}'
  1007 LendingRegistry Lending/LendingRegistry.sol '{"initialOwner": "deadbeef"}'
  1008 MercataBridge Bridge/MercataBridge.sol '{"_owner": "deadbeef"}'
  100a PoolFactory Pools/PoolFactory.sol '{"initialOwner": "deadbeef"}'
  100b TokenFactory Tokens/TokenFactory.sol '{"initialOwner": "deadbeef"}'
  100c AdminRegistry Admin/AdminRegistry.sol '{}'
  100d FeeCollector Admin/FeeCollector.sol '{"_owner": "deadbeef"}'
  100e Voucher Voucher/Voucher.sol '{}'
  100f Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
  1011 CDPEngine CDP/CDPEngine.sol '{"initialOwner": "deadbeef"}'
  1012 CDPRegistry CDP/CDPRegistry.sol '{"initialOwner": "deadbeef"}'
  1013 CDPVault CDP/CDPVault.sol '{"initialOwner": "deadbeef"}'
  1014 CDPReserve CDP/CDPReserve.sol '{"_owner": "deadbeef"}'
  1015 SafetyModule Lending/SafetyModule.sol '{"initialOwner": "deadbeef"}'
  1016 Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
  1017 Pool Pools/Pool.sol '{"initialOwner": "deadbeef"}'
  1018 Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
  1019 Pool Pools/Pool.sol '{"initialOwner": "deadbeef"}'
  101a Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
  101b Pool Pools/Pool.sol '{"initialOwner": "deadbeef"}'
  101c Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
  101d Pool Pools/Pool.sol '{"initialOwner": "deadbeef"}'
  101e Token Tokens/Token.sol '{"initialOwner": "deadbeef"}'
)

# Process in groups of 4
for ((i=0; i<${#UPGRADES[@]}; i+=4)); do
  PROXY_ADDRESS="${UPGRADES[i]}"
  CONTRACT_NAME="${UPGRADES[i+1]}"
  CONTRACT_FILE="${UPGRADES[i+2]}"
  CONSTRUCTOR_ARGS="${UPGRADES[i+3]}"
  
  echo "npm run upgrade -- --proxy-address $PROXY_ADDRESS --contract-name $CONTRACT_NAME --contract-file $CONTRACT_FILE --constructor-args '$CONSTRUCTOR_ARGS' +OVERRIDE-CHECKS"
  npm run upgrade -- --proxy-address "$PROXY_ADDRESS" --contract-name "$CONTRACT_NAME" --contract-file "$CONTRACT_FILE" --constructor-args "$CONSTRUCTOR_ARGS" +OVERRIDE-CHECKS
done
```

#### `initialize-native-bridge.js`
Initialize freshly deployed `StratoNativeBridge` and `StratoNativeCustodyVault` proxies.

**Usage**:
```bash
npm run initialize:native-bridge -- \
  --bridge-address <bridge-proxy> \
  --vault-address <vault-proxy> \
  --token-factory <token-factory> \
  --bridge-operator <operator> \
  --guardian <guardian>
```

**Required Arguments**:
- `--bridge-address` - Proxy address of `StratoNativeBridge`
- `--vault-address` - Proxy address of `StratoNativeCustodyVault`
- `--token-factory` - STRATO `TokenFactory` address
- `--bridge-operator` - Runtime operator allowed to process native deposits/withdrawals
- `--guardian` - Guardian allowed to pause the native bridge and custody vault

**What it does**:
- Calls `StratoNativeBridge.initialize(_tokenFactory, _custodyVault, _bridgeOperator, _guardian)`
- Calls `StratoNativeCustodyVault.initialize(_bridge, _guardian)`
- Leaves route/config/wiring changes under owner governance (`AdminRegistry` when used as proxy owner)
- Prints governance vote IDs if either initialize call requires approval

#### `configure-native-route.js`
Configure or update a native STRATO bridge route on `StratoNativeBridge`.

**Usage**:
```bash
npm run configure:native-route -- \
  --bridge-address <bridge-proxy> \
  --external-chain-id <chain-id> \
  --external-bridge <external-bridge> \
  --representation-token <representation-token> \
  --external-name <name> \
  --external-symbol <symbol> \
  --max-per-withdrawal <amount> \
  [--instant-withdrawal-threshold <amount>] \
  --strato-token <strato-token> \
  [--enabled <true|false>] \
  [--deposits-disabled <true|false> \
   --withdrawals-disabled <true|false> \
   --max-outstanding-withdrawal <amount>]
```

**Required Arguments**:
- `--bridge-address` - Proxy address of `StratoNativeBridge`
- `--external-chain-id` - External chain ID for the route
- `--external-bridge` - External representation bridge expected for this route
- `--representation-token` - External representation token mapped to the STRATO token
- `--external-name` - Display name for the external asset
- `--external-symbol` - Display symbol for the external asset
- `--max-per-withdrawal` - Per-withdrawal cap as an unsigned integer string (`0` disables the cap)
- `--strato-token` - STRATO token address backing the route

**Optional Arguments**:
- `--enabled` - Route enabled flag (`true` by default)
- `--instant-withdrawal-threshold` - Native withdrawals at or below this amount stay on the instant lane; larger native withdrawals remain pending manual approval/execution (`0` disables instant auto-minting)
- `--deposits-disabled` - Blocks new deposits for the STRATO token without affecting withdrawals
- `--withdrawals-disabled` - Blocks new withdrawals for the STRATO token without affecting deposits
- `--max-outstanding-withdrawal` - Maximum amount of the STRATO token that may be locked in native bridge custody (`0` disables the aggregate cap)

The three token bridge configuration arguments must be provided together.

**What it does**:
- Calls `StratoNativeBridge.setAsset(enabled, externalChainId, externalBridge, representationToken, externalName, externalSymbol, maxPerWithdrawal, instantWithdrawalThreshold, stratoToken)`
- Calls `StratoNativeBridge.setTokenBridgeConfig(stratoToken, depositsDisabled, withdrawalsDisabled, maxOutstandingWithdrawal)` when the token bridge configuration arguments are provided
- Prints a governance vote ID if the route update requires approval

#### `smoke-native-bridge.js`
Run a read-only smoke check against the deployed native STRATO bridge route.

This script intentionally uses a separate env file from the deployment scripts:
- default: `app/contracts/.env.smoke-native-bridge`
- optional override: `SMOKE_NATIVE_BRIDGE_ENV_FILE=/absolute/path/to/file`
- template: `app/contracts/.env.smoke-native-bridge.example`

**Usage**:
```bash
npm run smoke:native-bridge -- --external-chain-id 11155111
```

Example env file:
```bash
# app/contracts/.env.smoke-native-bridge
CHAIN_11155111_RPC_URL=<sepolia-rpc-url>
CHAIN_11155111_NATIVE_REPRESENTATION_BRIDGE_ADDRESS=<sepolia-native-bridge-proxy>
CHAIN_11155111_REPRESENTATION_TOKEN_ADDRESS=<sepolia-representation-token-proxy>
STRATO_NATIVE_BRIDGE_ADDRESS=<strato-native-bridge-proxy>
STRATO_NATIVE_CUSTODY_VAULT_ADDRESS=<strato-native-custody-vault-proxy>
STRATO_TOKEN_ADDRESS=<strato-token>
BRIDGE_OPERATOR=<relayer-address>
GUARDIAN=<guardian-address>
NODE_URL=<strato-node-url>
OAUTH_URL=<openid-discovery-url>
OAUTH_CLIENT_ID=<oauth-client-id>
OAUTH_CLIENT_SECRET=<oauth-client-secret>
GLOBAL_ADMIN_NAME=<strato-username>
GLOBAL_ADMIN_PASSWORD=<strato-password>
```

Quick start:
```bash
cp .env.smoke-native-bridge.example .env.smoke-native-bridge
```

**Required Environment Variables**:
- `STRATO_NATIVE_BRIDGE_ADDRESS` - STRATO native bridge proxy
- `STRATO_NATIVE_CUSTODY_VAULT_ADDRESS` - STRATO native custody vault proxy
- `STRATO_TOKEN_ADDRESS` - STRATO token configured on the route
- `CHAIN_<external-chain-id>_RPC_URL` - RPC URL for the external chain
- `CHAIN_<external-chain-id>_NATIVE_REPRESENTATION_BRIDGE_ADDRESS` - External representation bridge proxy
- `CHAIN_<external-chain-id>_REPRESENTATION_TOKEN_ADDRESS` - External representation token proxy

**Optional Environment Variables**:
- `BRIDGE_OPERATOR` - Expected STRATO relayer/operator address; if set, the script verifies STRATO runtime operator wiring
- `NATIVE_MINT_ATTESTATION_SIGNERS` - Comma-separated expected external-chain attestation signer addresses
- `GUARDIAN` - Expected guardian address; if set, the script verifies both STRATO contracts use it

**What it checks**:
- STRATO bridge points at the expected custody vault
- STRATO custody vault points back at the expected bridge
- STRATO route points at the expected external bridge + representation token and is enabled
- STRATO bridge/vault are not paused
- Sepolia mapping is present and active for the STRATO token
- Sepolia representation token granted `BRIDGE_ROLE` to the representation bridge
- Optional operator/guardian addresses match if provided
- The same env names used by the bridge service resolve to the checked addresses

#### `happy-native-redemption.js`
Run the first state-changing happy-path for the native bridge:
- burn representation tokens on Sepolia via `requestRedemption`
- wait for the bridge service to record and confirm the redemption on STRATO
- verify the STRATO recipient balance increases by the redeemed amount

This script intentionally uses a separate env file:
- default: `app/contracts/.env.happy-native-redemption`
- optional override: `HAPPY_NATIVE_REDEMPTION_ENV_FILE=/absolute/path/to/file`
- template: `app/contracts/.env.happy-native-redemption.example`

**Usage**:
```bash
npm run happy:native-redemption
```

Quick start:
```bash
cp .env.happy-native-redemption.example .env.happy-native-redemption
```

**Required Environment Variables**:
- `STRATO_NATIVE_BRIDGE_ADDRESS` - STRATO native bridge proxy
- `STRATO_NATIVE_CUSTODY_VAULT_ADDRESS` - STRATO native custody vault proxy
- `STRATO_TOKEN_ADDRESS` - STRATO token unlocked on successful redemption
- `STRATO_RECIPIENT_ADDRESS` - STRATO recipient that should receive the unlocked tokens
- `EXTERNAL_CHAIN_ID` - external chain ID (`11155111` for Sepolia)
- `CHAIN_<external-chain-id>_RPC_URL` - external chain RPC URL
- `CHAIN_<external-chain-id>_NATIVE_REPRESENTATION_BRIDGE_ADDRESS` - external representation bridge proxy
- `CHAIN_<external-chain-id>_REPRESENTATION_TOKEN_ADDRESS` - external representation token proxy
- `REPRESENTATION_HOLDER_PRIVATE_KEY` - private key for a wallet that already holds representation tokens
- `REDEMPTION_AMOUNT_WEI` - integer amount to redeem
- `NODE_URL`, `OAUTH_URL`, `OAUTH_CLIENT_ID`, `OAUTH_CLIENT_SECRET`, `GLOBAL_ADMIN_NAME`, `GLOBAL_ADMIN_PASSWORD` - STRATO auth used to read Cirrus state while waiting for the bridge service

**What it checks**:
- holder balance is sufficient before the burn
- STRATO vault locked balance is sufficient before submitting the redemption
- the Sepolia redemption tx emits `RedemptionRequested`
- the bridge service records the redemption on STRATO
- the STRATO native deposit reaches completed state
- the STRATO recipient balance increases by exactly the redeemed amount

#### `configure-bridge-deposit-actions.js`
Enable or disable AUTO_FORGE and AUTO_SAVE for the configured USDC and USDT bridge routes.

Dry run:
```bash
node configure-bridge-deposit-actions.js --env testnet
node configure-bridge-deposit-actions.js --env prod
```

Execute:
```bash
node configure-bridge-deposit-actions.js --env testnet --execute
node configure-bridge-deposit-actions.js --env prod --execute
```

Disable:
```bash
node configure-bridge-deposit-actions.js --env testnet --operation disable --execute
```

#### `upgrade-stablepools.js`
Points every deployed StablePool proxy at a fresh implementation built from the current `concrete/Pools/StablePool.sol`. Dry run by default; idempotent; governance-aware (exit code 2 while votes are pending, re-run after voting).

Dry run (no credentials needed; discovery uses the public Cirrus endpoint `.../cirrus/search/BlockApps-StablePool?DMaTime=gt.0`):
```bash
node deploy/upgrade-stablepools.js --env testnet
node deploy/upgrade-stablepools.js --env prod
```

Apply:
```bash
node deploy/upgrade-stablepools.js --env testnet --execute
node deploy/upgrade-stablepools.js --env prod --execute --with-factory
```

Options: `--with-factory` also upgrades the PoolFactory proxy so pools created afterwards use the patched source (without it, `createStablePool` keeps using the factory's embedded, old StablePool); `--pools a,b,c` restricts the run; `--pool-impl` / `--factory-impl` reuse implementations you already deployed; `--skip-disabled` leaves migrated pools alone; `--env-file` selects the credentials file (default `app/contracts/.env`). Every address is verified to be a Proxy whose current logic is a StablePool before it is touched. Implementation addresses and in-flight vote issues are recorded in `deploy/upgrade-stablepools.state.<env>.json`.

#### `sunset-stablepools.js`
Retires every StablePool: refunds each LP holder their pro-rata share of the pool's coins (`StablePool.refundAllFor`), burns their LP, sends the residue to a dust receiver and disables the pool (`finalizeSunset`), pauses the LP token, unlists the pool from the PoolFactory (`removeStablePools`), and finally points the pool and LP token proxies at `address(0)` and renounces their ownership. Dry run by default; idempotent (a re-run skips every phase already in effect in Cirrus); governance-aware (exit code 2 while votes are pending; issues that passed but sit in the registry timelock are executed by the first re-run after `executableAt`).

Runbook (rehearse the whole sequence on testnet first):
1. Deploy the sunset-capable logic: `node deploy/upgrade-stablepools.js --env <env> --execute --with-factory` (the factory upgrade provides `removeStablePools`; without it run the sunset with `--skip-factory`). Re-run after admins vote until it exits 0.
2. Dry run and review the plan: holders, the refund each will receive, holders flagged as contracts (confirm each can receive and move the coins), pools refused because their proxy does not run StablePool logic:
   ```bash
   node deploy/sunset-stablepools.js --env testnet
   node deploy/sunset-stablepools.js --env prod
   ```
3. Phases 1-4 (pause, refund in deterministic batches, finalize, pause LP, unlist). Every admin runs the same command; re-run until it exits 0:
   ```bash
   node deploy/sunset-stablepools.js --env prod --execute
   ```
4. Phase 5, irreversible: `setLogicContract(address(0))` and then `renounceOwnership()` on every pool and LP token proxy. The script refuses a pool unless Cirrus shows it settled (no LP beyond the `0xdead` lock, coins swept, LP paused):
   ```bash
   node deploy/sunset-stablepools.js --env prod --execute --renounce
   ```

Options: `--pools a,b,c` restricts the run; `--batch-size <n>` holders per `refundAllFor` vote (default 10; batches are sorted by LP balance then address so every admin votes byte-identical arguments); `--dust-receiver <addr>` (default the factory's `feeCollector`); `--skip-factory`; `--poll-timeout <ms>`; `--env-file`. A failing batch is retried holder by holder and the failing holder is reported. A pool disabled before the sunset (e.g. drained by `mergeStablePools`) is re-enabled with `setDisabled(false)`, which keeps it paused, so its remaining LP is burned too. In-flight vote issues are recorded in `deploy/sunset-stablepools.state.<env>.json`. Check `votingThresholds` for `setLogicContract`/`renounceOwnership` before phase 5.

#### `sweep-withdrawal.js`
One-command incident response for the MercataBridge (0x1008): cancels in-flight withdrawals (`INITIATED` or `PENDING_REVIEW`) and moves their escrow to a triage wallet, so stolen funds cannot bridge out and can be returned to victims. With `--execute` it also upgrades the bridge logic to the sweep-capable implementation if needed (deploying it, or reusing one another admin already deployed), then prints the custody Safe proposals to reject. Dry run by default; safe to re-run; on multi-admin networks every admin runs the same command until it reports done. `--force-upgrade` redeploys the logic whenever the proxy's on-chain code hash differs from the hash of the local `BaseCodeCollection.sol` build. Full steps: `deploy/RUNBOOK-sweep-withdrawal.md`.

```bash
node deploy/sweep-withdrawal.js --env prod --ids 274 --triage <addr>            # dry run
node deploy/sweep-withdrawal.js --env prod --ids 274 --triage <addr> --execute  # sweep, then reject in the Safe app
```

## Directory Structure

```
deploy/
├── auth.js         # Authentication utilities
├── configure-bridge-deposit-actions.js # Configure bridge action availability
├── config.js       # Configuration management
├── contract.js     # Contract compilation and deployment
├── deploy.js       # Main code collection deployment script
├── README.md       # This file
├── sunset-stablepools.js # Retire every StablePool: refund LPs, burn LP, lock, zero the proxies' logic, renounce
├── sweep-withdrawal.js # Incident response: cancel bridge withdrawals and move escrow to a triage wallet
├── upgrade.js      # Proxy upgrade script
├── upgrade-stablepools.js # Repoint every StablePool proxy (and optionally the factory) at a fresh implementation
└── util.js         # General utility functions
```
