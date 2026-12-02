export interface AirdropView {
  deadline: number; // unix seconds, 0 until claims open
  account: string | null; // 40 hex, no 0x
  allocation: string; // wei
  claimed: boolean;
}
