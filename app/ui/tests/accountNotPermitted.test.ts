// isAccountNotPermittedOnNetwork of src/lib/utils.ts, against the errors viem
// really produces when a stand-in wallet refuses a request the way MetaMask
// does. Run with `node --experimental-strip-types --test tests/`.
import assert from 'node:assert/strict';
import test from 'node:test';
import { createWalletClient, custom } from 'viem';
import { isAccountNotPermittedOnNetwork } from '../src/lib/utils.ts';

const WALLET = '0xDbdB07A156D20E8B463Dcd381461F8564f3bB6cD';
const ROUTER = '0x1f0457d1d8c3f0da3e579be3843dd6e093163b84';
const DEPOSIT_ABI = [{
  type: 'function',
  name: 'depositETH',
  stateMutability: 'payable',
  inputs: [{ name: 'stratoRecipient', type: 'address' }, { name: 'targetStratoToken', type: 'address' }],
  outputs: [],
}] as const;

type Reply = { code: number; message: string; data?: unknown };
const refuse = ({ code, message, data }: Reply) => Object.assign(new Error(message), { code, data });

const NOT_PERMITTED: Reply = { code: -32602, message: 'Invalid parameters: must provide an Ethereum address.' };

// A wallet that answers each method with a fixed refusal
const wallet = (replies: Record<string, Reply>) =>
  createWalletClient({
    account: WALLET,
    transport: custom({
      request: async ({ method }: { method: string }) => {
        throw refuse(replies[method] ?? { code: -32601, message: `The method "${method}" does not exist / is not available.` });
      },
    }),
  });

const depositError = (replies: Record<string, Reply>) =>
  wallet(replies)
    .writeContract({ address: ROUTER, abi: DEPOSIT_ABI, functionName: 'depositETH', args: [WALLET, ROUTER], value: 1n, chain: null })
    .then(() => assert.fail('expected the wallet to refuse'), (error: unknown) => error);

test('refusal hidden behind the wallet_sendTransaction retry, as MetaMask mobile returns it', async () => {
  const error = await depositError({
    eth_sendTransaction: NOT_PERMITTED,
    wallet_sendTransaction: {
      code: -32603,
      message: 'Internal JSON-RPC error.',
      data: { code: -32604, message: 'this request method is not supported', cause: null },
    },
  });
  assert.equal(isAccountNotPermittedOnNetwork(error), true);
});

test('the same retry answered by a node that calls the method not found', async () => {
  const error = await depositError({
    eth_sendTransaction: NOT_PERMITTED,
    wallet_sendTransaction: {
      code: -32603,
      message: 'Internal JSON-RPC error.',
      data: { code: -32601, message: 'the method wallet_sendTransaction does not exist/is not available' },
    },
  });
  assert.equal(isAccountNotPermittedOnNetwork(error), true);
});

test('refusal reported directly when the wallet itself rejects the retry method', async () => {
  const error = await depositError({ eth_sendTransaction: NOT_PERMITTED });
  assert.equal(isAccountNotPermittedOnNetwork(error), true);
});

test('refused signature request', async () => {
  const error = await wallet({ eth_signTypedData_v4: NOT_PERMITTED })
    .signTypedData({
      domain: { name: 'Permit2', chainId: 11155111, verifyingContract: ROUTER },
      types: { Permit: [{ name: 'amount', type: 'uint256' }] },
      primaryType: 'Permit',
      message: { amount: 1n },
    })
    .then(() => assert.fail('expected the wallet to refuse'), (e: unknown) => e);
  assert.equal(isAccountNotPermittedOnNetwork(error), true);
});

test('the person rejecting in the wallet is not this refusal', async () => {
  const error = await depositError({ eth_sendTransaction: { code: 4001, message: 'User rejected the request.' } });
  assert.equal(isAccountNotPermittedOnNetwork(error), false);
});

test('another internal wallet error is not this refusal', async () => {
  const error = await depositError({
    eth_sendTransaction: {
      code: -32603,
      message: 'Internal JSON-RPC error.',
      data: { code: -32000, message: 'insufficient funds for gas * price + value' },
    },
  });
  assert.equal(isAccountNotPermittedOnNetwork(error), false);
});

test('errors raised by the page are not this refusal', () => {
  assert.equal(isAccountNotPermittedOnNetwork(new Error('Validation failed')), false);
  assert.equal(isAccountNotPermittedOnNetwork(undefined), false);
});
