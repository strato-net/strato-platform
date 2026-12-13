/**
 * The node turns ANY failure of the fee contract call (0xDEC1DE `decide()`,
 * which burns a fee voucher or transfers the $0.01 USDST fee) into the same
 * fixed rejection: "Rejected from mempool at Execution/Queued due to low
 * account balance (expected: 10000000000000000, actual: 0)". The numbers are a
 * placeholder, not the sender's real balance, and the check runs before the
 * call itself, so the call's arguments never cause it.
 */
const FEE_UNPAID = /low account balance \(expected: 10000000000000000,/;

export const FEE_UNPAID_HINT =
  "The network fee ($0.01 USDST, or one voucher) could not be paid by this account. " +
  "Check that the signing account holds USDST or a voucher. " +
  "This is unrelated to the call arguments.";

/**
 * Put a readable explanation in front of the node's fee-payment rejection,
 * keeping the node's own text below it. Any other message is returned as is.
 */
export function explainTxError(message: string): string {
  if (!FEE_UNPAID.test(message) || message.includes(FEE_UNPAID_HINT)) return message;
  return `${FEE_UNPAID_HINT}\n\nNode message: ${message}`;
}
