import { BridgeToken, BridgeTransactionResponse, BridgeTransactionTab, WithdrawalRequestParams, TransactionResponse, WithdrawalSummaryResponse, DepositAction } from "@strato/shared-types";
import type { WalletTxProgressHandler } from "@/lib/axios";
import type { DepositStep } from "@/components/bridge/DepositProgressModal";

export interface BalanceResponse {
  balance: string;
}

export interface TokenDisplayMetadata {
  _symbol: string;
  customDecimals: number;
}

export interface BridgeResponse {
  success: boolean;
  data?: TransactionResponse;
}

export interface WithdrawalRequestOptions {
  walletAuth?: boolean;
  walletTxProgress?: WalletTxProgressHandler;
}

export type NetworkSummary = {
  chainId: string;
  chainName: string;
  enabled: boolean;
  depositRouter: string;
};

export type TradeBridgeCatalog = {
  availableNetworks: NetworkSummary[];
  bridgeableTokens: BridgeToken[];
  selectedNetwork: string | null;
  setSelectedNetwork: (networkName: string) => void;
  loading: boolean;
};

export interface WithdrawalWidgetProps {
  catalog: TradeBridgeCatalog;
  active: boolean;
  feeBalancesReady: boolean;
  onPendingChange: (pending: boolean) => void;
  onSubmitted?: () => void;
}

export type AutoRouteDepositResult = {
  txHash: `0x${string}`;
  status: "pending" | "confirmed";
  type: "approval" | "deposit";
};

/** A bridge transactions read; `failed` tells a failed read from an empty list */
export type BridgeTransactionsResult = BridgeTransactionResponse & { failed?: boolean };

export type BridgeContextType = {
  scope: "fund" | "trade";
  pendingDepositsKey: string;
  loading: boolean;
  error: string | null;
  availableNetworks: NetworkSummary[];
  bridgeableTokens: BridgeToken[];
  depositActions: DepositAction[];
  selectedNetwork: string | null;
  selectedToken: BridgeToken | null;
  // Navigation state for bridge transactions
  targetTransactionTab: BridgeTransactionTab | null;
  setTargetTransactionTab: (tab: BridgeTransactionTab | null) => void;
  requestWithdrawal: (params: WithdrawalRequestParams, options?: WithdrawalRequestOptions) => Promise<BridgeResponse>;
  useBalance: (tokenAddress: string | null) => {
    data: { 
      balance: string; 
      formatted: string;
    } | null;
    isLoading: boolean;
    isError: boolean;
    error: Error | null;
    refetch: () => Promise<void>;
  };
  setSelectedNetwork: (networkName: string) => void;
  setSelectedToken: (token: BridgeToken | null) => void;
  loadNetworksAndTokens: () => Promise<void>;
  /** Earn/forge deposit actions; needs a signed-in session */
  loadDepositActions: () => void;
  /** Select Bridge In network + route whose stratoToken matches (Explore Buy deep-link). */
  selectTokenByStratoAddress: (stratoAddress: string) => Promise<boolean>;
  // Bridge transaction functions
  fetchDepositTransactions: (rawParams?: Record<string, string | undefined>, context?: string) => Promise<BridgeTransactionsResult>;
  fetchWithdrawTransactions: (rawParams?: Record<string, string | undefined>, context?: string) => Promise<BridgeTransactionsResult>;
  // Withdrawal summary
  withdrawalSummary: WithdrawalSummaryResponse | null;
  loadingWithdrawalSummary: boolean;
  fetchWithdrawalSummary: (showLoading?: boolean) => Promise<void>;
  // Deposit refresh trigger
  depositRefreshKey: number;
  triggerDepositRefresh: () => void;
  // Withdrawal refresh trigger
  withdrawalRefreshKey: number;
  triggerWithdrawalRefresh: () => void;
};

export interface ContractValidationResult {
  isValid: boolean;
  error?: string;
  isAllowed?: boolean;
  minAmount?: string;
  depositAmount?: string;
}

// Transaction Detail Interfaces
export interface DepositTransaction {
  block_timestamp: string;
  chainId?: number;
  from: string;
  to: string;
  amount: string;
  txHash?: string;
  token?: string;
  key?: string;
  depositStatus?: string;
  tokenSymbol?: string;
  ethTokenName?: string;
  ethTokenSymbol?: string;
  ethTokenAddress?: string;
}

export interface WithdrawTransaction {
  block_timestamp: string;
  from: string;
  to: string;
  destChainId?: number;
  amount: string;
  txHash?: string;
  token?: string;
  key?: string;
  withdrawalStatus?: string;
  tokenSymbol?: string;
  ethTokenSymbol?: string;
  ethTokenAddress?: string;
}

export interface TokenParams {
  tokenAddress: string;
  userAddress: string;
  chainId: string;
  decimals?: string;
}

export interface ValidationParams {
  depositRouterAddress: string;
  amount: string;
  decimals: string;
  chainId: string;
  tokenAddress: string;
  targetStratoToken: string;
}

export interface Permit2ApprovalResult {
  isApproved: boolean;
  currentAllowance: bigint;
}

export interface Permit2Params {
  token: string;
  owner: string;
  amount: bigint;
  chainId: string;
}

export interface TokenApprovalParams extends Permit2Params {
  spender: string;
}

export interface NativeRedemptionParams {
  actionIntent?: { actionToken: string; minFinalOut: bigint };
  bridge: string;
  token: string;
  amount: bigint;
  recipient: string;
  account: string;
  chainId: string;
}

export interface Permit2Domain {
  name: string;
  chainId: number;
  verifyingContract: `0x${string}`;
}

export interface Permit2Types {
  [key: string]: Array<{ name: string; type: string }>;
}

// Chain Management Types
export interface ChainHints {
  name?: string;
  rpcUrl?: string;
  blockExplorerUrl?: string;
  nativeSymbol?: string;
  nativeName?: string;
  decimals?: number;
}

export type SupportedChainId =
  | 1
  | 11155111
  | 137
  | 80002
  | 10
  | 8453
  | 84532
  | 59144
  | 59141
  | 42161
  | 42170
  | 56
  | 43114
  | 4663
  | 46630
  | 999;

// Error handling types
export interface BridgeError {
  code?: string;
  reason?: string;
  data?: `0x${string}`;
  message: string;
  userMessage: string;
}

/** A submitted deposit kept in localStorage until the bridge API reports it */
export interface PendingDeposit {
  externalChainId: number;
  externalTxHash: string;
  type: "bridge" | "saving" | "forge";
  finalTokenSymbol?: string;
  finalAmount?: string;
  DepositInfo: {
    externalSender: string;
    stratoRecipient: string;
    stratoToken: string;
    stratoTokenAmount: string;
    bridgeStatus: string;
  };
  block_timestamp: string;
  stratoTokenSymbol: string;
  externalName: string;
  externalSymbol: string;
}

export interface BridgeContext {
  selectedToken: BridgeToken;
  selectedNetwork: string;
  amount: string;
  userAddress: string;
  address: string;
  activeChainId: string;
  depositRouter: string;
  depositAmount: bigint;
  isNative: boolean;
}

export interface AutoRouteQuoteBinding {
  routeType?: "standard" | "native";
  externalBridge?: string;
  externalChainId: string;
  externalToken: string;
  targetStratoToken: string;
  externalAmount: bigint;
  externalDecimals: number;
  tokenOut: string;
  slippageBps: number;
}

export interface AutoRouteDepositProgress {
  step: DepositStep;
  txHash?: string;
  error?: string;
  approvalRequired: boolean;
  permitRequired: boolean;
  isRedemption: boolean;
  chainId: number;
}

export interface WithdrawalPreview {
  externalAmount: string;
  escrowAmount: string;
  manualReview: boolean;
}

export interface WithdrawalConfirmation {
  selectionKey: string;
  route: BridgeToken;
  networkName: string;
  recipient: string;
  preview: WithdrawalPreview;
}
