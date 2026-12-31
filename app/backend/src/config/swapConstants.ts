// ============================================================================
// SWAP CONSTANTS
// ============================================================================

/**
 * Contract name constants for swap-related contracts
 */
const CONTRACT_PREFIX = "BlockApps-";

export const SWAP_CONTRACTS = {
  Token: `${CONTRACT_PREFIX}Token`,
  Pool: `${CONTRACT_PREFIX}Pool`,
  PoolFactory: `${CONTRACT_PREFIX}PoolFactory`,
  PoolSwap: `${CONTRACT_PREFIX}Pool-Swap`,
  StablePool: `${CONTRACT_PREFIX}StablePool`,
  StablePoolCoins: `${CONTRACT_PREFIX}StablePool-coins`,
  StablePoolTokenBalances: `${CONTRACT_PREFIX}StablePool-tokenBalances`,
} as const;

// ============================================================================
// DATABASE SELECT FIELDS
// ============================================================================

/**
 * Base fields for token selection in database queries
 */
export const SWAP_TOKEN_SELECT_FIELDS = [
  "address",
  "_name",
  "_symbol",
  "_totalSupply::text",
  "customDecimals",
  "status",
  `balances:${SWAP_CONTRACTS.Token}-_balances(user:key,balance:value::text)`,
  `images:${SWAP_CONTRACTS.Token}-images(value)`,
] as const;

/**
 * Complete fields for pool selection in database queries
 */
export const SWAP_POOL_SELECT_FIELDS = [
  "address",
  "swapFeeRate",
  "lpSharePercent",
  "aToBRatio::text", 
  "bToARatio::text",
  `tokenA:tokenA_fkey(${SWAP_TOKEN_SELECT_FIELDS.join(',')})`,
  "tokenABalance::text",
  `tokenB:tokenB_fkey(${SWAP_TOKEN_SELECT_FIELDS.join(',')})`,
  "tokenBBalance::text",
  `lpToken:lpToken_fkey(${SWAP_TOKEN_SELECT_FIELDS.join(',')})`,
  "isStable",
  "isPaused",
  "isDisabled",
] as const;

/**
 * Fields for swap history selection in database queries
 */
export const SWAP_HISTORY_SELECT_FIELDS = [
  "address",
  "id",
  "block_timestamp",
  "sender",
  "tokenIn",
  "tokenOut", 
  "amountIn::text",
  "amountOut::text",
  "pool:BlockApps-Pool(tokenA:tokenA_fkey(address,symbol:_symbol),tokenB:tokenB_fkey(address,symbol:_symbol),isStable)"
] as const;

// ============================================================================
// MULTI-HOP ROUTES (TokenRouter)
// ============================================================================

/** Route id carried in a trade's poolAddress: "route:<pool1>:<pool2>" (two hops) */
export const TRADE_ROUTE_ID_PREFIX = "route:";
export const TRADE_ROUTE_ID_PATTERN = /^route(:(0x)?[0-9a-fA-F]{40}){2}$/;

/** RouterTypes.RouteAction ordinals sent in RouteStepData.action */
export const ROUTE_ACTION = {
  SWAP_V2: 1,
  SWAP_STABLE: 2,
  SWAP_V3: 3,
} as const;
