# Transactions & Fees

This page covers:

- the transaction types STRATO accepts
- the three ways to sign a transaction
- nonces and limits
- how fees are charged
- simulating a transaction and following it to a result

All contracts run on SolidVM. There is no EVM execution engine.

## Transaction Types

| Type | What it carries | Typical source |
|------|-----------------|----------------|
| **Function call** (`MessageTX`) | `to`, `funcName`, string `args`, `nonce`, `gasLimit`, `network`, optional `attribution` | Bloc API, the STRATO app, STRATO wallet |
| **Contract creation** (`ContractCreationTX`) | SolidVM source `code`, `contractName`, `args` | Bloc API (`CONTRACT` payload) |
| **Ethereum transaction** (`EthereumTX`) | Standard Ethereum fields: `nonce`, `gasPrice`, `gasLimit`, `to`, `value`, `data` | `eth_sendRawTransaction` from EVM tooling |

### Signature formats

- **STRATO legacy.** An RLP-encoded function call or contract creation, signed over its hash, with `v` = 27/28.
- **EIP-712 (typed).** A function call signed as EIP-712 typed data and sent in an EIP-2718-style envelope (`type byte || RLP`). In JSON it has `txVersion` ≥ 1. Wallets such as MetaMask use this.
    - Domain: `{ name: "STRATO", version: "1" }`
    - Type: `Transaction(address to,string funcName,string[] args,uint256 nonce,uint256 gasLimit,string network)`
    - If the transaction has an attribution, the type gets a trailing `bytes attribution` field.
- **Ethereum legacy.** A 9-field RLP transaction with an EIP-155 `v` (chain ID included) or a pre-EIP-155 `v` of 27/28. Use the chain IDs in [JSON-RPC](../reference/json-rpc.md#chain-ids).

### How Ethereum transactions run

- **Value transfer with empty `data`:** moves the native token. That is STRATO from the network's STRATO-gas fork height (see [Networks](networks.md#fork-heights)) and USDST before it. From that height the transfer must be a type-2 (EIP-1559) envelope.
- **Call with `data`:** the 4-byte selector is matched to a SolidVM function on the target contract, and the arguments are ABI-decoded.
- **Contract creation with EVM bytecode:** rejected.
- **Typed Ethereum envelopes:** accepted from the STRATO-gas fork height. Before it, only legacy transactions are.

## Signing Paths

| Path | Who signs | How |
|------|-----------|-----|
| **1. Server-side (Vault)** | The Vault, with the user's custodial key | `POST /bloc/v2.2/transaction` with a bearer token |
| **2. Client-signed** | Your code, with your own key | Build the transaction, sign it, then submit to `POST /strato-api/eth/v1.2/transaction` (JSON) or `eth_sendRawTransaction` (RLP) |
| **3. External wallet in the app** | MetaMask or the STRATO wallet extension | The app builds the unsigned transaction, the wallet signs it with EIP-712, and the signed transaction is submitted |

### 1. Server-side signing

Send the [Bloc transaction body](../reference/strato-node-api.md#transaction-request-body) with an OAuth token. The node looks up your key in the Vault, fills in nonces, signs and submits. The [App API](../reference/api.md) write endpoints also use this path.

```bash
curl -s -X POST "https://app.testnet.strato.nexus/bloc/v2.2/transaction?resolve" \
  -H "Authorization: Bearer $ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"txs":[{"type":"FUNCTION","payload":{"contractAddress":"<address>","method":"set","args":{"_x":5}}}]}'
```

### 2. Client-signed

1. `POST /bloc/v2.2/transaction/unsigned` with your `address` and the transactions. No token is needed. Each result has `data`: `nonce`, `gasLimit`, `to`, `functionName`, `args`, `network`.
2. Sign the EIP-712 typed data above with `network` set to the value you submit. The STRATO wallet and app use `"STRATO"`.
3. `POST /strato-api/eth/v1.2/transaction`:

    ```json
    { "nonce": 12, "gasLimit": 32100000000, "to": "<address>", "funcName": "set", "args": ["5"],
      "network": "STRATO", "r": "<64 hex>", "s": "<64 hex>", "v": "1b", "txVersion": 1 }
    ```

4. Poll for the result (see [Transaction results](#transaction-results)).

With EVM tooling, sign a legacy Ethereum transaction and send it with [`eth_sendRawTransaction`](../reference/json-rpc.md#writes).

### 3. External wallet in the app

When you connect MetaMask or the STRATO wallet extension to the app, the backend builds unsigned transactions and the wallet signs them with EIP-712.

These calls are routed through your on-chain **User wallet contract**. The Bloc `?username=` option wraps each contract call as `User.callContract(...)`, or `User.createContract(...)` for deployments. The contract being called sees your User wallet as `msg.sender`.

Signing in with Ethereum (SIWE) is not supported. See [Identity & Vault](identity-and-vault.md).

## Nonces

- A transaction runs only when its `nonce` equals the sender's current nonce. The node rejects transactions whose nonce is lower than that.
- To read the current nonce:
    - `GET /strato-api/eth/v1.2/account?address=<address>` (the `nonce` field)
    - `eth_getTransactionCount`
- If you leave out `txParams.nonce`, Bloc assigns sequential nonces within a request. For many concurrent requests from one account, use `POST /bloc/v2.2/transaction/parallel`, which keeps a 10-second per-address nonce cache.
- When you sign yourself and send several transactions, give each one the next nonce in sequence.

## Limits

These are set per node when it starts (see [Node configuration](../node/configuration.md)):

| Flag | Default | Effect |
|------|---------|--------|
| `--txSizeLimit` | `2097152` bytes (2 MiB) | Larger transactions are rejected at submission, in the pool, and at execution |
| `--maxTxsPerBlock` | `500` | Maximum transactions per block |

nginx also limits request bodies to 4 MB (1 MB for `/api`).

Gas does not determine the fee charged. `eth_gasPrice` returns the current block's flat fee spread over the fixed gas estimate, so the wallet's total comes to about $0.01 in STRATO. Changing gas settings changes the wallet's estimate, not the fee charged. The only per-transaction cost is the fee below.

## Fees

Every transaction pays a flat **$0.01** fee **before it runs**, with the first of these the sender has:

1. **One voucher.**
2. **$0.01 worth of STRATO.**
3. **USDST for the shortfall.** A sender short of STRATO buys exactly the missing amount from the STRATO/USDST pool with its own USDST. The purchase is capped at its time-weighted value plus a bounded premium, and is refused above that.

A sender with none of these has not paid, and the transaction is rejected before it runs.

### How the fee is charged

1. For each transaction, `vm-runner` calls `decide()` on the **Decider** contract at `0xDEC1DE`.
2. Decider asks **DeciderState** (`0xDEC1DE02`) for the current fee contract, then `delegatecall`s that contract's `payFees()` as the sender.
3. `FeeRouter.payFees()` tries to burn 1 voucher (the voucher token at `0x100e`).
4. If that fails, it moves the block's STRATO fee from the sender to the fee address `0xdead5712a70000000000000000000dead5712a70`. STRATO's total supply does not change, and nothing is split with validators.
5. If the fee can't be paid, the transaction is rejected for insufficient funds and does not run.
6. Once the fee is paid, it is kept **even if the transaction reverts**.

### How the STRATO amount is priced

- Once per block, before the block's transactions, `FeeRouter` prices $0.01 in STRATO from the canonical STRATO/USDST v3 pool's time-weighted average price. Every transaction in the block pays that amount.
- If the pool can't be priced, the previous quote stays in force.
- Before a router has its first price, only a voucher can pay.
- Each payment emits `FeePaid` and `GasFeeReceipt` with the method (voucher, STRATO, or USDST swap), the amount and the price version.

### Fee contract per network

DeciderState's owner can install a different fee contract with `updatePayFeeContract`. Read the current one from `DeciderState.currentFeeContract`.

| Network | Active fee contract | STRATO fees from block |
|---------|---------------------|------------------------|
| Mainnet (upquark) | `FeeRouter` at `a048042f09cccba12753adcd1fb7aff951934580` (December 2026) | 1,000,000 |
| Testnet (helium) | A separately installed `FeeRouter` | 900,000 |

Before those heights the fee was one voucher or 0.01 USDST, sent to FeeCollector (`0x100d`).

Block rewards are paid through a separate hook; see [Consensus](consensus.md).

### Cost of multi-transaction requests

The fee applies per transaction, so:

- A Bloc request with N transactions costs N fees (or N vouchers). The same applies to `/transaction/parallel`.
- Many app actions send two transactions (an approval, then the action), which pays the fee twice.

Check your voucher balance with `GET /api/vouchers/balance`.

## Simulation and Tracing

| Tool | Use |
|------|-----|
| `POST /bloc/v2.2/transaction/simulate` | Dry-run a Bloc transaction body. No token is needed (pass `address` in the body). Add `?trace` for a call-frame trace (single transaction only) and `?username=` to simulate through your User wallet. The result has `status`, `gasUsed`, `response`, `events`, `error` and `trace`. Rate-limited per client. |
| `eth_call` | Read-only function calls through [JSON-RPC](../reference/json-rpc.md) |
| `strato_simulateV1`, `strato_traceCall`, `strato_traceTransaction`, `strato_traceBlock*` | Sandboxed simulation and tracing over JSON-RPC. Blocked on public `/rpc` unless the node runs with `--publicStratoRpc`. |
| `debug_traceBlockByHash` | Call frames for a mined block, from stored results |

## Transaction Results

Submitting returns a transaction hash right away. Follow it with any of these:

| Endpoint | Pending | Done |
|----------|---------|------|
| `GET /bloc/v2.2/transactions/{hash}/result` | `"status": "Pending"` | `"Success"` or `"Failure"`, with `txResult` |
| `POST /bloc/v2.2/transactions/results` (body: array of hashes) | same | same |
| `GET /strato-api/eth/v1.2/transactionResult/{hash}` | `[]` | `[{ "status": "success", "message": "Success!", ... }]` |
| `eth_getTransactionReceipt` | `null` | Receipt with `status` and `logs` |

Adding `?resolve` to Bloc submit or result calls makes the server wait up to about 10 seconds before it responds. For longer waits, poll every few seconds.

```bash
curl -s "https://app.testnet.strato.nexus/bloc/v2.2/transactions/<hash>/result"
```

```json
{
  "status": "Success",
  "hash": "23f5f4a7a87ac571ba473ee7659fa14bc72da954213b273b56128227b9ac1025",
  "txResult": {
    "status": "success",
    "message": "Success!",
    "blockHash": "f857bcd50750f99e4a8138d47cfd40b602fc31b5987229afae972316edf4bdad",
    "contractsCreated": []
  },
  "data": null
}
```

On `Failure`, `txResult.message` holds the revert reason.

## Related Docs

- [Core Platform API](../reference/strato-node-api.md)
- [JSON-RPC](../reference/json-rpc.md)
- [Identity & Vault](identity-and-vault.md)
- [Consensus](consensus.md)
- [Tokenomics](../tokenomics.md)
