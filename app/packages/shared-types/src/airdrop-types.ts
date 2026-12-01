/**
 * The STRATO airdrop as GET /api/airdrop reports it for the request's account.
 */
export interface AirdropView {
  /** When the claim window ends, unix seconds; 0 until claims open. */
  deadline: number;
  /** The 40-hex account the allocation was looked up for, no 0x; null without an identity or before claims open. */
  account: string | null;
  /** The account's allocation, wei as a decimal string; "0" when it has none. */
  allocation: string;
  claimed: boolean;
}
