import assert from "node:assert/strict";
import { test } from "node:test";
import { parseArgText, typedVariadicArg } from "./args";
import { parseUnsignedArgument, validateUnsignedTx } from "./walletTx";

// 2^256 - 1, the conventional "unlimited" ERC-20 approval (strato-net/private#59).
const MAX_UINT256 = "115792089237316195423570985008687907853269984665640564039457584007913129639935";
const spender = "5b8f21b53d3a5ea7dd66710ff18d161bb62e9a71";
const token = "efa890674cad5e3a7640bb720c2a70bf3ae76709";

test("max uint256 is exactly 2^256 - 1", () => {
  assert.equal(MAX_UINT256, (2n ** 256n - 1n).toString());
});

test("parseArgText keeps max uint256 as its exact decimal string", () => {
  assert.equal(parseArgText(MAX_UINT256), MAX_UINT256);
  assert.equal(parseArgText(`  ${MAX_UINT256}  `), MAX_UINT256);
  assert.deepEqual(parseArgText(`[${MAX_UINT256}, 1]`), [MAX_UINT256, 1]);
  // Small integers keep their numeric form.
  assert.equal(parseArgText("42"), 42);
});

test("typedVariadicArg keeps max uint256 exact under its declared type", () => {
  assert.deepEqual(typedVariadicArg("uint256", MAX_UINT256), { type: "uint256", value: MAX_UINT256 });
  assert.deepEqual(typedVariadicArg(" uint ", MAX_UINT256), { type: "uint", value: MAX_UINT256 });
});

test("parseUnsignedArgument keeps max uint256 exact in bare and cast form", () => {
  assert.equal(parseUnsignedArgument(MAX_UINT256), MAX_UINT256);
  assert.equal(parseUnsignedArgument(`uint(${MAX_UINT256})`), MAX_UINT256);
  assert.deepEqual(parseUnsignedArgument(`[uint(${MAX_UINT256}),7]`), [MAX_UINT256, 7]);
});

test("an external wallet signs approve(spender, max uint256) as requested", () => {
  // The payload MethodCaller builds: each arg wrapped with its declared type.
  const payload = {
    contractAddress: token,
    method: "approve",
    args: {
      spender: { type: "address", value: spender },
      value: { type: "uint256", value: parseArgText(MAX_UINT256) },
    },
  };
  const unsigned = {
    data: {
      nonce: 1,
      gasLimit: 600000,
      to: token,
      functionName: "approve",
      args: [`"${spender}"`, MAX_UINT256],
      network: "mercata",
      chainId: 123,
    },
  };
  assert.doesNotThrow(() => validateUnsignedTx(unsigned, "FUNCTION", payload, 123, undefined, ["spender", "value"]));
  // One unit less is a different transaction and must not be signed.
  const oneLess = (2n ** 256n - 2n).toString();
  assert.throws(
    () => validateUnsignedTx(
      { data: { ...unsigned.data, args: [`"${spender}"`, oneLess] } },
      "FUNCTION",
      payload,
      123,
      undefined,
      ["spender", "value"]
    ),
    /could not be verified/
  );
});
