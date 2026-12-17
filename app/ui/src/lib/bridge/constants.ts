import type { Chain } from 'viem';
import { defineChain } from 'viem/utils';
import { ChainHints } from './types';

export const ExternalBridgeStatus = {
  NONE: 0,
  INITIATED: 1,
  PENDING_REVIEW: 2,
  READY: 3,
  COMPLETED: 4,
  CANCELLED: 5,
  REFUNDED: 6,
  ABORTED: 7,
  REFUND_PENDING: 8,
  REJECTED_NO_FUNDS: 9,
  CANCELLATION_PENDING: 10,
} as const;

// Core Constants
export const BRIDGE_SCOPES = {
  fund: { apiBase: "/bridge", pendingDepositsKey: "pendingDeposits" },
  trade: { apiBase: "/trade/bridge", pendingDepositsKey: "tradePendingDeposits" },
} as const;

export const NATIVE_TOKEN_ADDRESS = '0x0000000000000000000000000000000000000000' as const;
export const PERMIT2_ADDRESS = '0x000000000022D473030F116dDEE9F6B43aC78BA3' as const;
// Gas kept back from a native-token Max: DepositRouter.depositETH plus headroom
export const DEPOSIT_ETH_GAS_RESERVE = 150_000n;
export const EIP7702_DELEGATION_CODE_PATTERN = /^0xef0100[0-9a-f]{40}$/i;

export const EXTERNAL_BRIDGE_STATUS_LABELS: Record<number, { text: string; color: string }> = {
  1: { text: "Initiated", color: "bg-blue-500/15 text-blue-500" },
  2: { text: "Pending Review", color: "bg-amber-500/15 text-amber-500" },
  3: { text: "Ready", color: "bg-blue-500/15 text-blue-500" },
  4: { text: "Complete", color: "bg-emerald-500/15 text-emerald-500" },
  5: { text: "Canceled", color: "bg-red-500/15 text-red-500" },
  6: { text: "Refunded", color: "bg-emerald-500/15 text-emerald-500" },
  7: { text: "Aborted", color: "bg-red-500/15 text-red-500" },
  [ExternalBridgeStatus.CANCELLATION_PENDING]: { text: "Cancelation pending", color: "bg-amber-500/15 text-amber-600" },
};
export const UNKNOWN_BRIDGE_STATUS = { text: "Unknown", color: "bg-muted text-muted-foreground" };
export const EXTERNAL_DEPOSIT_REVIEW_STATUS_LABELS: Record<number, { text: string; color: string; description: string }> = {
  9: {
    text: "Rejected — no funds received",
    color: "bg-red-500/15 text-red-500",
    description: "No funds were received for this deposit. No STRATO assets were credited and no refund was issued.",
  },
  6: {
    text: "Refunded",
    color: "bg-emerald-500/15 text-emerald-500",
    description: "The original asset was returned to the sending wallet on the source network.",
  },
  8: {
    text: "Refund processing",
    color: "bg-blue-500/15 text-blue-500",
    description: "Your original asset is being returned to the sending wallet. No action is needed from you.",
  },
  0: {
    text: "Processing",
    color: "bg-amber-500/15 text-amber-500",
    description: "Your deposit is being processed. No action is needed from you.",
  },
  7: {
    text: "Rejected",
    color: "bg-red-500/15 text-red-500",
    description: "Your deposit was rejected. We are working on next steps. No action is needed from you.",
  },
};

// Legacy/native Completed and Aborted are normalized to 4 and 7 by the history API.
export const LEGACY_BRIDGE_STATUS_LABELS: Record<number, { text: string; color: string }> = {
  1: { text: "Initiated", color: "bg-blue-500/15 text-blue-500" },
  2: { text: "Pending", color: "bg-amber-500/15 text-amber-500" },
  4: { text: "Complete", color: "bg-emerald-500/15 text-emerald-500" },
  5: { text: "Swept", color: "bg-red-500/15 text-red-500" },
  6: { text: "On Hold", color: "bg-orange-500/15 text-orange-500" },
  7: { text: "Aborted", color: "bg-red-500/15 text-red-500" },
};
export const LEGACY_DEPOSIT_ON_HOLD = 6;

// UI Constants
export const ITEMS_PER_PAGE = 10;
export const RECENT_TRANSACTIONS_REFRESH_MS = 15_000;

export const BRIDGE_MODE_LABELS = {
  convert: {
    title: "Redeem to Stablecoins",
    description: "Redeem USDST back to external stablecoins",
    amountLabel: "Amount (USDST to bridge out)",
  },
  bridge: {
    title: "Bridge Out Your Tokens",
    description: "Bridge your tokens from STRATO to external networks",
    amountLabel: "Amount",
  },
} as const;

// Contract ABIs
export const ERC20_ABI = [
  {
    inputs: [{ name: 'owner', type: 'address' }],
    name: 'balanceOf',
    outputs: [{ name: '', type: 'uint256' }],
    stateMutability: 'view',
    type: 'function'
  },
  {
    inputs: [{ name: 'owner', type: 'address' }],
    name: 'nonces',
    outputs: [{ name: '', type: 'uint256' }],
    stateMutability: 'view',
    type: 'function'
  },
  {
    inputs: [
      { name: 'spender', type: 'address' },
      { name: 'amount', type: 'uint256' }
    ],
    name: 'approve',
    outputs: [{ name: '', type: 'bool' }],
    stateMutability: 'nonpayable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'owner', type: 'address' },
      { name: 'spender', type: 'address' }
    ],
    name: 'allowance',
    outputs: [{ name: '', type: 'uint256' }],
    stateMutability: 'view',
    type: 'function'
  }
] as const;

export const DEPOSIT_ROUTER_ABI = [
  // Functions
  {
    inputs: [
      { name: 'stratoAddress', type: 'address' },
      { name: 'targetStratoToken', type: 'address' }
    ],
    name: 'depositETH',
    outputs: [],
    stateMutability: 'payable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'stratoAddress', type: 'address' },
      { name: 'targetStratoToken', type: 'address' },
      { name: 'action', type: 'uint8' },
      { name: 'actionToken', type: 'address' },
      { name: 'minFinalOut', type: 'uint256' }
    ],
    name: 'depositETHWithAction',
    outputs: [],
    stateMutability: 'payable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'token', type: 'address' },
      { name: 'amount', type: 'uint256' },
      { name: 'stratoAddress', type: 'address' },
      { name: 'targetStratoToken', type: 'address' },
      { name: 'nonce', type: 'uint256' },
      { name: 'deadline', type: 'uint256' },
      { name: 'signature', type: 'bytes' }
    ],
    name: 'deposit',
    outputs: [],
    stateMutability: 'nonpayable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'token', type: 'address' },
      { name: 'amount', type: 'uint256' },
      { name: 'stratoAddress', type: 'address' },
      { name: 'targetStratoToken', type: 'address' },
      { name: 'action', type: 'uint8' },
      { name: 'actionToken', type: 'address' },
      { name: 'minFinalOut', type: 'uint256' },
      { name: 'nonce', type: 'uint256' },
      { name: 'deadline', type: 'uint256' },
      { name: 'signature', type: 'bytes' }
    ],
    name: 'depositWithAction',
    outputs: [],
    stateMutability: 'nonpayable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'token', type: 'address' },
      { name: 'amount', type: 'uint256' },
      { name: 'targetStratoToken', type: 'address' }
    ],
    name: 'canDeposit',
    outputs: [{ name: '', type: 'bool' }],
    stateMutability: 'view',
    type: 'function'
  },
  {
    inputs: [{ name: 'token', type: 'address' }],
    name: 'tokenConfig',
    outputs: [
      { name: 'min', type: 'uint96' },
      { name: 'isPermitted', type: 'bool' }
    ],
    stateMutability: 'view',
    type: 'function'
  },
  // Errors
  {
    inputs: [],
    name: 'UseDepositETH',
    type: 'error'
  },
  {
    inputs: [],
    name: 'BelowMinimum',
    type: 'error'
  },
  {
    inputs: [],
    name: 'ZeroAmount',
    type: 'error'
  },
  {
    inputs: [],
    name: 'PermitExpired',
    type: 'error'
  },
  {
    inputs: [],
    name: 'InvalidAddress',
    type: 'error'
  },
  {
    inputs: [],
    name: 'ETHTransferFailed',
    type: 'error'
  },
  {
    inputs: [],
    name: 'ArrayLengthMismatch',
    type: 'error'
  },
  {
    inputs: [],
    name: 'SameAddressProposed',
    type: 'error'
  },
  {
    inputs: [],
    name: 'SweepEthFailed',
    type: 'error'
  },
  {
    inputs: [],
    name: 'NotPermitted',
    type: 'error'
  },
  {
    inputs: [],
    name: 'InvalidPermissions',
    type: 'error'
  }
] as const;

export const STRATO_NATIVE_REPRESENTATION_BRIDGE_ABI = [
  {
    inputs: [
      { name: 'representationToken', type: 'address' },
      { name: 'amount', type: 'uint256' },
      { name: 'stratoRecipient', type: 'address' },
      { name: 'actionToken', type: 'address' },
      { name: 'minFinalOut', type: 'uint256' }
    ],
    name: 'requestRedemptionWithRoute',
    outputs: [],
    stateMutability: 'nonpayable',
    type: 'function'
  },
  {
    inputs: [
      { name: 'representationToken', type: 'address' },
      { name: 'amount', type: 'uint256' },
      { name: 'stratoRecipient', type: 'address' }
    ],
    name: 'requestRedemption',
    outputs: [],
    stateMutability: 'nonpayable',
    type: 'function'
  }
] as const;

// Chain Management
export const SUPPORTED_CHAINS = {
  MAINNET: 1,
  SEPOLIA: 11155111,
  POLYGON: 137,
  POLYGON_AMOY: 80002,
  OPTIMISM: 10,
  BASE: 8453,
  BASE_SEPOLIA: 84532,
  LINEA: 59144,
  LINEA_SEPOLIA: 59141,
  ARBITRUM: 42161,
  ARBITRUM_NOVA: 42170,
  BSC: 56,
  AVALANCHE: 43114,
  ROBINHOOD: 4663,
  ROBINHOOD_TESTNET: 46630,
  HYPEREVM: 999,
} as const;

export const BRIDGE_NETWORK_NAMES: Record<number, string> = {
  [SUPPORTED_CHAINS.MAINNET]: "Ethereum Mainnet",
  [SUPPORTED_CHAINS.SEPOLIA]: "Ethereum Sepolia",
  [SUPPORTED_CHAINS.BASE]: "Base",
  [SUPPORTED_CHAINS.BASE_SEPOLIA]: "Base Sepolia",
  [SUPPORTED_CHAINS.LINEA]: "Linea",
  [SUPPORTED_CHAINS.LINEA_SEPOLIA]: "Linea Sepolia",
  [SUPPORTED_CHAINS.ROBINHOOD]: "Robinhood Chain",
  [SUPPORTED_CHAINS.ROBINHOOD_TESTNET]: "Robinhood Chain Testnet",
  [SUPPORTED_CHAINS.HYPEREVM]: "HyperEVM",
};

/** Robinhood Chain mainnet — not in viem/chains; used by wagmi + resolveViemChain */
export const robinhood = defineChain({
  id: SUPPORTED_CHAINS.ROBINHOOD,
  name: "Robinhood Chain",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: {
    default: { http: ["https://rpc.mainnet.chain.robinhood.com"] },
  },
  blockExplorers: {
    default: {
      name: "Explorer",
      url: "https://robinhoodchain.blockscout.com",
    },
  },
});

/** Robinhood Chain Testnet — not in viem/chains; used by wagmi + resolveViemChain */
export const robinhoodTestnet = defineChain({
  id: SUPPORTED_CHAINS.ROBINHOOD_TESTNET,
  name: "Robinhood Chain Testnet",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: {
    default: { http: ["https://rpc.testnet.chain.robinhood.com"] },
  },
  blockExplorers: {
    default: {
      name: "Explorer",
      url: "https://explorer.testnet.chain.robinhood.com",
    },
  },
});

/** HyperEVM — not in viem/chains; used by wagmi + resolveViemChain */
export const hyperEvm = defineChain({
  id: SUPPORTED_CHAINS.HYPEREVM,
  name: "HyperEVM",
  nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: {
    default: { http: ["https://rpc.hyperliquid.xyz/evm"] },
  },
  blockExplorers: {
    default: {
      name: "Explorer",
      url: "https://hyperevmscan.io",
    },
  },
});

const chainCache = new Map<number, Chain>();

export async function resolveViemChain(
  chainId: number | string, 
  hints: ChainHints = {}
): Promise<Chain> {
  // Normalize chain ID to number
  const id = typeof chainId === 'string' ? Number(chainId) : chainId;
  if (Number.isNaN(id)) {
    throw new Error(`Invalid chainId: ${chainId}`);
  }

  // Check cache first
  const cached = chainCache.get(id);
  if (cached) return cached;

  // Try to load built-in chain
  const builtInChain = await loadBuiltInChain(id);
  if (builtInChain) {
    return cacheChain(id, builtInChain);
  }

  // Create custom chain from hints
  return cacheChain(id, createCustomChain(id, hints));
}

async function loadBuiltInChain(id: number): Promise<Chain | null> {
  try {
    const chains = await import('viem/chains');
    
    switch (id) {
      case SUPPORTED_CHAINS.MAINNET:            return chains.mainnet;
      case SUPPORTED_CHAINS.SEPOLIA:            return chains.sepolia;
      case SUPPORTED_CHAINS.POLYGON:            return chains.polygon;
      case SUPPORTED_CHAINS.POLYGON_AMOY:       return chains.polygonAmoy;
      case SUPPORTED_CHAINS.OPTIMISM:           return chains.optimism;
      case SUPPORTED_CHAINS.BASE:               return chains.base;
      case SUPPORTED_CHAINS.BASE_SEPOLIA:       return chains.baseSepolia;
      case SUPPORTED_CHAINS.LINEA:              return chains.linea;
      case SUPPORTED_CHAINS.LINEA_SEPOLIA:      return chains.lineaSepolia;
      case SUPPORTED_CHAINS.ARBITRUM:           return chains.arbitrum;
      case SUPPORTED_CHAINS.ARBITRUM_NOVA:      return chains.arbitrumNova;
      case SUPPORTED_CHAINS.BSC:                return chains.bsc;
      case SUPPORTED_CHAINS.AVALANCHE:          return chains.avalanche;
      case SUPPORTED_CHAINS.ROBINHOOD:           return robinhood;
      case SUPPORTED_CHAINS.ROBINHOOD_TESTNET:  return robinhoodTestnet;
      case SUPPORTED_CHAINS.HYPEREVM:           return hyperEvm;
      default:                                  return null;
    }
  } catch {
    return null;
  }
}

function createCustomChain(id: number, hints: ChainHints): Chain {
  const {
    name = `Chain ${id}`,
    rpcUrl,
    blockExplorerUrl,
    nativeName = 'Ether',
    nativeSymbol = 'ETH',
    decimals = 18,
  } = hints;

  return defineChain({
    id,
    name,
    nativeCurrency: { 
      name: nativeName, 
      symbol: nativeSymbol, 
      decimals 
    },
    rpcUrls: rpcUrl 
      ? { 
          default: { http: [rpcUrl] }, 
          public: { http: [rpcUrl] } 
        } 
      : { 
          default: { http: [] }, 
          public: { http: [] } 
        },
    blockExplorers: blockExplorerUrl 
      ? { 
          default: { 
            name: 'explorer', 
            url: blockExplorerUrl 
          } 
        } 
      : undefined,
  });
}

function cacheChain(id: number, chain: Chain): Chain {
  chainCache.set(id, chain);
  return chain;
}

export async function primeChainsFromApi(
  configs: Array<{
    chainId: string | number;
    chainName?: string;
    rpcUrl?: string;
    explorer?: string;
  }>
): Promise<void> {
  await Promise.all(
    configs.map(cfg =>
      resolveViemChain(cfg.chainId, {
        name: cfg.chainName,
        rpcUrl: cfg.rpcUrl,
        blockExplorerUrl: cfg.explorer,
      })
    )
  );
}

export function clearChainCache(): void {
  chainCache.clear();
}

export function getCachedChains(): Map<number, Chain> {
  return new Map(chainCache);
}

export type { Chain } from 'viem';
