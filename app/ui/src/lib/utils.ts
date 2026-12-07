import { clsx, type ClassValue } from "clsx"
import { twMerge } from "tailwind-merge"

export function cn(...inputs: ClassValue[]) {
  return twMerge(clsx(inputs))
}

export function calculateLTV(token) {
  const DECIMALS = 18n;

  const value = BigInt(token.value);
  const price = BigInt(token.price);
  // Assume value is in smallest units (e.g., wei), divide by 10^18 to get token amount
  const tokenAmount = value / 10n ** DECIMALS;
  // Collateral value in base units (e.g., wei of USD)
  const collateralValue = tokenAmount * price;
  // Loan amount in base units (same as `value`)
  const loanValue = value;
  const ltv = (loanValue * 10000n) / collateralValue; // Multiplied by 10000 for 2 decimal precision
  return Number(ltv) / 100;
}

export function truncateToTwoDecimals(num: number): number {
  return Math.floor(num * 100) / 100;
}

export function formatNumberForMobile(numStr: string): string {
  const num = parseFloat(numStr);
  
  if (isNaN(num)) return "0.00";
  
  // For very small numbers, show in exponential format with first 2 digits
  if (num < 0.01 && num > 0) {
    return num.toExponential(1);
  }
  
  // For larger numbers, truncate to 2 decimal places
  if (num >= 1000000) {
    return (num / 1000000).toFixed(1) + "M";
  } else if (num >= 1000) {
    return (num / 1000).toFixed(1) + "K";
  } else {
    return num.toFixed(2);
  }
}

// wagmi's MetaMask connector. Match on `type`, not `id`: the copy RainbowKit
// connects with carries RainbowKit's wallet id ("metaMask"), while the one
// wagmi reconnects with after a reload keeps its own ("metaMaskSDK").
export const isMetaMaskConnector = (connector?: { type?: string } | null): boolean =>
  connector?.type === "metaMask";

// True when MetaMask is connected as a separate app that the page has to bring
// to the front (a phone browser with no MetaMask inside it). The handling keyed
// on this is enabled for MetaMask only; if another wallet shows the same failure
// (a wallet prompt that never appears), consider enabling it for that wallet too.
export const isRemoteMetaMask = (connector?: { type?: string } | null): boolean =>
  isMetaMaskConnector(connector) &&
  !(window as { ethereum?: { isMetaMask?: boolean } }).ethereum?.isMetaMask;

// True when the wallet refused a request because the connected account is not
// permitted on the request's network. MetaMask mobile permits a network that a
// page adds after connecting without any account on it, then refuses every
// request there before showing a prompt (MetaMask/metamask-mobile#40127).
// viem retries a refused eth_sendTransaction as wallet_sendTransaction, which
// MetaMask hands to its network provider, so the refusal also arrives as an
// internal error (-32603) carrying that provider's "unknown method" answer.
export const isAccountNotPermittedOnNetwork = (error: unknown): boolean => {
  type WalletError = { code?: unknown; message?: string; details?: string; data?: unknown; cause?: unknown };
  let current = error as WalletError | undefined;
  for (let depth = 0; current && depth < 8; depth++) {
    if (`${current.message} ${current.details}`.includes("must provide an Ethereum address")) return true;
    const upstream = current.code === -32603 ? (current.data as { code?: unknown } | undefined)?.code : undefined;
    if (upstream === -32601 || upstream === -32604 || upstream === -32004) return true;
    current = current.cause as WalletError | undefined;
  }
  return false;
};
