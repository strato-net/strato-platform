/**
 * Before each transaction the node calls 0xDEC1DE `decide()`, which runs the
 * installed fee router's payFees: it burns a fee voucher, or charges the legacy
 * USDST fee, or (once STRATO fees are active) charges the quoted STRATO fee,
 * buying any shortfall with USDST. The node turns ANY failure there into the
 * same fixed rejection: "Rejected from mempool at Execution/Queued due to low
 * account balance (expected: 10000000000000000, actual: 0)". The numbers are a
 * placeholder, not the fee or the sender's real balance, and the check runs
 * before the call itself, so the call's arguments never cause it.
 */
const FEE_UNPAID = /low account balance \(expected: 10000000000000000,/;

export const FEE_UNPAID_HINT =
  "The network fee for this transaction could not be paid by the signing account. " +
  "Check that it holds a fee voucher or enough tokens to pay the current fee " +
  "(USDST, or STRATO once STRATO fees are active). " +
  "This is unrelated to the call arguments.";

/**
 * Put a readable explanation in front of the node's fee-payment rejection,
 * keeping the node's own text below it. Any other message is returned as is.
 */
export function explainTxError(message: string): string {
  if (!FEE_UNPAID.test(message) || message.includes(FEE_UNPAID_HINT)) return message;
  return `${FEE_UNPAID_HINT}\n\nNode message: ${message}`;
}

/**
 * A toast description for an API error: the node's own message is capped at
 * `limit` characters, and the fee explanation (when it applies) is added on
 * top, so it never pushes the node's diagnostics out of the toast.
 */
export function errorToastDescription(raw: string, limit = 300): string {
  const capped = raw.length > limit ? `${raw.slice(0, limit)}…` : raw;
  return explainTxError(capped);
}
