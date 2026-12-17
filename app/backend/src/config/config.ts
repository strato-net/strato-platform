import { fetchOpenIdConfig, getServiceToken } from "../utils/authHelper";
import { JSONWebKeySet } from "jose";

// Load local .env files when not in production
if (process.env.NODE_ENV !== "production") {
  require("dotenv").config();
}

// Verify the env vars. The OpenID discovery URL is needed to verify the
// access tokens of logged-in users (its JWKS); the node's read APIs and the
// unsigned-transaction endpoints are open, so no client credentials are needed
// to call them on behalf of anonymous users.
if (!process.env.OAUTH_DISCOVERY_URL) {
  throw new Error("OAUTH_DISCOVERY_URL is not defined");
}
if (!process.env.NODE_URL) {
  throw new Error("NODE_URL is not defined");
}

// TODO: potentially add the TTL for cached values, to update values after a period of time
export let openIdTokenEndpoint: string | undefined;
export let openIdJwks: JSONWebKeySet | undefined;
/**
 * Init function to be called from the App.js to make sure the app is served after the token endpoint is asynchronously fetched from OpenID Discovery URL 
 */
export async function initOpenIdConfig() {
  const { tokenEndpoint, jwks } = await fetchOpenIdConfig(process.env.OAUTH_DISCOVERY_URL);
  openIdTokenEndpoint = tokenEndpoint;
  openIdJwks = jwks;
}

// Optional OAuth client credentials. When present, anonymous requests to the
// node carry a client-credentials ("service") token, as they did when the
// node's APIs required one; when absent they are sent unauthenticated.
export const clientId = process.env.OAUTH_CLIENT_ID;
export const clientSecret = process.env.OAUTH_CLIENT_SECRET;
export const hasClientCredentials = Boolean(clientId && clientSecret);
export const nodeUrl = process.env.NODE_URL;

// Partner referrals service (app/services/partner-referrals): where a new
// account that arrived through a partner ref link is recorded. Unset, ref
// links are not recorded.
export const partnerReferralsUrl = process.env.PARTNER_REFERRALS_URL?.replace(/\/$/, "");
export const partnerReferralsKey = process.env.PARTNER_INTERNAL_KEY;

// Direct Postgres access to cirrus DB (used instead of Cirrus/PostgREST for heavy queries)
export const cirrusDbName = "cirrus";

// Rows per page when a Cirrus read pages through every match (cirrusGetAll).
// Below the 10,000-row PostgREST cap, so a short page is the last one.
export const cirrusPageRows = 5000;

// Smart contract addresses
export const burnAddress = process.env.BURN_ADDRESS || "0000000000000000000000000000000000000000";
export const priceOracle = process.env.PRICE_ORACLE || "0000000000000000000000000000000000001002";
export const liquidityPool = process.env.LIQUIDITY_POOL || "0000000000000000000000000000000000001004";
export const lendingPool = process.env.LENDING_POOL || "0000000000000000000000000000000000001005";
export const poolConfigurator = process.env.POOL_CONFIGURATOR || "0000000000000000000000000000000000001006";
export const lendingRegistry = process.env.LENDING_REGISTRY || "0000000000000000000000000000000000001007";
export const mercataBridge = process.env.MERCATA_BRIDGE || "0000000000000000000000000000000000001008";
export const poolFactory = process.env.POOL_FACTORY || "000000000000000000000000000000000000100a";
export const tokenFactory = process.env.TOKEN_FACTORY || "000000000000000000000000000000000000100b";
export const adminRegistry = process.env.ADMIN_REGISTRY || "000000000000000000000000000000000000100c";
// Consensus governance (validator set + stake weights), a genesis proxy at 0x100.
export const mercataGovernance = process.env.MERCATA_GOVERNANCE || "0000000000000000000000000000000000000100";
export const voucher = process.env.VOUCHER_CONTRACT_ADDRESS || "000000000000000000000000000000000000100e";
export const cdpRegistry = process.env.CDP_REGISTRY || "0000000000000000000000000000000000001012";

export const safetyModule = process.env.SAFETY_MODULE || "0000000000000000000000000000000000001015";
export const sToken = process.env.SUSDST_ADDRESS || "0000000000000000000000000000000000001016";
export const featuredEarnOpportunity = process.env.FEATURED_EARN_OPPORTUNITY || "save-usdst";

// Hidden swap pools - these pools are filtered out from API responses
export const hiddenSwapPools: Set<string> = new Set([
  "9c75280f9e2368005d2b7342f19c59f9176b5962", // sUSDST-USDST swap pool - This is a hot fix to hide the pool from the user
  // STRATO-USDST V3 pools - hot fix to keep the pair off the Trade page until trading is opened
  "50317b2b6cc99bbbca91358df8340947ef811250", // Upquark mainnet (fee 500)
  "6df32c9b8012794dc7d02bca289d918bb4633165", // Helium testnet (fee 3000)
]);

// Yield-bearing tokens. APY computed from on-chain exchange rate history mapping.
export const yieldBenchmarks = [
  { tokenSymbol: "wstETH", baseSymbol: "ETH", tokenAddress: "f2aa370405030a434ae07e7826178325c675e925" },
  { tokenSymbol: "KHYPE", baseSymbol: "WHYPE", tokenAddress: "d885844fd502040326e59d3cd9273bfd3cb78748" },
  { tokenSymbol: "rETH", baseSymbol: "ETH", tokenAddress: "2e4789eb7db143576da25990a3c0298917a8a87d" },
  { tokenSymbol: "sUSDS", baseSymbol: "USDST", tokenAddress: "6e2d93d323edf1b3cc4672a909681b6a430cae64" },
  { tokenSymbol: "syrupUSDC", baseSymbol: "USDC", tokenAddress: "c6c3e9881665d53ae8c222e24ca7a8d069aa56ca" },
  // AAVE aTokens — yield from AAVE V3 liquidity index (getReserveNormalizedIncome)
  { tokenSymbol: "aWETH", baseSymbol: "ETH", tokenAddress: "6d40952f0895d21d2bf20cd088f0eb9a1574583f" },
  { tokenSymbol: "aWBTC", baseSymbol: "BTC", tokenAddress: "5f46258f73c405a58331c1a19e54add394637b06" },
  { tokenSymbol: "aweETH", baseSymbol: "weETH", tokenAddress: "6f247ad55cb444e3e8db0fe225aea2cf1ed62fe1" },
  { tokenSymbol: "awstETH", baseSymbol: "wstETH", tokenAddress: "2c33aa5f8bbfe3c15e356a5e87464310db1237be" },
  { tokenSymbol: "aUSDC", baseSymbol: "USDC", tokenAddress: "465c7e3061bc239df88c37d315be52f5487959ec" },
  { tokenSymbol: "aUSDT", baseSymbol: "USDT", tokenAddress: "7d2a2b963e1fa273b60f9b7891392903de5e66b8" },
];

// Carry-vault off-chain capital tracking (assets bridged out via MercataBridge):
//   - Display floor: hide the off-chain section (and exclude from APY equity adjustment) when the
//     pooled USD value falls below this number — suppresses oracle drift / dust noise.
//   - Event window: only count `WithdrawalRequested` and `DepositCompleted` events from the last
//     N days. Caps slippage residual accumulation and ages out stale (failed/forgotten) bridges.
export const OFF_CHAIN_DISPLAY_FLOOR_USD = 100;
export const OFF_CHAIN_EVENT_WINDOW_DAYS = 7;

// For AAVE aTokens wrapping yield-bearing LSTs, composite APY = AAVE lending yield + underlying staking yield.
// Maps aToken address → underlying token's exchange rate address (used to sum APYs).
export const compositeYieldMap: Record<string, string> = {
  "2c33aa5f8bbfe3c15e356a5e87464310db1237be": "f2aa370405030a434ae07e7826178325c675e925", // awstETH → wstETH
  "6f247ad55cb444e3e8db0fe225aea2cf1ed62fe1": "00000000000000000000000000000000deadbeef", // aweETH → weETH
};

/*
   Network-specific defaults;
   These are used to set bridge URL and rewards address based on network ID.
*/
export const defaultBridgeServiceFor: Record<string, string> = {
  "114784819836269":"https://bridge.testnet.strato.nexus", // Helium testnet
  "33056204878082667":"https://bridge.strato.nexus",       // Upquark mainnet
};
// Populate with verified proxy addresses after deployment, before releasing the backend.
export const defaultExternalAssetBridgeFor: Record<string, string> = {
  "114784819836269": "394d276e3b6109d6c58444653c26996bf3ae3eda", // Helium testnet
  "33056204878082667": "242a604448e8862cd4576cc522e64a2167d14e02", // Upquark mainnet
};
export const defaultTokenRouterFor: Record<string, string> = {
  "114784819836269": "ed37a83d3b1f7b49e44f0ca9ea342fe0e11cc1d6", // Helium testnet
  "33056204878082667": "cfd8b046064f5c20a26f14d2c8b3573b987fe952", // Upquark mainnet
};
export const defaultRewardsAddressFor: Record<string, string> = {
  "114784819836269": "170147f58738c9f46112a874030420b823901f3b", // Helium testnet
  "33056204878082667": "4a116cf8cb056036632aef08f7c0df27c720f1c0", // Upquark mainnet
};
export const defaultEscrowAddressFor: Record<string, string> = {
  "114784819836269": "7fa32d329b5f61a1808418304eea249b1b0b28fc", // Helium testnet
  "33056204878082667": "4b4a14095077946c20fb680980db511932b7cf4b", // Upquark mainnet
}
export const defaultReferralServiceFor: Record<string, string> = {
  "114784819836269": "http://ec2-54-89-36-118.compute-1.amazonaws.com", // Helium testnet
  "33056204878082667": "http://ec2-18-218-166-133.us-east-2.compute.amazonaws.com", // Upquark mainnet
};

export const defaultVaultFactoryFor: Record<string, string> = {
  "114784819836269": "37b446ec53607a0cdae38c820b838baf240a8b74", // Helium testnet
  "33056204878082667": "55c77951e9cadc73af24ec18881d01fedff1f1f1" // Upquark mainnet
};

export const defaultPoolV3FactoryFor: Record<string, string> = {
  "114784819836269": "e6b6f05a88e649e4102a801aade9a6bae02f352d", // Helium testnet
  "33056204878082667": "5d630126d908b46bcf8d00bc15e591a459375809", // Upquark mainnet
  "7381244120123405172": "ddf7c27f27ac43b25043e100c2076e515526b9ae" // Forktest rehearsal
};

// PositionManagerV3 (V3 position NFTs). Deployed once per network behind a Proxy; its
// address is the owner key of every managed pool position, so it must never change.
// Populate per network after deployment (or set POSITION_MANAGER_V3).
export const defaultPositionManagerV3For: Record<string, string> = {
  "114784819836269": "1bc216225dd4e164ded916cb88a7c09804a881d1", // Helium testnet
  "33056204878082667": "ce5d96341ba4fede57d7721c5b0e41d283aa7435", // Upquark mainnet
};

export const defaultNftFactoryFor: Record<string, string> = {
  "114784819836269": "af432c49803721b242f52ed5fd1b065c9a78e0bb", // Helium testnet
  "33056204878082667": "4898738a1213ffa0cbc8eb42f4efa5fc9d781ada", // Upquark mainnet
};

export const defaultStratoNativeBridgeFor: Record<string, string> = {
  "114784819836269": "49f69252b00235030a4dcd4c7ef17a64ef346258", // Helium testnet
  "33056204878082667": "4d9e9c39180a75091b9c35bbb9064d67c7fdde5a", // Upquark mainnet
};

export const defaultStratoNativeCustodyVaultFor: Record<string, string> = {
  "114784819836269": "8cfe7b576f69260673e9a1a9517137f12a49ed93", // Helium testnet
  "33056204878082667": "db967ac5c497e6a2bd6f89036d2b63851760318f", // Upquark mainnet
};

export const defaultStratoTokenFor: Record<string, string> = {
  "114784819836269": "8ee9a3391e38176feebf5d43cb2c1d6c4f728b04", // Helium testnet
  "33056204878082667": "2ca3e170e6714282da77815f7864b17f612f5f83", // Upquark mainnet
  "7381244120123405172": "ac621a150f49198036f84ffe90b4f2286b623583", // Forktest rehearsal
};

export const defaultStratoStakingFor: Record<string, string> = {
  "114784819836269": "d6726e06c3c71a3bad80b5eb6925707a31729b81", // Helium testnet
  "33056204878082667": "f30a022ce83bed7adeafc286c719388dcc3b3988", // Upquark mainnet
};

export const defaultValidatorRegistryFor: Record<string, string> = {
  "114784819836269": "bfbb75bb6bd0bafa2f5c5b735fe518ade76808dd", // Helium testnet
  "33056204878082667": "d190674c0923a4646746b298037507bb9fc1057f", // Upquark mainnet
};

export const defaultMetalForgeFor: Record<string, string> = {
  "114784819836269": "c5ed981b816a626981a5747d125e0e7296b2c7c6", // Helium testnet
  "33056204878082667": "1cc5bad32dc8667878fa7c53cc5cfd6e76fdb113", // Upquark mainnet
};

export const defaultVaultFor: Record<string, string> = {
  "114784819836269": "d556695364551c8c7eb336f0bed9aed9e1acd69d", // Helium testnet
  "33056204878082667": "34bc729f66106a146b0864e673a3571b28fa23e1", // Upquark mainnet
};

export const defaultDirectMintPsmFor: Record<string, string> = {
  "114784819836269": "0b30adc5f2d90bada37afa699b75f485f04e7287", // Helium testnet
  "33056204878082667": "b1efdc86eecfbedf83d0295671214fee451786f3"
};

export const defaultSaveUsdstVaultFor: Record<string, string> = {
  "114784819836269": "ceeb982f671b4ee2b4471e5b49f3126739537f15", // Helium testnet
  "33056204878082667": "22550671fcad04a213697ac7ae4f4366e96446ed", // Upquark mainnet
};

export const defaultEthCarryVaultFor: Record<string, string> = {
  "114784819836269": "ac8ce8b3d4aa4b9a359dad3bb792a563f7f2e2f5", // Helium testnet
  "33056204878082667": "a94905d8bd117e9bfbe57aadffd7abbea760e028", // Upquark mainnet
};

export const defaultHypeYieldVaultFor: Record<string, string> = {
  "114784819836269": "52042da4c65e8226472b4869019a0aee6d920e21", // Helium testnet
  "33056204878082667": "fc6b457bf1629c74acd4b33ba49ddc2365d9855b", // Upquark mainnet: populate after deployment
};

export const defaultWbtcCarryVaultFor: Record<string, string> = {
  "114784819836269": "97d3b5da244094dd940a173b42240b36eb79dceb", // Helium testnet
  "33056204878082667": "0b5831edcab6f06256a790340426236c31bb463f", // Upquark mainnet
};

export const defaultUsdcYieldVaultFor: Record<string, string> = {
  "114784819836269": "9c9bcc6e040910c6705d15864067720923bacc82", // Helium testnet
  "33056204878082667": "afcfc4d847d59fbc402856fd6934aff6796812b1",// Upquark mainnet
};

export const defaultGoldstYieldVaultFor: Record<string, string> = {
  "114784819836269": "65ab8049ff949e7ed04838723a07bc9b5a7849e2", // Helium testnet
  "33056204878082667": "ddf7c27f27ac43b25043e100c2076e515526b9ae", // Upquark mainnet
};

export const defaultSilvstYieldVaultFor: Record<string, string> = {
  "114784819836269": "7ecc1ab7e15384cf2392b7dad8878239fda78799", // Helium testnet
  "33056204878082667": "f8884c44d7cfbfb7c6326c515f375f8572f03e2b", // Upquark mainnet
};

export const defaultVestingPoolFor: Record<string, string> = {
  "114784819836269": "f412ebeba45bdd7426d2f417a9a97c3e92f4c444", // Helium testnet
};

export const defaultAirdropClaimFor: Record<string, string> = {};

/*
   How far back the admin "Executed Issues" list looks. IssueExecuted grows with every
   whitelisted call, not just governance votes, so an unbounded sort/count is proportional
   to all platform activity ever. Test networks churn far faster than mainnet, so they use
   a shorter window; unknown networks (dev workspaces) behave like test networks.
*/
export const UNKNOWN_NETWORK_EXECUTED_ISSUES_LOOKBACK_DAYS = 3;
export const defaultExecutedIssuesLookbackDaysFor: Record<string, number> = {
  "114784819836269": 3,  // Helium testnet
  "33056204878082667": 30, // Upquark mainnet
};

export const defaultMultisigFactoryFor: Record<string, string> = {
  "114784819836269": "fbdabeb2595749164521478d3466960cf37c37e9", // Helium testnet
  "33056204878082667": "cdbfa9d96267af33ad006b6e7cca19ece044ce3f", // Upquark mainnet
};

export let bridgeUrl: string | undefined;
export let rewards: string | undefined;
export let networkId: string | undefined;
export let networkName: string | undefined;
export let referralUrl: string | undefined;
export let escrow: string = '';
export let vaultFactory: string = '';
export let poolV3Factory: string = '';
export let positionManagerV3: string = '';
export let nftFactory: string = '';
export let metalForge: string = '';
export let vault: string = '';
export let saveUsdstVault: string = '';
export let ethCarryVault: string = '';
export let hypeYieldVault: string = '';
export let wbtcCarryVault: string = '';
export let directMintPsm: string = '';
export let tokenRouter: string = '';
export let externalAssetBridge: string = '';
export let stratoNativeBridge: string = '';
export let stratoNativeCustodyVault: string = '';
export let stratoToken: string = '';
export let stratoStaking: string = '';
export let validatorRegistry: string = '';
export let usdcYieldVault: string = '';
export let goldstYieldVault: string = '';
export let silvstYieldVault: string = '';
export let vestingPoolAddress: string = '';
export let airdropClaimAddress: string = '';
export let executedIssuesLookbackDays: number = UNKNOWN_NETWORK_EXECUTED_ISSUES_LOOKBACK_DAYS;
export let multisigFactory: string = '';

function setBridgeConfig(networkId: string) {
  if (process.env.BRIDGE_SERVICE_URL) {
    bridgeUrl = process.env.BRIDGE_SERVICE_URL;
  } else {
    bridgeUrl = defaultBridgeServiceFor[networkId];
  }
}

function setRewardsConfig(networkId: string) {
  if (process.env.REWARDS) {
    rewards = process.env.REWARDS;
  } else {
    rewards = defaultRewardsAddressFor[networkId];
  }
}

function setReferralConfig(networkId: string) {
  if (process.env.ESCROW_ADDRESS) {
    escrow = process.env.ESCROW_ADDRESS;
  } else {
    escrow = defaultEscrowAddressFor[networkId];
  }
  if (process.env.REDEMPTION_SERVER_URL) {
    referralUrl = process.env.REDEMPTION_SERVER_URL;
  } else {
    referralUrl = defaultReferralServiceFor[networkId];
  }
}

function setVaultFactoryConfig(networkId: string) {
  if (process.env.VAULT_FACTORY) {
    vaultFactory = process.env.VAULT_FACTORY;
  } else {
    vaultFactory = defaultVaultFactoryFor[networkId];
  }
}

function setPoolV3FactoryConfig(networkId: string) {
  if (process.env.POOL_V3_FACTORY) {
    poolV3Factory = process.env.POOL_V3_FACTORY;
  } else {
    poolV3Factory = defaultPoolV3FactoryFor[networkId] || "";
  }
}

function setPositionManagerV3Config(networkId: string) {
  if (process.env.POSITION_MANAGER_V3) {
    positionManagerV3 = process.env.POSITION_MANAGER_V3;
  } else {
    positionManagerV3 = defaultPositionManagerV3For[networkId] || "";
  }
  if (!positionManagerV3) {
    // Positions can no longer be minted directly on pools, so an unconfigured manager
    // means V3 liquidity-position creation 503s for every user — make the deployment
    // dependency impossible to miss at startup instead of discovering it in production.
    console.warn(
      `PositionManagerV3 is not configured for network ${networkId} — V3 position mint/increase ` +
        `and position-NFT reads are disabled until POSITION_MANAGER_V3 is set (or ` +
        `defaultPositionManagerV3For is populated after deployment)`
    );
  }
}

function setNftFactoryConfig(networkId: string) {
  if (process.env.NFT_FACTORY) {
    nftFactory = process.env.NFT_FACTORY;
  } else {
    nftFactory = defaultNftFactoryFor[networkId] || "";
  }
}

function setStratoNativeBridgeConfig(networkId: string) {
  stratoNativeBridge =
    process.env.STRATO_NATIVE_BRIDGE ||
    defaultStratoNativeBridgeFor[networkId] ||
    "";
  stratoNativeCustodyVault =
    process.env.STRATO_NATIVE_CUSTODY_VAULT ||
    defaultStratoNativeCustodyVaultFor[networkId] ||
    "";
}

function setStratoTokenConfig(networkId: string) {
  stratoToken =
    process.env.STRATO_TOKEN ||
    process.env.STRATO_TOKEN_ADDRESS ||
    defaultStratoTokenFor[networkId] ||
    "";
}

function setStratoStakingConfig(networkId: string) {
  stratoStaking = process.env.STRATO_STAKING || defaultStratoStakingFor[networkId] || "";
  validatorRegistry = process.env.VALIDATOR_REGISTRY || defaultValidatorRegistryFor[networkId] || "";
}

function setMetalForgeConfig(networkId: string) {
  if (process.env.METAL_FORGE) {
    metalForge = process.env.METAL_FORGE;
  } else {
    metalForge = defaultMetalForgeFor[networkId];
  }
}

export function setSaveUsdstVaultConfig(networkId: string) {
  if (process.env.SAVE_USDST_VAULT) {
    saveUsdstVault = process.env.SAVE_USDST_VAULT;
  } else {
    saveUsdstVault = defaultSaveUsdstVaultFor[networkId];
  }
}

export function setDirectMintPsmConfig(networkId: string) {
  if (process.env.DIRECT_MINT_PSM) {
    directMintPsm = process.env.DIRECT_MINT_PSM;
  } else {
    directMintPsm = defaultDirectMintPsmFor[networkId] || "";
  }
}

export function setTokenRouterConfig(networkId: string) {
  tokenRouter = process.env.TOKEN_ROUTER || defaultTokenRouterFor[networkId] || "";
}

export function setExternalAssetBridgeConfig(networkId: string) {
  externalAssetBridge = process.env.EXTERNAL_ASSET_BRIDGE_ADDRESS || defaultExternalAssetBridgeFor[networkId] || "";
}

export function setVaultConfig(networkId: string) {
  if (process.env.VAULT) {
    vault = process.env.VAULT;
  } else {
    vault = defaultVaultFor[networkId];
  }
}

export function setCarryVaultConfig(networkId: string) {
  ethCarryVault = process.env.ETH_CARRY_VAULT || defaultEthCarryVaultFor[networkId] || "";
  hypeYieldVault = process.env.HYPE_YIELD_VAULT || defaultHypeYieldVaultFor[networkId] || "";
  wbtcCarryVault = process.env.WBTC_CARRY_VAULT || defaultWbtcCarryVaultFor[networkId] || "";
}

export function setUsdcYieldVaultConfig(networkId: string) {
  usdcYieldVault = process.env.USDC_YIELD_VAULT || defaultUsdcYieldVaultFor[networkId] || "";
}

export function setMetalYieldVaultConfig(networkId: string) {
  goldstYieldVault = process.env.GOLDST_YIELD_VAULT || defaultGoldstYieldVaultFor[networkId] || "";
  silvstYieldVault = process.env.SILVST_YIELD_VAULT || defaultSilvstYieldVaultFor[networkId] || "";
}

// Stored as 40-hex without 0x, like req.address and Cirrus rows.
export function setVestingPoolConfig(networkId: string) {
  vestingPoolAddress = (process.env.VESTING_POOL_ADDRESS || defaultVestingPoolFor[networkId] || "").replace(/^0x/i, "").toLowerCase();
}

export function setAirdropClaimConfig(networkId: string) {
  airdropClaimAddress = (process.env.AIRDROP_CLAIM_ADDRESS || defaultAirdropClaimFor[networkId] || "").replace(/^0x/i, "").toLowerCase();
}

export function setExecutedIssuesLookbackConfig(networkId: string) {
  executedIssuesLookbackDays =
    defaultExecutedIssuesLookbackDaysFor[networkId] || UNKNOWN_NETWORK_EXECUTED_ISSUES_LOOKBACK_DAYS;
}

export function setMultisigConfig(networkId: string) {
  const address = defaultMultisigFactoryFor[networkId] || process.env.MULTISIG_FACTORY_ADDRESS || "";
  multisigFactory = /^(0x)?[0-9a-f]{40}$/i.test(address) ? address.replace(/^0x/i, "").toLowerCase() : "";
}

export async function initNetworkConfig() {
  // Import eth here to avoid circular dependency (eth depends on nodeUrl)
  const { eth, cirrus } = await import("../utils/appApiHelper");
  const accessToken = await getServiceToken();
  const { data } = await eth.get(accessToken, `/metadata`);
  networkId = data.networkID;
  networkName = data.networkName;
  if (!networkId) {
    throw new Error("Network ID not found in metadata");
  }
  setBridgeConfig(networkId);
  setRewardsConfig(networkId);
  setReferralConfig(networkId);
  setVaultFactoryConfig(networkId);
  setPoolV3FactoryConfig(networkId);
  setPositionManagerV3Config(networkId);
  setNftFactoryConfig(networkId);
  setStratoNativeBridgeConfig(networkId);
  setStratoTokenConfig(networkId);
  setStratoStakingConfig(networkId);
  setMetalForgeConfig(networkId);
  setSaveUsdstVaultConfig(networkId);
  setVaultConfig(networkId);
  setCarryVaultConfig(networkId);
  setDirectMintPsmConfig(networkId);
  setTokenRouterConfig(networkId);
  setExternalAssetBridgeConfig(networkId);
  if (!externalAssetBridge) {
    throw new Error("ExternalAssetBridge is not configured for this network; populate defaultExternalAssetBridgeFor or set EXTERNAL_ASSET_BRIDGE_ADDRESS");
  }
  if (!tokenRouter) {
    throw new Error("TokenRouter is not configured for this network; populate defaultTokenRouterFor or set TOKEN_ROUTER");
  }
  const normalizedTokenRouter = tokenRouter.toLowerCase().replace(/^0x/, "");
  const [{ data: bridgeRows }, { data: routerRows }] = await Promise.all([
    cirrus.get(accessToken, "/BlockApps-ExternalAssetBridge", {
      params: {
        address: `eq.${externalAssetBridge}`,
        select: "tokenRouter",
        limit: 1,
      },
    }),
    cirrus.get(accessToken, "/BlockApps-TokenRouter", {
      params: {
        address: `eq.${normalizedTokenRouter}`,
        select: "initialized,poolFactory,poolV3Factory,directMintPsm,metalForge,saveUsdstVault",
        limit: 1,
      },
    }),
  ]);
  if (
    bridgeRows?.[0]?.tokenRouter?.toLowerCase().replace(/^0x/, "") !==
    normalizedTokenRouter
  ) {
    throw new Error("ExternalAssetBridge.tokenRouter does not match TOKEN_ROUTER");
  }
  if (
    routerRows?.[0]?.initialized !== true &&
    String(routerRows?.[0]?.initialized) !== "true"
  ) {
    throw new Error("Configured TokenRouter is not initialized");
  }
  for (const [field, expected] of Object.entries({ poolFactory, poolV3Factory, directMintPsm, metalForge, saveUsdstVault })) {
    if (!expected || routerRows[0][field]?.toLowerCase().replace(/^0x/, "") !== expected.toLowerCase().replace(/^0x/, "")) {
      throw new Error(`TokenRouter.${field} does not match backend configuration`);
    }
  }
  setUsdcYieldVaultConfig(networkId);
  setMetalYieldVaultConfig(networkId);
  setVestingPoolConfig(networkId);
  setAirdropClaimConfig(networkId);
  setExecutedIssuesLookbackConfig(networkId);
  setMultisigConfig(networkId);
}

/**
 * Fetch and cache internal protocol contract addresses by querying the on-chain registries and factories.
 * Must be called after initNetworkConfig() so network-specific addresses are available.
 * Used to exclude internal transfers from the My Activity / All Activity feed.
 */
export async function getInternalAddresses() {
  const { cirrus } = await import("../utils/appApiHelper");
  const accessToken = await getServiceToken();

  // Static: well-known system contract addresses from config
  const addresses: string[] = [
    mercataBridge,
    externalAssetBridge,
    stratoNativeBridge,
    stratoNativeCustodyVault,
    burnAddress,
  ];

  // Network-specific addresses (set by initNetworkConfig)
  addresses.push(rewards || '', escrow, vaultFactory, positionManagerV3);
  addresses.push(stratoStaking, validatorRegistry);
  addresses.push(
    saveUsdstVault,
    usdcYieldVault,
    ethCarryVault,
    hypeYieldVault,
    wbtcCarryVault,
    goldstYieldVault,
    silvstYieldVault
  );
  addresses.push(directMintPsm, tokenRouter);

  // Lending Registry --> lendingPool, collateralVault, liquidityPool
  const { data: [lending] } = await cirrus.get(accessToken, "/BlockApps-LendingRegistry", {
    params: {
      address: `eq.${lendingRegistry}`,
      select: "lendingPool:lendingPool_fkey(address),collateralVault:collateralVault_fkey(address),liquidityPool:liquidityPool_fkey(address)",
    },
  });
  addresses.push(lending.lendingPool.address, lending.collateralVault.address, lending.liquidityPool.address);

  // CDP Registry --> cdpEngine, cdpVault, feeCollector
  const { data: [cdp] } = await cirrus.get(accessToken, "/BlockApps-CDPRegistry", {
    params: {
      address: `eq.${cdpRegistry}`,
      select: "feeCollector,cdpEngine:cdpEngine_fkey(address),cdpVault:cdpVault_fkey(address),cdpReserve:cdpReserve_fkey(address)",
    },
  });
  addresses.push(cdp.feeCollector, cdp.cdpEngine.address, cdp.cdpVault.address, cdp.cdpReserve.address);

  // Pool Factory --> all swap pool addresses
  const { data: pools } = await cirrus.get(accessToken, "/BlockApps-PoolFactory-allPools", {
    params: { address: `eq.${poolFactory}`, select: "value" },
  });
  addresses.push(...pools.map((pool: any) => pool.value));

  // PoolV3 Factory --> all concentrated-liquidity pool addresses
  if (poolV3Factory) {
    const { data: v3Pools } = await cirrus.get(accessToken, "/BlockApps-PoolV3", {
      params: { poolV3Factory: `eq.${poolV3Factory}`, select: "address" },
    });
    addresses.push(...v3Pools.map((pool: any) => pool.address));
  }

  // Vault Factory --> all vault addresses + their botExecutor addresses
  if (vaultFactory) {
    const { data: vaults } = await cirrus.get(accessToken, "/BlockApps-VaultFactory-allVaults", {
      params: { address: `eq.${vaultFactory}`, select: "value" },
    });
    const vaultAddresses = vaults.map((v: any) => v.value);
    addresses.push(...vaultAddresses);

    if (vaultAddresses.length > 0) {
      const { data: vaultRecords } = await cirrus.get(accessToken, "/BlockApps-Vault", {
        params: { address: `in.(${vaultAddresses.join(",")})`, select: "botExecutor" },
      });
      addresses.push(...vaultRecords.map((v: any) => v.botExecutor));
    }
  }

  return Array.from(new Set(addresses.filter(Boolean)));
}
