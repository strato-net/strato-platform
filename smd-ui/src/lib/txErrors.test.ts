import assert from "node:assert/strict";
import { test } from "node:test";
import { FEE_UNPAID_HINT, errorToastDescription, explainTxError } from "./txErrors";

// The node's text when the fee contract call fails (strato-net/private#59).
const FEE_REJECTION =
  "Rejected from mempool at Execution/Queued due to low account balance (expected: 10000000000000000, actual: 0)";

test("a fee-payment rejection is explained and keeps the node's text", () => {
  const message = explainTxError(FEE_REJECTION);
  assert.ok(message.startsWith(FEE_UNPAID_HINT));
  assert.match(message, /network fee/);
  assert.match(message, /voucher/);
  assert.doesNotMatch(message, /\$0\.01/);
  assert.match(message, /unrelated to the call arguments/);
  assert.ok(message.endsWith(`Node message: ${FEE_REJECTION}`));
});

test("explaining an explained message changes nothing", () => {
  const once = explainTxError(FEE_REJECTION);
  assert.equal(explainTxError(once), once);
});

test("other errors pass through unchanged", () => {
  for (const message of [
    "Rejected from mempool at Promotion/Queued due to low account balance (expected: 21000, actual: 0)",
    "Rejected from mempool at Execution/Queued due to tx nonce (expected: 3, actual: 2)",
    "Transaction failed",
    "",
  ]) {
    assert.equal(explainTxError(message), message);
  }
});

test("an explained fee error keeps the whole node rejection in the toast", () => {
  const description = errorToastDescription(FEE_REJECTION);
  assert.ok(description.length > 300);
  assert.equal(description, explainTxError(FEE_REJECTION));
  assert.ok(description.endsWith(`Node message: ${FEE_REJECTION}`));
  assert.match(description, /\(expected: 10000000000000000, actual: 0\)/);
});

test("other long errors are still capped in the toast", () => {
  const long = "x".repeat(400);
  assert.equal(errorToastDescription(long), `${"x".repeat(300)}…`);
  assert.equal(errorToastDescription("short"), "short");
});
