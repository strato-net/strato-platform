# STRATO Rewards Poller Service

The STRATO Rewards Poller Service monitors protocol events from Cirrus DB and posts batch transactions to the Rewards contract to track user activity for reward distribution.

## Features

* **Event Monitoring**: Polls Cirrus DB for events from protocol contracts (Pool, LiquidityPool, LendingPool)
* **Automatic Mapping**: Maps protocol events to Rewards contract actions (deposit, withdraw, occurred)
* **Batch Processing**: Groups events by action type and posts transactions in batches
* **OAuth Integration**: Secure authentication with STRATO using OpenID Connect
* **Comprehensive Logging**: Secure and contextual logging using Winston
* **Health Monitoring**: Health check endpoint with error tracking

## Prerequisites

- Node.js 22.12 or higher
- Access to STRATO node
- STRATO OAuth credentials
- Rewards contract address

## Installation

1. Navigate to the rewards poller service:
```bash
cd services/rewards-poller
```

2. Install dependencies:
```bash
npm install
```

3. Copy the example environment file and update the values:
```bash
cp .env.example .env
```

## Configuration

### Required Environment Variables

#### Authentication
- `BA_USERNAME` - BlockApps username
- `BA_PASSWORD` - BlockApps password
- `CLIENT_SECRET` - OAuth client secret
- `CLIENT_ID` - OAuth client ID
- `OPENID_DISCOVERY_URL` - OpenID discovery endpoint

#### Blockchain
- `NODE_URL` - STRATO node URL
- `REWARDS_CONTRACT_ADDRESS` - Rewards contract address
- `PRICE_ORACLE_ADDRESS` - Price Oracle contract address (required for Swap event USD conversion)
- `TOKEN_ROUTER` - TokenRouter address used to correlate underlying swap, Forge, and vault events with the direct route caller; EAB-originated routes remain excluded

### Optional Environment Variables

#### Service
- `PORT` - Service port (default: `3004`)

#### Contract Addresses
- `EXTERNAL_ASSET_BRIDGE_ADDRESS` - Valid, nonzero ExternalAssetBridge proxy address; required to distinguish EAB routes from directly submitted TokenRouter routes. Missing, zero, or malformed values stop routed activity attribution.
- `STRATO_NATIVE_BRIDGE` - Valid, nonzero StratoNativeBridge proxy address; required to distinguish Native bridge routes from directly submitted TokenRouter routes. Missing, zero, or malformed values stop routed activity attribution.
- `USDST_ADDRESS` - USDST token contract address (default: `937efa7e3a77e20bbdbd7c0d32b6514f368c1010`)
- `VOUCHER_ADDRESS` - Voucher contract address (default: `000000000000000000000000000000000000100e`)

#### Polling Configuration
- `POLLING_INTERVAL` - Polling interval in milliseconds (default: `600000`)
- `MAX_BATCH_SIZE` - Maximum number of actions per batch (default: `50`)

#### Bonus Configuration
- `BONUS_CRON_SCHEDULE` - Cron schedule for bonus processing (default: `0 3,9,15,21 * * *`)

#### Balance Configuration
- `GAS_FEE_USDST` - Gas fee in USDST, multiplied by 1e16 (default: `1` = 0.01 USDST)
- `GAS_FEE_VOUCHER` - Gas fee in Voucher, multiplied by 1e16 (default: `100` = 1 Voucher)
- `STRATO_TOKEN_ADDRESS` - STRATO token address, counted toward the gas balance once the fee router charges STRATO (USDST then counts at half, since it buys STRATO at up to twice the call's value)
- `MIN_TRANSACTIONS_THRESHOLD` - Minimum transactions that can be processed with current balance (default: `1`)
- `WARNING_TRANSACTIONS_THRESHOLD` - Threshold for low balance warning (default: `100`)

#### Retry Configuration
- `RETRY_MAX_ATTEMPTS` - Maximum retry attempts (default: `2`)
- `RETRY_INITIAL_DELAY` - Initial retry delay in milliseconds (default: `1000`)
- `RETRY_MAX_DELAY` - Maximum retry delay in milliseconds (default: `10000`)

### Example .env File

```env
# Authentication
BA_USERNAME=your_username
BA_PASSWORD=your_password
CLIENT_SECRET=your_client_secret
CLIENT_ID=your_client_id
OPENID_DISCOVERY_URL=https://your-openid-provider/.well-known/openid-configuration

# Contract Addresses
REWARDS_CONTRACT_ADDRESS=0000000000000000000000000000000000000000
EXTERNAL_ASSET_BRIDGE_ADDRESS=
STRATO_NATIVE_BRIDGE=
TOKEN_ROUTER=0000000000000000000000000000000000000000
PRICE_ORACLE_ADDRESS=0000000000000000000000000000000000000000
USDST_ADDRESS=937efa7e3a77e20bbdbd7c0d32b6514f368c1010
VOUCHER_ADDRESS=000000000000000000000000000000000000100e

# API Configuration
NODE_URL=https://your-strato-node-url

# Polling Configuration
POLLING_INTERVAL=600000
MAX_BATCH_SIZE=50

# Bonus Configuration
BONUS_CRON_SCHEDULE="0 3,9,15,21 * * *"

# Balance Configuration
GAS_FEE_USDST=1
GAS_FEE_VOUCHER=100
MIN_TRANSACTIONS_THRESHOLD=1
WARNING_TRANSACTIONS_THRESHOLD=100

# Retry Configuration
RETRY_MAX_ATTEMPTS=2
RETRY_INITIAL_DELAY=1000
RETRY_MAX_DELAY=10000
```

## Event Mappings

The service uses configured event mappings to convert protocol events to Rewards contract calls:

- `Pool.Deposited` → `rewards.deposit(activityId: 1, user, amount)`
- `Pool.Withdrawn` → `rewards.withdraw(activityId: 1, user, amount)`
- `LiquidityPool.Deposited` → `rewards.deposit(activityId: 2, user, amount)`
- `LiquidityPool.Withdrawn` → `rewards.withdraw(activityId: 2, user, amount)`
- `LendingPool.Borrowed` → `rewards.occurred(activityId: 3, user, amount)`
- `LendingPool.Repaid` → `rewards.occurred(activityId: 4, user, amount)`

Position event source addresses and mappings are configured in
`src/infra/config/positionEventSourceConfig.json`.
At startup, the poller reads the node metadata and selects only entries matching
the node's `networkID`.
The native custody configuration maps `Locked` and `Unlocked` events to the token's
existing Position activity:

- `Locked` → the activity's existing `Withdraw` action event
- `Unlocked` → the activity's existing `Deposit` action event

The poller resolves the target activity and its configured event names from the
event's `token` attribute. No token address, Rewards activity ID, or Rewards contract
configuration change is required.

A Position activity whose source contract is a transferable share token (SaveUSDST,
YieldVault) opts in to share transfers by registering the token's `Transfer` event
with the `Transfer` action type. The poller relays wallet-to-wallet transfers through
`rewards.batchHandleTransfer`, which moves stake from sender to recipient under the
source event's idempotency key. Mints and burns (the activity's Deposit/Withdraw
events), transfers to or from the token itself (queued withdrawals) and native
custody lock/unlock moves are excluded.

## Usage

### Development
```bash
npm run dev
```

### Production
```bash
npm start
```

### Build
```bash
npm run build
```

## API Endpoints

### Health Check
```
GET /health
```

Returns service health status. Returns 500 if error file exists, 200 otherwise.

## Architecture

### Service Structure

- `src/index.ts` - Express server entry point
- `src/infra/` - Infrastructure concerns (config, auth, observability, state helpers)
- `src/features/` - Feature modules (polling, events-read, rewards-cycle, bonus-cycle)
- `src/shared/` - Shared core helpers and shared types

### Polling Flow

1. Service polls Cirrus DB for events from configured protocol contracts
2. Events are mapped to Rewards actions based on hardcoded mappings
3. Actions are grouped by type (deposit/withdraw/occurred)
4. Batched transactions are posted to the Rewards contract
5. Last processed block numbers are tracked to avoid reprocessing

The event reads of one cycle are paged (`CIRRUS_PAGE_SIZE` rows per request,
each page starting after the last event id of the one before), and all of them
stop at the newest event id found when the cycle starts. Cirrus cuts a response
at its row limit without an error, and the reads share one cursor: each has to
be complete up to the same point, or the cursor passes events that were never
processed.

### Error Handling

- Duplicate transaction errors are handled gracefully
- Errors are logged but polling continues
- Failed events can be retried on next polling cycle
- Error file tracking for health monitoring

## Logging

The service uses structured logging with:
- Info logs for successful operations
- Error logs for failures with context
- Sensitive data redaction (API keys, tokens)
- Error file tracking for health monitoring

## Future Shared Extraction Candidates

- `src/infra/observability` (logger + error file sink)
- `src/infra/auth` (OAuth bootstrap/token flow)
- `src/infra/http` (API clients + retry + STRATO helper)
- `src/infra/state/atomicJson.store.ts`

### TokenRouter upgrade ordering

Deploy and initialize TokenRouter and wire ExternalAssetBridge before upgrading the poller. Set `TOKEN_ROUTER` and the valid nonzero `EXTERNAL_ASSET_BRIDGE_ADDRESS` in the deployment environment before restarting: missing `TOKEN_ROUTER` exits with code 2. A missing or invalid `EXTERNAL_ASSET_BRIDGE_ADDRESS` or `STRATO_NATIVE_BRIDGE` stops the poller at the first router-attributed activity, before it submits rewards or advances its cursor. Configure both addresses before processing new blocks, since skipped events advance with the poller cursor.
