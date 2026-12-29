import { bloc, cirrus, cirrusGetAll, strato } from "../../utils/appApiHelper";
import { markFailedNodeCall, nodeCallWatch } from "../../utils/sharedPromise";
import { buildFunctionTx } from "../../utils/txBuilder";
import { postAndWaitForTx } from "../../utils/txHelper";
import { authorizationDigest, findOperatedValidator, mapRegistryRevert, profileText, splitSignature } from "./stakingAuthorization";
import { StratoError } from "../../errors/StratoError";
import { StratoPaths, constants } from "../../config/constants";
import { networkId } from "../../config/config";
import { extractContractName } from "../../utils/utils";
import { FunctionInput } from "../../types/types";
import { castVoteOnIssue } from "./user.service";
import { getOraclePrices } from "./oracle.service";

const { Token, StratoStaking, ValidatorRegistry, MercataGovernance } = constants;
const WAD = 10n ** 18n;
const BPS_DIVISOR = 10000n;
// StratoStaking.DEFAULT_SELF_BOND_MINIMUM: the operator's own bond a new seat needs until
// the admins set selfBondMinimum.
const DEFAULT_SELF_BOND_MINIMUM = 10000n * WAD;
const YEAR_SECONDS = 365n * 24n * 60n * 60n;
const MAX_UINT256 = (1n << 256n) - 1n;

// Two staking layouts are live at once:
//   v1 - operator-keyed StratoStaking/ValidatorRegistry paying a funded reward schedule
//        (mainnet). Scalars from bloc state, per-user and per-operator mappings from Cirrus.
//   v2 - validator-keyed contracts paid only by block rewards and proposer fees (helium,
//        upgraded in place). Read from bloc state; see getStakingBlocState.
export type StakingContractVersion = "v1" | "v2";

// 0 = Missing, 1 = Registered (listed, not in the consensus set), 2 = Active (in the set), 3 = Kicked
export type StratoOperatorStatus = 0 | 1 | 2 | 3;

export interface StratoOperatorInfo {
  // v2: the validator (consensus node) address, which keys every staking record.
  // v1: the operator address.
  address: string;
  active: boolean;
  registryActive: boolean;
  // The account that manages the record: self-bonds, sets commission, collects the
  // operator's share. v1: same as address.
  operator: string;
  name: string;
  description: string;
  metadataURI: string;
  protocolValidatorId: string;
  validatorAddress: string;
  status: StratoOperatorStatus;
  isValidator: boolean;
  eligible: boolean;
  isWaiter: boolean;
  // The stake eligibility holds this record to, and whether delegated stake counts toward
  // it (v2: only for a seat from before the self-bond rule, until its grace ends). "0" on v1.
  requiredStake: string;
  requiredStakeCountsDelegations: boolean;
  jailedUntil: string;
  exitReadyTime: string;
  blocksProposed: string;
  missedProposals: string;
  consecutiveMisses: string;
  commissionBps: string;
  selfBond: string;
  delegatedStake: string;
  totalStake: string;
  // v2: realized APY over the trailing 7 days, on the stake the validator had when each
  // reward was earned, net of commission; "-" while Cirrus cannot answer. v1: the funded
  // schedule's rate.
  estimatedApy: string;
  // v2: what the validator would pay a year at today's stake, proposer weight (governance's
  // published validatorStake), emission reserve and commission (a projection: missed proposals, jailing and stake moves are not
  // modelled); "0.00" outside the consensus set or before an emission schedule is committed.
  // v1: the same as estimatedApy, which is already the schedule's forward rate.
  expectedApy: string;
  userStake: string;
  pendingRewards: string;
  pendingFees: string;
  // What the operator can claim from this record: STRATO and USDST.
  operatorPendingRewards: string;
  operatorPendingFees: string;
}

export interface StratoUnbondingRequestInfo {
  id: string;
  amount: string;
  releaseTime: string;
  claimed: boolean;
  ready: boolean;
}

export interface StratoStakingInfo {
  configured: boolean;
  deployed: boolean;
  contractVersion: StakingContractVersion;
  // Kept for clients that predate contractVersion: true exactly when contractVersion is
  // "v2", i.e. the validator-set / proposer-fee calls exist on chain.
  validatorSetDeployed: boolean;
  stakingAddress: string;
  validatorRegistryAddress: string;
  stratoTokenAddress: string;
  usdstTokenAddress: string;
  tokenName: string;
  tokenSymbol: string;
  tokenDecimals: string;
  walletBalance: string;
  totalUserStake: string;
  totalSelfBond: string;
  totalUnbonding: string;
  totalRewardableStake: string;
  totalRewardableStakeUsd: string;
  activeValidatorCount: string;
  // v1 reward schedule; "0"/"" on v2, which has none.
  rewardReserve: string;
  rewardPeriodAmount: string;
  scheduledRewardRemaining: string;
  baseRewardBps: string;
  maxCommissionBps: string;
  maxBatchSize: string;
  unbondingSeconds: string;
  periodStart: string;
  periodFinish: string;
  rewardPeriodName: string;
  rewardPeriodDescription: string;
  baseRewardRate: string;
  stakeRewardRate: string;
  // The user's stake-weighted APY (self-bond at no commission) once they hold stake, the
  // network's until then (v2: gross of commission; v1: the best active validator's); "-" when
  // unknown. estimatedApy is realized, expectedApy projected, as on StratoOperatorInfo.
  estimatedApy: string;
  expectedApy: string;
  // validator set / consensus parameters
  minStake: string;
  minSelfBond: string;
  // v2: until this time minStake is met by self-bond + delegated stake, afterwards by
  // self-bond alone. "0" = never set (the combined rule applies).
  selfBondGraceUntil: string;
  selfBondRuleActive: boolean;
  proposerFeeBps: string;
  maxConsecutiveMisses: string;
  jailCooldown: string;
  maxActiveValidators: string;
  hardCapActiveValidators: string;
  evictionMarginBps: string;
  maxSetMutationsPerBlock: string;
  exitNoticeSeconds: string;
  unkickCooldown: string;
  maxOperatorStakeBps: string;
  // v2: true until a processed block reaches joinsOpenFromBlock ("0" = not agreed); there is
  // no admin pause, admission opens for everyone at that block.
  joinsPaused: boolean;
  joinsOpenFromBlock: string;
  governanceSyncEnabled: boolean;
  validatorCount: string;
  trackedUsdst: string;
  unattributedFees: string;
  totalFeesCredited: string;
  totalRewardsCredited: string;
  totalEmitted?: string;
  // The user's delegations plus the self-bond of every record they operate.
  userTotalStake: string;
  userTotalStakeUsd: string;
  claimableRewards: string;
  claimableFees: string;
  totalEarned: string;
  isOperator: boolean;
  // Records the requesting user operates (v1: [user] when the user is an operator).
  operatedValidators: string[];
  // Single-operator fields describe the first entry of operatedValidators; on v2
  // operatorAddress is that record's key (the validator address).
  operatorAddress: string;
  operatorStatus: StratoOperatorStatus;
  operatorClaimableRewards: string;
  operatorClaimableFees: string;
  operatorPendingBaseRewards: string;
  operatorPendingCommission: string;
  operatorPendingSelfBondRewards: string;
  currentOperatorCommissionBps: string;
  validators: StratoOperatorInfo[];
  unbondingRequests: StratoUnbondingRequestInfo[];
}

export type StakeDelegationInput = {
  validator: string;
  amount: string;
};

export type AddStratoOperatorInput = {
  // v2 only, where it is required; v1 lists operators alone.
  validator?: string;
  operator: string;
  commissionBps: string;
  name?: string;
  description?: string;
  metadataURI?: string;
  protocolValidatorId?: string;
};

export type RegisterValidatorInput = {
  validator: string;
  commissionBps: string;
  name?: string;
  description?: string;
  metadataURI?: string;
  // r || s || v from the validator key over the authorization digest.
  signature?: string;
};

export type ValidatorProfileInput = {
  // v2 only, where it is required; v1 profiles are keyed by the caller.
  validator?: string;
  name?: string;
  description?: string;
  metadataURI?: string;
  protocolValidatorId?: string;
};

export type StratoAuthorizationDigest = {
  chainId: string;
  registry: string;
  validator: string;
  operator: string;
  nonce: string;
  digest: string;
};

const normalizeAddress = (value: unknown): string =>
  String(value || "").toLowerCase().replace(/^0x/, "");

const isNormalizedAddress = (value: string): boolean => /^[0-9a-f]{40}$/.test(value);

const parseBigIntLike = (value: unknown): bigint => {
  if (value === null || value === undefined) return 0n;
  if (typeof value === "bigint") return value;
  if (typeof value === "number") return Number.isFinite(value) ? BigInt(Math.trunc(value)) : 0n;

  const raw = String(value).trim();
  if (!raw) return 0n;

  try {
    return BigInt(raw);
  } catch {
    return 0n;
  }
};

const parseBoolLike = (value: unknown): boolean => {
  if (typeof value === "boolean") return value;
  if (typeof value === "number") return value !== 0;
  if (typeof value === "string") {
    const raw = value.trim().toLowerCase();
    return raw === "true" || raw === "1";
  }
  return false;
};

const uintString = (value: unknown): string => parseBigIntLike(value).toString();

const badRequest = (message: string): Error => {
  const error = new Error(message);
  (error as any).statusCode = 400;
  return error;
};

const formatBpsAsPercent = (bps: bigint): string => {
  if (bps <= 0n) return "0.00";
  return (Number(bps) / 100).toFixed(2);
};

const stakingAddress = (): string => normalizeAddress(constants.stratoStaking);
const validatorRegistryAddress = (): string => normalizeAddress(constants.validatorRegistry);
const stratoTokenAddress = (): string => normalizeAddress(constants.stratoToken);

const emptyInfo = (): StratoStakingInfo => ({
  configured: Boolean(stakingAddress()),
  deployed: false,
  contractVersion: "v1",
  validatorSetDeployed: false,
  stakingAddress: stakingAddress(),
  validatorRegistryAddress: validatorRegistryAddress(),
  stratoTokenAddress: stratoTokenAddress(),
  usdstTokenAddress: "",
  tokenName: "STRATO",
  tokenSymbol: "STRATO",
  tokenDecimals: "18",
  walletBalance: "0",
  totalUserStake: "0",
  totalSelfBond: "0",
  totalUnbonding: "0",
  totalRewardableStake: "0",
  totalRewardableStakeUsd: "0",
  activeValidatorCount: "0",
  rewardReserve: "0",
  rewardPeriodAmount: "0",
  scheduledRewardRemaining: "0",
  baseRewardBps: "0",
  maxCommissionBps: "0",
  maxBatchSize: "0",
  unbondingSeconds: "0",
  periodStart: "0",
  periodFinish: "0",
  rewardPeriodName: "",
  rewardPeriodDescription: "",
  baseRewardRate: "0",
  stakeRewardRate: "0",
  estimatedApy: "-",
  expectedApy: "-",
  minStake: "0",
  minSelfBond: "0",
  selfBondGraceUntil: "0",
  selfBondRuleActive: false,
  proposerFeeBps: "0",
  maxConsecutiveMisses: "0",
  jailCooldown: "0",
  maxActiveValidators: "0",
  hardCapActiveValidators: "0",
  evictionMarginBps: "0",
  maxSetMutationsPerBlock: "0",
  exitNoticeSeconds: "0",
  unkickCooldown: "0",
  maxOperatorStakeBps: "0",
  joinsPaused: true,
  joinsOpenFromBlock: "0",
  governanceSyncEnabled: false,
  validatorCount: "0",
  trackedUsdst: "0",
  unattributedFees: "0",
  totalFeesCredited: "0",
  totalRewardsCredited: "0",
  userTotalStake: "0",
  userTotalStakeUsd: "0",
  claimableRewards: "0",
  claimableFees: "0",
  totalEarned: "0",
  isOperator: false,
  operatedValidators: [],
  operatorAddress: "",
  operatorStatus: 0,
  operatorClaimableRewards: "0",
  operatorClaimableFees: "0",
  operatorPendingBaseRewards: "0",
  operatorPendingCommission: "0",
  operatorPendingSelfBondRewards: "0",
  currentOperatorCommissionBps: "0",
  validators: [],
  unbondingRequests: [],
});

const requireStakingAddress = (): string => {
  const address = stakingAddress();
  if (!address) {
    throw new Error("STRATO_STAKING is not configured");
  }
  return address;
};

const requireValidatorRegistryAddress = (): string => {
  const address = validatorRegistryAddress();
  if (!address) {
    throw new Error("VALIDATOR_REGISTRY is not configured");
  }
  return address;
};

const requireStratoTokenAddress = (): string => {
  const address = stratoTokenAddress();
  if (!address) {
    throw new Error("STRATO token is not configured");
  }
  return address;
};

// ---- bloc state and version detection ----

// Bloc returns a contract's whole state: every scalar and mapping (nested objects keyed by
// lowercase hex address), plus each function's signature under its name. `?name=`
// narrowing fails on this API, so the full snapshot is fetched and shared briefly; /info
// is hot and the snapshot is one round trip however many users ask. Fields never written
// (and zero struct members) are omitted, which parseBigIntLike/parseBoolLike read as
// 0/false. Failures are never cached.
const BLOC_STATE_TTL_MS = 10 * 1000;
const blocStateCache = new Map<string, { expiresAt: number; state: Promise<Record<string, any>> }>();

const getBlocState = (
  accessToken: string,
  contractName: string,
  address: string,
  fresh = false
): Promise<Record<string, any>> => {
  const cacheKey = `${contractName}:${address}`;
  const cached = blocStateCache.get(cacheKey);
  if (!fresh && cached && Date.now() < cached.expiresAt) {
    // A watched caller (see nodeCallWatch) that joins a read another request made is marked
    // when that read fails: the failed call itself marked only the request that made it.
    const watcher = nodeCallWatch.getStore();
    if (watcher) cached.state.catch((error) => markFailedNodeCall(watcher, error));
    return cached.state;
  }

  const state = bloc.get(accessToken, `/contracts/${contractName}/${address}/state`)
    .then(({ data }: { data: unknown }) => {
      if (!data || typeof data !== "object" || Array.isArray(data)) {
        throw new Error(`Unexpected ${contractName} state response`);
      }
      return data as Record<string, any>;
    });

  const entry = { expiresAt: Date.now() + BLOC_STATE_TTL_MS, state };
  blocStateCache.set(cacheKey, entry);
  state.catch(() => {
    if (blocStateCache.get(cacheKey) === entry) blocStateCache.delete(cacheKey);
  });
  return state;
};

const getStakingBlocState = (accessToken: string, fresh = false): Promise<Record<string, any>> =>
  getBlocState(accessToken, extractContractName(StratoStaking), requireStakingAddress(), fresh);

// Governance's part of the waiter test, from its state: _pinnedOut, the validators the
// admins voted out of the set, and _heldByGovernance, seats it lists that were never handed
// to staking (neither pinned in nor staking-managed). Staking reads the pin only while its
// governance link is on. A read that fails leaves them unknown; the contract still applies them.
// Governance's state while staking's link to it is on; null while it is off or unset, or
// when the read fails.
const getLinkedGovernanceState = async (
  accessToken: string,
  state: Record<string, any>,
  fresh = false
): Promise<Record<string, any> | null> => {
  const governance = normalizeAddress(state.governance);
  if (!parseBoolLike(state.governanceSyncEnabled) || !governance || /^0+$/.test(governance)) return null;
  try {
    return await getBlocState(accessToken, extractContractName(MercataGovernance), governance, fresh);
  } catch {
    return null;
  }
};

const pinnedOutOf = (governanceState: Record<string, any> | null): Set<string> => {
  if (!governanceState) return new Set();
  const flagged = (map: unknown) => new Set([...addressKeyed(map)].filter(([, on]) => parseBoolLike(on)).map(([validator]) => validator));
  const pinnedIn = flagged(governanceState.pinnedIn);
  const stakingManaged = flagged(governanceState.stakingManaged);
  const held = [...addressKeyed(governanceState.validatorMap)]
    .filter(([validator, index]) => parseBigIntLike(index) > 0n && !pinnedIn.has(validator) && !stakingManaged.has(validator))
    .map(([validator]) => validator);
  return new Set([...flagged(governanceState.pinnedOut), ...held]);
};

const getPinnedOut = async (accessToken: string, state: Record<string, any>, fresh = false): Promise<Set<string>> =>
  pinnedOutOf(await getLinkedGovernanceState(accessToken, state, fresh));

// The weights consensus draws proposers by: governance's validatorStake for every validator
// it lists. Staking publishes them only when it syncs a validator (not when stake matures)
// and governance skips moves under stakeQuantum and rounds down to it, so they can trail the
// staking contract's own voting weights. null without governance state or with no weight
// published.
const publishedProposerWeights = (governanceState: Record<string, any> | null): Map<string, bigint> | null => {
  if (!governanceState) return null;
  const stakes = addressKeyed(governanceState.validatorStake);
  const weights = new Map<string, bigint>();
  let total = 0n;
  for (const [validator, index] of addressKeyed(governanceState.validatorMap)) {
    if (parseBigIntLike(index) <= 0n) continue;
    const weight = parseBigIntLike(stakes.get(validator));
    weights.set(validator, weight);
    total += weight;
  }
  return total > 0n ? weights : null;
};

// A committed write makes every cached snapshot stale; drop them so the next /info read
// (from this user or anyone else) sees the new state instead of waiting out the TTL.
const invalidateBlocStateCache = (): void => {
  blocStateCache.clear();
};

const isFunctionEntry = (value: unknown): boolean =>
  typeof value === "string" && value.startsWith("function");

// v2 is recognised by the creditBlockReward function in bloc state; v1 has no such call.
// Cirrus cannot answer this: the BlockApps-StratoStaking view describes whichever code
// collection named StratoStaking was uploaded last, not the logic the proxy runs (see
// getContractState). The verdict is cached briefly so an upgrade is picked up without a
// restart; while bloc is unreachable the last verdict stands, and null means none was
// ever reached.
const VERSION_TTL_MS = 60 * 1000;
let versionVerdict: { address: string; version: StakingContractVersion; expiresAt: number } | null = null;

const detectContractVersion = async (accessToken: string): Promise<StakingContractVersion | null> => {
  const address = stakingAddress();
  if (!address) return null;
  if (versionVerdict?.address === address && Date.now() < versionVerdict.expiresAt) {
    return versionVerdict.version;
  }

  try {
    const state = await getStakingBlocState(accessToken);
    const version: StakingContractVersion = isFunctionEntry(state.creditBlockReward) ? "v2" : "v1";
    versionVerdict = { address, version, expiresAt: Date.now() + VERSION_TTL_MS };
    return version;
  } catch {
    return versionVerdict?.address === address ? versionVerdict.version : null;
  }
};

// Transactions are built against a specific ABI, so unlike reads they never guess.
const requireContractVersion = async (accessToken: string): Promise<StakingContractVersion> => {
  requireStakingAddress();
  const version = await detectContractVersion(accessToken);
  if (!version) {
    const error = new Error("Unable to read the staking contract right now; please try again shortly.");
    (error as any).statusCode = 503;
    throw error;
  }
  return version;
};

const requireV2 = async (accessToken: string): Promise<void> => {
  if ((await requireContractVersion(accessToken)) !== "v2") {
    throw badRequest(
      "Validator set management is unavailable: the validator-keyed staking contracts have not been deployed on this network yet."
    );
  }
};

const requireV1 = async (accessToken: string, feature: string): Promise<void> => {
  if ((await requireContractVersion(accessToken)) === "v2") {
    throw badRequest(`${feature} is not supported by this network's staking contract: validators are paid by block rewards, not a funded schedule.`);
  }
};

// ---- contract state ----

type StakingContractState = {
  version: StakingContractVersion;
  state: Record<string, any>;
};

// Scalars for both layouts come from the bloc snapshot version detection has just
// fetched (shared for BLOC_STATE_TTL_MS), so this costs no extra round trip. The
// Cirrus base view is not a safe source for them: slipstream rebuilds
// BlockApps-StratoStaking from whichever code collection was uploaded last, and any
// deploy of BaseCodeCollection.sol redeclares it with the v2 layout while a v1 proxy
// still holds v1 state, dropping every v1-only column (upquark, 2026-09-25). Mapping
// views keep serving v1 reads because both layouts still declare those collections.
// The version falls back to v1 when none was ever detected, which is what every
// network showed before v2 existed; a null here means bloc is unreachable.
const getContractState = async (accessToken: string, fresh = false): Promise<StakingContractState | null> => {
  if (!stakingAddress()) return null;

  const version = (await detectContractVersion(accessToken)) ?? "v1";
  try {
    return { version, state: await getStakingBlocState(accessToken, fresh) };
  } catch {
    return null;
  }
};

const getTokenInfo = async (
  accessToken: string,
  tokenAddress: string
): Promise<{ tokenName: string; tokenSymbol: string; tokenDecimals: string }> => {
  if (!tokenAddress) {
    return { tokenName: "STRATO", tokenSymbol: "STRATO", tokenDecimals: "18" };
  }

  try {
    const { data } = await cirrus.get(accessToken, `/${Token}`, {
      params: {
        address: `eq.${tokenAddress}`,
        select: "_name,_symbol,customDecimals",
      },
    });

    const token = data?.[0] || {};
    return {
      tokenName: token._name || "STRATO",
      tokenSymbol: token._symbol || "STRATO",
      tokenDecimals: String(token.customDecimals ?? "18"),
    };
  } catch {
    return { tokenName: "STRATO", tokenSymbol: "STRATO", tokenDecimals: "18" };
  }
};

const getTokenBalance = async (
  accessToken: string,
  tokenAddress: string,
  userAddress?: string
): Promise<string> => {
  const user = normalizeAddress(userAddress);
  if (!tokenAddress || !user) return "0";

  try {
    const { data } = await cirrus.get(accessToken, `/${Token}-_balances`, {
      params: {
        address: `eq.${tokenAddress}`,
        key: `eq.${user}`,
        select: "value::text",
      },
    });

    return data?.[0]?.value || "0";
  } catch {
    return "0";
  }
};

const getTokenAllowance = async (
  accessToken: string,
  tokenAddress: string,
  ownerAddress: string,
  spenderAddress: string
): Promise<bigint> => {
  const token = normalizeAddress(tokenAddress);
  const owner = normalizeAddress(ownerAddress);
  const spender = normalizeAddress(spenderAddress);
  if (!token || !owner || !spender) return 0n;

  try {
    const { data } = await cirrus.get(accessToken, `/${Token}-_allowances`, {
      params: {
        address: `eq.${token}`,
        key: `eq.${owner}`,
        key2: `eq.${spender}`,
        select: "value::text",
      },
    });

    return parseBigIntLike(data?.[0]?.value);
  } catch {
    return 0n;
  }
};

// STRATO oracle price (WAD); used to express network stake as USD TVL. Reads
// through getOraclePrices so it always agrees with the portfolio price map.
const getStratoTokenPriceWad = async (accessToken: string): Promise<bigint> => {
  const token = stratoTokenAddress();
  if (!token) return 0n;

  try {
    const prices = await getOraclePrices(accessToken, {
      key: `eq.${token}`,
      select: "asset:key,price:value::text",
    });
    return parseBigIntLike(prices.get(token));
  } catch {
    return 0n;
  }
};

const getOperatorRows = async (accessToken: string): Promise<Array<{ key: string; value: Record<string, any> }>> => {
  const address = stakingAddress();
  if (!address) return [];

  try {
    const { data } = await cirrus.get(accessToken, `/${StratoStaking}-operators`, {
      params: {
        address: `eq.${address}`,
        select: "key,value",
        order: "key.asc",
        limit: "500",
      },
    });

    return Array.isArray(data) ? data : [];
  } catch {
    return [];
  }
};

// Registry profiles, keyed by operator on v1 and by validator on v2. On v2 they come from the
// registry proxy's bloc state: it is the storage the running logic wrote, it omits never-written
// fields (Cirrus renders those as forty zeros, see profileText) and it is not reshaped by code
// uploads. v1 keeps the Cirrus read.
const getValidatorProfiles = async (
  accessToken: string,
  version: StakingContractVersion = "v1"
): Promise<Map<string, Record<string, any>>> => {
  const address = validatorRegistryAddress();
  const profiles = new Map<string, Record<string, any>>();
  if (!address) return profiles;

  if (version === "v2") {
    try {
      const state = await getBlocState(accessToken, extractContractName(ValidatorRegistry), address);
      for (const [key, value] of addressKeyed(state.operators)) profiles.set(key, value || {});
    } catch {
      // empty map: the page degrades to addresses without names
    }
    return profiles;
  }

  try {
    const { data } = await cirrus.get(accessToken, `/${ValidatorRegistry}-operators`, {
      params: {
        address: `eq.${address}`,
        select: "key,value",
        limit: "500",
      },
    });

    for (const row of data || []) {
      const key = normalizeAddress(row.key);
      if (key) profiles.set(key, row.value || {});
    }
  } catch {
    return profiles;
  }

  return profiles;
};

const getUserMap = async (
  accessToken: string,
  table: string,
  userAddress?: string
): Promise<Map<string, bigint>> => {
  const address = stakingAddress();
  const user = normalizeAddress(userAddress);
  const values = new Map<string, bigint>();
  if (!address || !user) return values;

  try {
    const { data } = await cirrus.get(accessToken, `/${StratoStaking}-${table}`, {
      params: {
        address: `eq.${address}`,
        key: `eq.${user}`,
        select: "key,key2,value::text",
        limit: "500",
      },
    });

    for (const row of data || []) {
      const operator = normalizeAddress(row.key2);
      if (operator) values.set(operator, parseBigIntLike(row.value));
    }
  } catch {
    return values;
  }

  return values;
};

const getUnbondingRequests = async (
  accessToken: string,
  userAddress?: string
): Promise<StratoUnbondingRequestInfo[]> => {
  const address = stakingAddress();
  const user = normalizeAddress(userAddress);
  if (!address || !user) return [];

  try {
    const { data } = await cirrus.get(accessToken, `/${StratoStaking}-unbondingQueue`, {
      params: {
        address: `eq.${address}`,
        key: `eq.${user}`,
        select: "key,key2,value",
        order: "key2.asc",
        limit: "500",
      },
    });

    const now = Math.floor(Date.now() / 1000);
    return (data || []).map((row: any) => {
      const value = row.value || {};
      const releaseTime = String(value.releaseTime || "0");
      const claimed = parseBoolLike(value.claimed);

      return {
        id: String(row.key2),
        amount: String(value.amount || "0"),
        releaseTime,
        claimed,
        ready: !claimed && Number(releaseTime) <= now,
      };
    });
  } catch {
    return [];
  }
};

// ---- v2 snapshot helpers ----

// A bloc mapping (object keyed by address) as a Map with normalized keys.
const addressKeyed = (mapping: unknown): Map<string, any> => {
  const values = new Map<string, any>();
  if (!mapping || typeof mapping !== "object" || Array.isArray(mapping)) return values;

  for (const [key, value] of Object.entries(mapping as Record<string, any>)) {
    const address = normalizeAddress(key);
    if (address) values.set(address, value);
  }
  return values;
};

// The user's row of a user => validator => value mapping.
const userRow = (mapping: unknown, user: string): Map<string, any> =>
  user && mapping && typeof mapping === "object" ? addressKeyed((mapping as Record<string, any>)[user]) : new Map();

// Records written before the upgrade carry no operator field: their key is their
// operator (StratoStaking.operatorOf / ValidatorRegistry.operatorOf do the same).
const recordOperator = (validator: string, record: Record<string, any>): string => {
  const operator = normalizeAddress(record?.operator);
  return isNormalizedAddress(operator) && !/^0+$/.test(operator) ? operator : validator;
};

// _minSelfBond: selfBondMinimum, or the default while it was never set.
const selfBondMinimumOf = (state: Record<string, any>): bigint => {
  const set = parseBigIntLike(state.selfBondMinimum);
  return set > 0n ? set : DEFAULT_SELF_BOND_MINIMUM;
};

const isSelfBondRuleActive = (state: Record<string, any>, now: bigint): boolean => {
  const graceUntil = parseBigIntLike(state.selfBondGraceUntil);
  return graceUntil > 0n && now >= graceUntil;
};

// _window: the stake-delay window the chain is in, or null while no delay is set. Stake
// waits through the window it arrived in and the one after.
const stakeDelayWindow = (state: Record<string, any>, now: bigint): bigint | null => {
  const delay = parseBigIntLike(state.stakeDelaySeconds);
  return delay > 0n ? (parseBigIntLike(state.stakeDelayGeneration) << 64n) + now / delay : null;
};

// _unmatured: the stake behind a validator that does not count toward its vote yet, from
// its row of pendingWeight (window => amount).
const unmaturedStake = (pendingByWindow: unknown, delayWindow: bigint | null): bigint => {
  if (delayWindow === null || !pendingByWindow || typeof pendingByWindow !== "object") return 0n;
  return Object.entries(pendingByWindow as Record<string, any>)
    .filter(([arrived]) => parseBigIntLike(arrived) === delayWindow || parseBigIntLike(arrived) + 1n === delayWindow)
    .reduce((sum, [, amount]) => sum + parseBigIntLike(amount), 0n);
};

// _waiting: how much of an operator's own bond is still waiting, from its pendingSelfBond record.
const waitingSelfBond = (pending: Record<string, any> | undefined, delayWindow: bigint | null): bigint => {
  if (delayWindow === null || !pending) return 0n;
  const newWindow = parseBigIntLike(pending.newWindow);
  const newAmount = parseBigIntLike(pending.newAmount);
  if (newWindow === delayWindow) {
    return parseBigIntLike(pending.oldWindow) + 1n === delayWindow ? newAmount + parseBigIntLike(pending.oldAmount) : newAmount;
  }
  return newWindow + 1n === delayWindow ? newAmount : 0n;
};

// _requireJoinsOpen, with the last processed block (the last block with a transaction)
// standing in for the head.
const isJoinsOpen = (state: Record<string, any>): boolean => {
  const from = parseBigIntLike(state.joinsOpenFromBlock);
  return from > 0n && parseBigIntLike(state.lastProcessedBlock) >= from;
};

type V2ValidatorRecord = {
  validator: string;
  operator: string;
  value: Record<string, any>;
  active: boolean;
  isValidator: boolean;
  commissionBps: bigint;
  selfBond: bigint;
  delegatedStake: bigint;
  totalStake: bigint;
  jailedUntil: bigint;
  exitReadyTime: bigint;
  status: StratoOperatorStatus;
  requiredStake: bigint;
  requiredStakeCountsDelegations: boolean;
  eligible: boolean;
  // What the validator votes with: its stake less what is still waiting out the stake delay.
  votingWeight: bigint;
  // Can take a seat by right now: eligible, not seated, not pinned out or held by the admins,
  // and its bond has waited out the delay (StratoStaking.isWaiter).
  isWaiter: boolean;
};

// Every listed record with the lifecycle facts StratoStaking derives (status, eligible,
// isWaiter), ordered by validator address like the v1 Cirrus read. pinnedOut is
// governance's part of the waiter test (getPinnedOut); callers that do not use isWaiter
// leave it out.
const v2ValidatorRecords = (state: Record<string, any>, pinnedOut: Set<string> = new Set()): V2ValidatorRecord[] => {
  const now = BigInt(Math.floor(Date.now() / 1000));
  const minStake = parseBigIntLike(state.minStake);
  const selfBondMinimum = selfBondMinimumOf(state);
  const selfBondRuleActive = isSelfBondRuleActive(state, now);
  const delayWindow = stakeDelayWindow(state, now);
  const pendingWeightMap = addressKeyed(state.pendingWeight);
  const pendingSelfBondMap = addressKeyed(state.pendingSelfBond);
  const isValidatorMap = addressKeyed(state.isValidator);
  const selfBondRuleSeatMap = addressKeyed(state.seatedUnderSelfBondRule);
  const jailedUntilMap = addressKeyed(state.jailedUntil);
  const exitReadyMap = addressKeyed(state.exitReadyTime);

  return [...addressKeyed(state.operators).entries()]
    .filter(([, value]) => value && typeof value === "object" && parseBoolLike(value.exists))
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([validator, value]) => {
      const active = parseBoolLike(value.active);
      const isValidator = parseBoolLike(isValidatorMap.get(validator));
      const selfBond = parseBigIntLike(value.selfBond);
      const delegatedStake = parseBigIntLike(value.delegatedStake);
      const totalStake = selfBond + delegatedStake;
      const jailedUntil = parseBigIntLike(jailedUntilMap.get(validator));
      const exitReadyTime = parseBigIntLike(exitReadyMap.get(validator));
      // _meetsMinStake: a candidate, or a seat taken under the self-bond rule, needs
      // selfBondMinimum of self-bond; a seat from before the rule keeps minStake, on combined
      // stake until the self-bond grace ends and on self-bond after.
      const selfBondSeat = !isValidator || parseBoolLike(selfBondRuleSeatMap.get(validator));
      const requiredStake = selfBondSeat ? selfBondMinimum : minStake;
      const requiredStakeCountsDelegations = !selfBondSeat && !selfBondRuleActive;
      const meetsMinStake = (requiredStakeCountsDelegations ? totalStake : selfBond) >= requiredStake;
      const eligible = active && meetsMinStake && now >= jailedUntil && (exitReadyTime === 0n || now < exitReadyTime);
      // _votingWeight and _bondMatured.
      const unmatured = unmaturedStake(pendingWeightMap.get(validator), delayWindow);
      const waitingBond = waitingSelfBond(pendingSelfBondMap.get(validator), delayWindow);
      const bondMatured = selfBond >= waitingBond && selfBond - waitingBond >= selfBondMinimum;

      return {
        validator,
        operator: recordOperator(validator, value),
        value,
        active,
        isValidator,
        commissionBps: parseBigIntLike(value.commissionBps),
        selfBond,
        delegatedStake,
        totalStake,
        jailedUntil,
        exitReadyTime,
        status: !active ? 3 : isValidator ? 2 : 1,
        requiredStake,
        requiredStakeCountsDelegations,
        eligible,
        votingWeight: unmatured >= totalStake ? 0n : totalStake - unmatured,
        isWaiter: eligible && !isValidator && !pinnedOut.has(validator) && bondMatured,
      };
    });
};

const v2UnbondingRequests = (state: Record<string, any>, user: string): StratoUnbondingRequestInfo[] => {
  const queue = user ? state.unbondingQueue?.[user] : undefined;
  if (!queue || typeof queue !== "object") return [];

  const now = Math.floor(Date.now() / 1000);
  return Object.entries(queue as Record<string, any>)
    .map(([id, raw]) => {
      const value = raw || {};
      const releaseTime = uintString(value.releaseTime);
      const claimed = parseBoolLike(value.claimed);
      return {
        id: String(id),
        amount: uintString(value.amount),
        releaseTime,
        claimed,
        ready: !claimed && Number(releaseTime) <= now,
      };
    })
    .sort((a, b) => Number(parseBigIntLike(a.id) - parseBigIntLike(b.id)));
};

// ---- v2 realized block-reward APY ----
//
// Realized APY is what the trailing week's STRATO rewards paid per unit of the stake that
// was behind the validator when each reward was earned, not per unit of today's stake:
// dividing a week of rewards by the current stake makes a validator that just lost stake
// look better and one that just gained stake look worse. The week is cut into segments at
// the times stake changed, rewards are summed per segment and validator in Postgres, and
// each segment's rewards are divided by the stake the validator had during it, rebuilt by
// undoing the week's stake events from the current snapshot.
//
// Reads per refresh (one per RECENT_REWARDS_TTL_MS, shared by every request): one paged read
// of the week's stake events, plus at most MAX_REWARD_SEGMENTS reward sums, at most
// REWARD_SEGMENT_CONCURRENCY at a time. Plus, once per bloc snapshot, one paged read of the
// stake events indexed since (getStakeTail), so the snapshot's stakes and the history agree.

const REWARD_WINDOW_DAYS = 7n;
const REWARD_WINDOW_SECONDS = 7 * 24 * 60 * 60;
const RECENT_REWARDS_TTL_MS = 60 * 1000;
// A busy week is not cut at every stake event: past this many segments the cuts snap to a
// grid of REWARD_WINDOW_SECONDS / MAX_REWARD_SEGMENTS (3.5 hours) and each segment is divided
// by the validator's time-weighted stake over it.
const MAX_REWARD_SEGMENTS = 48;
const REWARD_SEGMENT_CONCURRENCY = 6;

// Every event that changes a record's selfBond + delegatedStake (StratoStaking: stake,
// moveStake and refileStake via _moveDelegation, unstake, selfBond, unbondSelf and
// _releaseSelfBond). One missing here would skew every earlier segment of its validator.
const STAKE_EVENT_NAMES = ["Staked", "StakeMoved", "UnbondingStarted", "SelfBonded", "SelfBondUnbondingStarted"];

// A change of `delta` to the stake behind `validator`, at `time` (unix seconds).
type StakeChange = { time: number; validator: string; delta: bigint };

// STRATO credited per validator in (start, end] (the first segment also takes `start`).
type RewardSegment = { start: number; end: number; credited: Map<string, bigint> };

// eventIds: the Cirrus ids of the stake events read, lastEventId the highest (0 when none),
// so the events that arrive after the history was read can be told apart (getStakeTail).
type RewardHistory = {
  since: number;
  until: number;
  changes: StakeChange[];
  segments: RewardSegment[];
  eventIds?: Set<string>;
  lastEventId?: bigint;
};

let rewardHistoryCache: { address: string; expiresAt: number; history: Promise<RewardHistory | null> } | null = null;

// Cirrus keeps block_timestamp as text in this form ("2026-09-14 19:47:31 UTC"), so a gte
// on the same form compares chronologically.
const cirrusTimestamp = (epochSeconds: number): string =>
  new Date(epochSeconds * 1000).toISOString().replace("T", " ").replace(/\.\d{3}Z$/, " UTC");

const parseCirrusTimestamp = (value: unknown): number | null => {
  const ms = new Date(String(value || "")).getTime();
  return Number.isFinite(ms) ? Math.floor(ms / 1000) : null;
};

// An Event row's attributes: an object, or JSON text on some Cirrus versions.
const eventAttributes = (attributes: unknown): Record<string, any> => {
  if (typeof attributes === "string") {
    try {
      const parsed = JSON.parse(attributes);
      return parsed && typeof parsed === "object" ? parsed : {};
    } catch {
      return {};
    }
  }
  return attributes && typeof attributes === "object" ? (attributes as Record<string, any>) : {};
};

// The stake changes a Cirrus Event row stands for; none for anything else.
export const stakeChangesOf = (row: { event_name?: unknown; block_timestamp?: unknown; attributes?: unknown }): StakeChange[] => {
  const time = parseCirrusTimestamp(row.block_timestamp);
  const attributes = eventAttributes(row.attributes);
  const amount = parseBigIntLike(attributes.amount);
  if (time === null || amount <= 0n) return [];

  const change = (validator: unknown, delta: bigint): StakeChange[] => {
    const address = normalizeAddress(validator);
    return address ? [{ time, validator: address, delta }] : [];
  };
  switch (row.event_name) {
    case "Staked":
    case "SelfBonded":
      return change(attributes.validator, amount);
    case "UnbondingStarted":
    case "SelfBondUnbondingStarted":
      return change(attributes.validator, -amount);
    case "StakeMoved":
      return [...change(attributes.fromValidator, -amount), ...change(attributes.toValidator, amount)];
    default:
      return [];
  }
};

// Where the window is cut: every time stake changed, or, past MAX_REWARD_SEGMENTS segments,
// those times rounded to the nearest point of an even grid.
export const segmentBoundaries = (since: number, until: number, changeTimes: number[]): number[] => {
  const inside = (times: number[]) => [...new Set(times)].filter((t) => t > since && t < until).sort((a, b) => a - b);
  const exact = inside(changeTimes);
  if (exact.length < MAX_REWARD_SEGMENTS) return exact;
  const step = (until - since) / MAX_REWARD_SEGMENTS;
  return inside(exact.map((t) => Math.round(since + Math.round((t - since) / step) * step)));
};

const readStakeEvents = (accessToken: string, address: string, filter: Record<string, string>): Promise<any[]> =>
  cirrusGetAll(accessToken, `/${constants.Event}`, {
    address: `eq.${address}`,
    event_name: `in.(${STAKE_EVENT_NAMES.join(",")})`,
    ...filter,
    select: "id,event_name,block_timestamp,attributes",
    order: "id.asc",
  });

const fetchRewardHistory = async (accessToken: string, address: string): Promise<RewardHistory> => {
  const until = Math.floor(Date.now() / 1000);
  const since = until - REWARD_WINDOW_SECONDS;

  const stakeEvents = await readStakeEvents(accessToken, address, { block_timestamp: `gte.${cirrusTimestamp(since)}` });
  const changes = stakeEvents.flatMap(stakeChangesOf).filter((change) => change.time >= since);
  const eventIds = new Set(stakeEvents.map((row) => String(row.id)));
  const lastEventId = stakeEvents.reduce((max: bigint, row) => {
    const id = parseBigIntLike(row.id);
    return id > max ? id : max;
  }, 0n);

  const cuts = [since, ...segmentBoundaries(since, until, changes.map((change) => change.time)), until];
  const bounds = cuts.slice(0, -1).map((start, i) => ({ start, end: cuts[i + 1], last: i === cuts.length - 2 }));

  // STRATO block rewards and emission-schedule payouts per validator, summed in Postgres
  // (otherwise one row per block), with ::text keeping 18-decimal totals exact through JSON.
  // Segments are (start, end]: a reward in the same second as a stake change belongs to the
  // segment before it. StratoStaking.processBlock, which pays production, runs once per
  // block inside the first transaction's fee payment (FeeRouter.payFees), before any
  // transaction body, so it is credited on the stake from before that block's stake events.
  // (Two blocks in one second could split the other way; that is ignored.) The first
  // segment also takes `since`, and the last is left open so a reward credited after
  // `until` still counts.
  const sumSegment = async ({ start, end, last }: { start: number; end: number; last: boolean }): Promise<RewardSegment> => {
    const lower = `${start === since ? "gte" : "gt"}.${cirrusTimestamp(start)}`;
    const { data } = await cirrus.get(accessToken, `/${constants.Event}`, {
      params: {
        address: `eq.${address}`,
        event_name: "in.(BlockRewardCredited,ProductionRewarded)",
        ...(last
          ? { block_timestamp: lower }
          : { and: `(block_timestamp.${lower},block_timestamp.lte.${cirrusTimestamp(end)})` }),
        select: "validator:attributes->>validator,amount:attributes->>amount::numeric.sum()::text",
      },
    });
    const credited = new Map<string, bigint>();
    for (const row of Array.isArray(data) ? data : []) {
      const validator = normalizeAddress(row.validator);
      if (validator) credited.set(validator, (credited.get(validator) || 0n) + parseBigIntLike(row.amount));
    }
    return { start, end, credited };
  };

  const segments: RewardSegment[] = [];
  for (let i = 0; i < bounds.length; i += REWARD_SEGMENT_CONCURRENCY) {
    segments.push(...await Promise.all(bounds.slice(i, i + REWARD_SEGMENT_CONCURRENCY).map(sumSegment)));
  }
  return { since, until, changes, segments, eventIds, lastEventId };
};

// The week's rewards and stake events, shared for RECENT_REWARDS_TTL_MS. null when Cirrus
// could not answer: the APYs then read as unknown ("-") rather than failing the page, and
// the failure is not cached.
const getRewardHistory = (accessToken: string): Promise<RewardHistory | null> => {
  const address = stakingAddress();
  if (!address) return Promise.resolve(null);
  if (rewardHistoryCache?.address === address && Date.now() < rewardHistoryCache.expiresAt) {
    return rewardHistoryCache.history;
  }

  const history = fetchRewardHistory(accessToken, address).catch(() => {
    if (rewardHistoryCache === entry) rewardHistoryCache = null;
    return null;
  });
  const entry = { address, expiresAt: Date.now() + RECENT_REWARDS_TTL_MS, history };
  rewardHistoryCache = entry;
  return history;
};

// The stake events Cirrus has indexed since `history` was read, read once per bloc snapshot
// (keyed by the snapshot object, which getBlocState shares for BLOC_STATE_TTL_MS and replaces
// on a fresh read). The snapshot's stakes are newer than the cached history; undoing these
// first brings them back to the history's end, so a deposit or move made after the history
// was read does not change the week's denominators. What remains is Cirrus's indexing lag
// behind the chain: an event in the snapshot but not yet indexed. null when Cirrus could
// not answer (not cached).
const stakeTailCache = new WeakMap<object, { history: RewardHistory; changes: Promise<StakeChange[] | null> }>();

const getStakeTail = (accessToken: string, state: Record<string, any>, history: RewardHistory): Promise<StakeChange[] | null> => {
  const cached = stakeTailCache.get(state);
  if (cached?.history === history) return cached.changes;

  const address = stakingAddress();
  const lastEventId = history.lastEventId ?? 0n;
  const changes = readStakeEvents(
    accessToken,
    address,
    lastEventId > 0n ? { id: `gt.${lastEventId}` } : { block_timestamp: `gte.${cirrusTimestamp(history.since)}` }
  )
    .then((rows) => rows.filter((row) => !history.eventIds?.has(String(row.id))).flatMap(stakeChangesOf))
    .catch(() => {
      if (stakeTailCache.get(state) === entry) stakeTailCache.delete(state);
      return null;
    });
  const entry = { history, changes };
  stakeTailCache.set(state, entry);
  return changes;
};

// Each validator's realized yield over the trailing week, with the stakes of `state`
// brought back to the history's end first. null when Cirrus could not answer either read:
// the realized APYs are then unknown ("-"), not zero.
const getRealizedYields = async (accessToken: string, state: Record<string, any>): Promise<Map<string, Ratio> | null> => {
  const history = await getRewardHistory(accessToken);
  if (!history) return null;
  const tail = await getStakeTail(accessToken, state, history);
  if (!tail) return null;
  return realizedYields({ ...history, changes: [...history.changes, ...tail] }, recordStakes(v2ValidatorRecords(state)));
};

// A validator's yield over the window: STRATO earned per unit of stake, num / den, in one of
// two bounded forms (never an exact fraction grown across segments, whose denominators
// multiply into hundreds of thousands of bits on a busy week and stall the event loop):
// - no stake change inside the window: { credited, stake }, the week's rewards over the one
//   stake the validator had, so realizedApyBps gives exactly the plain
//   credited * 365 * net / (7 * stake);
// - otherwise fixed point: { Σ ceil(credited * seconds * YIELD_SCALE / stakeSeconds),
//   YIELD_SCALE }. Each segment is rounded up, so the sum is an upper bound exceeding the
//   exact yield by under 1e-36 per unit of stake per segment (under 1e-34 for the week).
//   realizedApyBps then floors to the bps, which gives the exact figure's bps unless that
//   figure lies within 1e-34 below a bps boundary; rounding down instead would turn every
//   figure that is exactly a whole bps (7 on 3650 is 10.00%) into the bps below.
type Ratio = { num: bigint; den: bigint };
const YIELD_SCALE = 10n ** 36n;

const ceilDiv = (a: bigint, b: bigint): bigint => (a + b - 1n) / b;

// STRATO earned per unit of stake over the window, gross of commission, by validator:
// the sum over segments of what the validator was credited in the segment over its
// (time-weighted) stake during it. `currentStakes` is each record's selfBond +
// delegatedStake now; the stake before each event in the window is rebuilt by undoing it.
// A segment in which the validator had no stake is skipped; a validator with no stake now
// earns nothing.
export const realizedYields = (history: RewardHistory | null, currentStakes: Map<string, bigint>): Map<string, Ratio> => {
  const yields = new Map<string, Ratio>();
  if (!history) return yields;

  const changesByValidator = new Map<string, StakeChange[]>();
  for (const change of history.changes) {
    const list = changesByValidator.get(change.validator) || [];
    list.push(change);
    changesByValidator.set(change.validator, list);
  }

  for (const [validator, currentStake] of currentStakes) {
    if (currentStake <= 0n) continue;

    // Piecewise-constant stake over [since, until], walking back from now. Changes at one
    // time apply together. The piece ending at a change carries the stake from before it,
    // which is what a reward in that second was credited on (see sumSegment), and the
    // (start, end] segments put such a reward in the segment that piece covers. Changes
    // after `until` (see getStakeTail) are undone without covering any segment.
    const changes = [...(changesByValidator.get(validator) || [])].sort((a, b) => a.time - b.time);
    const pieces: Array<{ from: number; to: number; stake: bigint }> = [];
    let stake = currentStake;
    let to = history.until;
    for (let i = changes.length - 1; i >= 0;) {
      const time = changes[i].time;
      pieces.push({ from: time, to, stake });
      while (i >= 0 && changes[i].time === time) stake -= changes[i--].delta;
      to = time;
    }
    pieces.push({ from: history.since, to, stake });

    const inWindow = pieces.filter((piece) => Math.min(piece.to, history.until) > Math.max(piece.from, history.since));
    if (inWindow.length === 1) {
      // One stake all week: the exact form.
      const credited = history.segments.reduce((sum, segment) => sum + (segment.credited.get(validator) || 0n), 0n);
      if (credited > 0n && inWindow[0].stake > 0n) yields.set(validator, { num: credited, den: inWindow[0].stake });
      continue;
    }

    let scaled = 0n;
    for (const segment of history.segments) {
      const credited = segment.credited.get(validator) || 0n;
      if (credited <= 0n) continue;
      // A segment cut at the stake changes lies inside one piece; a merged one is divided
      // by the stake averaged over its length.
      const end = Math.min(segment.end, history.until);
      let stakeSeconds = 0n;
      for (const piece of inWindow) {
        const overlap = Math.min(piece.to, end) - Math.max(piece.from, segment.start);
        if (overlap > 0 && piece.stake > 0n) stakeSeconds += piece.stake * BigInt(overlap);
      }
      const seconds = BigInt(end - segment.start);
      if (stakeSeconds <= 0n || seconds <= 0n) continue;
      scaled += ceilDiv(credited * seconds * YIELD_SCALE, stakeSeconds);
    }
    if (scaled > 0n) yields.set(validator, { num: scaled, den: YIELD_SCALE });
  }
  return yields;
};

const netOfCommissionBps = (commissionBps: bigint): bigint =>
  BPS_DIVISOR - (commissionBps >= BPS_DIVISOR ? BPS_DIVISOR : commissionBps);

// A window's per-stake yield, net of commission, annualised, in bps. Delegators receive
// amount * delegated/weight * (1 - commission), i.e. amount * (1 - commission) / weight per
// unit. Commission is today's for the whole window: it changes rarely (CommissionUpdated)
// and its history is not rebuilt.
const realizedApyBps = (yieldRatio: Ratio | undefined, commissionBps: bigint): bigint => {
  if (!yieldRatio || yieldRatio.num <= 0n || yieldRatio.den <= 0n) return 0n;
  return (yieldRatio.num * 365n * netOfCommissionBps(commissionBps)) / (REWARD_WINDOW_DAYS * yieldRatio.den);
};

// Commission as StratoStaking charges it: capped at maxCommissionBps.
const effectiveCommissionBps = (state: Record<string, any>, commissionBps: bigint): bigint => {
  const cap = parseBigIntLike(state.maxCommissionBps);
  return commissionBps < cap ? commissionBps : cap;
};

const recordStakes = (records: V2ValidatorRecord[]): Map<string, bigint> =>
  new Map(records.map((record) => [record.validator, record.totalStake]));

// The network's realized APY, gross of commission: each listed record's realized yield
// weighted by its stake now. With no stake changes in the window this is the week's
// rewards over the rewardable stake.
//
// Summed in YIELD_SCALE fixed point. A yield in the exact form contributes
// credited * stake * YIELD_SCALE / stake, which divides exactly when its stake is today's,
// so with no stake changes at all this is exactly Σ credited / Σ stake; a fixed-point yield
// contributes exactly num * stake. Only a validator with changes after the history (see
// getStakeTail) rounds, up by less than one unit of YIELD_SCALE, as realizedYields does.
const networkApyBps = (records: V2ValidatorRecord[], yields: Map<string, Ratio> | null): bigint => {
  if (!yields) return 0n;
  let stake = 0n;
  let weighted = 0n;
  for (const record of records) {
    if (!record.active || record.totalStake <= 0n) continue;
    stake += record.totalStake;
    const ratio = yields.get(record.validator);
    if (ratio) weighted += ceilDiv(ratio.num * record.totalStake * YIELD_SCALE, ratio.den);
  }
  return stake > 0n ? realizedApyBps({ num: weighted, den: YIELD_SCALE * stake }, 0n) : 0n;
};

// ---- v2 expected APY ----

// StratoStaking._sqrt: integer square root rounded down (Babylonian).
const sqrtBigInt = (x: bigint): bigint => {
  if (x <= 0n) return 0n;
  let z = (x + 1n) / 2n;
  let y = x;
  while (z < y) {
    y = z;
    z = (x / z + z) / 2n;
  }
  return y;
};

// StratoStaking.emissionAnnualRate: E0 * sqrt(S / S0) * (R / R0) STRATO a year, at consensus
// weight S (selfBond + delegatedStake over the set) and reserve R; 0 before the schedule is
// committed.
export const emissionAnnualRate = (state: Record<string, any>, consensusWeight: bigint): bigint => {
  if (parseBigIntLike(state.emissionStartTime) === 0n) return 0n;
  const e0 = parseBigIntLike(state.emissionRateE0);
  const s0 = parseBigIntLike(state.emissionStakeS0);
  const r0 = parseBigIntLike(state.emissionReserveR0);
  const reserve = parseBigIntLike(state.emissionReserve);
  if (consensusWeight <= 0n || reserve <= 0n || s0 <= 0n || r0 <= 0n) return 0n;
  const annual = (e0 * sqrtBigInt(consensusWeight * s0)) / s0;
  return (annual * reserve) / r0;
};

type ExpectedYield = {
  annualEmission: bigint;
  // Each validator's weight in the proposer draw, and the draw's total.
  proposerWeights: Map<string, bigint>;
  totalProposerWeight: bigint;
};

// The schedule's yearly release, at the consensus set's full stake as the contract measures
// it, and the proposer draw it is shared by. Every seated record counts, active or not, as in
// StratoStaking.consensusWeight: a record kicked while the governance link is off stays
// seated with its delegated stake, draws proposals and is paid nothing (expectedApyBps).
// Consensus draws by the weights governance publishes (publishedProposerWeights), over every
// validator governance lists, including any staking does not pay. Without them (link off,
// nothing published, read failed) the staking contract's voting weights stand in: stake
// less what is still waiting out the stake delay.
const expectedYieldBasis = (
  state: Record<string, any>,
  records: V2ValidatorRecord[],
  published: Map<string, bigint> | null = null
): ExpectedYield => {
  let consensusWeight = 0n;
  const votingWeights = new Map<string, bigint>();
  for (const record of records) {
    if (!record.isValidator) continue;
    consensusWeight += record.totalStake;
    votingWeights.set(record.validator, record.votingWeight);
  }
  const proposerWeights = published ?? votingWeights;
  let totalProposerWeight = 0n;
  for (const weight of proposerWeights.values()) totalProposerWeight += weight;
  return { annualEmission: emissionAnnualRate(state, consensusWeight), proposerWeights, totalProposerWeight };
};

// What a unit of stake behind this validator would earn in a year at today's stake, proposer
// weight, reserve and commission, in bps: the emission times its share of the proposer draw,
// over its full stake (what _creditRewards divides by). A projection: missed proposals,
// jailing and later stake moves are not modelled. Outside the consensus set it is paid
// nothing.
const expectedApyBps = (basis: ExpectedYield, record: V2ValidatorRecord, commissionBps: bigint): bigint => {
  if (!record.isValidator || !record.active || record.totalStake <= 0n) return 0n;
  if (basis.annualEmission <= 0n || basis.totalProposerWeight <= 0n) return 0n;
  const weight = basis.proposerWeights.get(record.validator) ?? 0n;
  return (basis.annualEmission * weight * netOfCommissionBps(commissionBps))
    / (basis.totalProposerWeight * record.totalStake);
};

// The network's expected APY, gross of commission, weighted like networkApyBps.
const networkExpectedApyBps = (basis: ExpectedYield, records: V2ValidatorRecord[]): bigint => {
  let stake = 0n;
  let weighted = 0n;
  for (const record of records) {
    if (!record.active || record.totalStake <= 0n) continue;
    stake += record.totalStake;
    weighted += expectedApyBps(basis, record, 0n) * record.totalStake;
  }
  return stake > 0n ? weighted / stake : 0n;
};

// Account-level APYs: "-" when there is nothing to show.
const apyOrDash = (bps: bigint): string => (bps > 0n ? formatBpsAsPercent(bps) : "-");

// Total STRATO the user has locked in the staking contract: delegated stake,
// operator self-bond, and unclaimed unbonding amounts. Consumed by the tokens
// service so staked STRATO stays visible in portfolio balances.
export const getUserStakedStratoBalance = async (
  accessToken: string,
  userAddress?: string
): Promise<{ tokenAddress: string; amount: bigint }> => {
  const address = stakingAddress();
  const user = normalizeAddress(userAddress);
  const tokenAddress = stratoTokenAddress();
  if (!address || !user || !tokenAddress) return { tokenAddress, amount: 0n };

  // v2: self-bond belongs to the operator of each validator record, not to its key.
  if ((await detectContractVersion(accessToken)) === "v2") {
    const state = await getStakingBlocState(accessToken).catch(() => null);
    if (state) {
      let amount = 0n;
      for (const stake of userRow(state.delegatedStake, user).values()) amount += parseBigIntLike(stake);
      for (const record of v2ValidatorRecords(state)) {
        if (record.operator === user) amount += record.selfBond;
      }
      for (const request of v2UnbondingRequests(state, user)) {
        if (!request.claimed) amount += parseBigIntLike(request.amount);
      }
      return { tokenAddress, amount };
    }
  }

  const [delegations, operatorRows, unbondingRequests] = await Promise.all([
    getUserMap(accessToken, "delegatedStake", user),
    cirrus.get(accessToken, `/${StratoStaking}-operators`, {
      params: { address: `eq.${address}`, key: `eq.${user}`, select: "value" },
    }).catch(() => ({ data: [] })),
    getUnbondingRequests(accessToken, user),
  ]);

  let amount = 0n;
  for (const stake of delegations.values()) amount += stake;
  amount += parseBigIntLike((operatorRows.data?.[0]?.value || {}).selfBond);
  for (const request of unbondingRequests) {
    if (!request.claimed) amount += parseBigIntLike(request.amount);
  }

  return { tokenAddress, amount };
};

// Lifetime claimed rewards (delegator and operator), summed from Cirrus events.
// Combined with current claimable rewards this gives total earned through staking.
// Both layouts name the claimant `user` / `operator` in these events.
const getLifetimeClaimedRewards = async (
  accessToken: string,
  userAddress?: string
): Promise<bigint> => {
  const address = stakingAddress();
  const user = normalizeAddress(userAddress);
  if (!address || !user) return 0n;

  try {
    const data = await cirrusGetAll(accessToken, `/${constants.Event}`, {
      address: `eq.${address}`,
      or: `(and(event_name.eq.DelegatorRewardsClaimed,attributes->>user.eq.${user}),and(event_name.eq.OperatorRewardsClaimed,attributes->>operator.eq.${user}))`,
      select: "amount:attributes->>amount",
      order: "id.asc",
    });

    return data.reduce(
      (sum: bigint, row: any) => sum + parseBigIntLike(row.amount),
      0n
    );
  } catch {
    return 0n;
  }
};

// ---- v1 reward schedule projection ----

const projectedRewardIndexes = (state: Record<string, any>): {
  baseIndex: bigint;
  stakeIndex: bigint;
  rewardReserve: bigint;
  scheduledRewardRemaining: bigint;
  baseRewardRate: bigint;
  stakeRewardRate: bigint;
} => {
  let baseIndex = parseBigIntLike(state.baseRewardPerOperatorStored);
  let stakeIndex = parseBigIntLike(state.globalStakeRewardPerTokenStored);
  let rewardReserve = parseBigIntLike(state.rewardReserve);
  let scheduledRewardRemaining = parseBigIntLike(state.scheduledRewardRemaining);
  let baseRewardRate = parseBigIntLike(state.baseRewardRate);
  let stakeRewardRate = parseBigIntLike(state.stakeRewardRate);
  const periodStart = Number(state.periodStart || 0);
  const periodFinish = Number(state.periodFinish || 0);
  const lastUpdateTime = Number(state.lastUpdateTime || 0);
  const now = Math.floor(Date.now() / 1000);
  const current = Math.min(now, periodFinish);

  const finishScheduleIfEnded = () => {
    if (periodFinish > 0 && now >= periodFinish) {
      baseRewardRate = 0n;
      stakeRewardRate = 0n;
      scheduledRewardRemaining = 0n;
    }
  };

  if (!current || now < periodStart || current <= lastUpdateTime) {
    finishScheduleIfEnded();
    return { baseIndex, stakeIndex, rewardReserve, scheduledRewardRemaining, baseRewardRate, stakeRewardRate };
  }

  const activeOperatorCount = parseBigIntLike(state.activeOperatorCount);
  const totalRewardableStake = parseBigIntLike(state.totalRewardableStake);
  const delta = BigInt(current - lastUpdateTime);

  if (baseRewardRate > 0n && activeOperatorCount > 0n && scheduledRewardRemaining > 0n) {
    let baseAccrued = baseRewardRate * delta;
    if (baseAccrued > scheduledRewardRemaining) baseAccrued = scheduledRewardRemaining;

    const perOperator = baseAccrued / activeOperatorCount;
    const allocatedBase = perOperator * activeOperatorCount;
    if (allocatedBase > 0n) {
      baseIndex += perOperator;
      rewardReserve = rewardReserve > allocatedBase ? rewardReserve - allocatedBase : 0n;
      scheduledRewardRemaining -= allocatedBase;
    }
  }

  if (stakeRewardRate > 0n && totalRewardableStake > 0n && scheduledRewardRemaining > 0n) {
    let stakeAccrued = stakeRewardRate * delta;
    if (stakeAccrued > scheduledRewardRemaining) stakeAccrued = scheduledRewardRemaining;

    const rewardPerStake = (stakeAccrued * WAD) / totalRewardableStake;
    const allocatedStake = (rewardPerStake * totalRewardableStake) / WAD;

    if (allocatedStake > 0n) {
      stakeIndex += rewardPerStake;
      rewardReserve = rewardReserve > allocatedStake ? rewardReserve - allocatedStake : 0n;
      scheduledRewardRemaining -= allocatedStake;
    }
  }

  if (current === periodFinish && now >= periodFinish) {
    baseRewardRate = 0n;
    stakeRewardRate = 0n;
    scheduledRewardRemaining = 0n;
  } else if (scheduledRewardRemaining === 0n) {
    baseRewardRate = 0n;
    stakeRewardRate = 0n;
  }

  return { baseIndex, stakeIndex, rewardReserve, scheduledRewardRemaining, baseRewardRate, stakeRewardRate };
};

const projectedOperatorRewards = (
  operator: Record<string, any>,
  currentIndexes: { baseIndex: bigint; stakeIndex: bigint }
): { base: bigint; selfBond: bigint; commission: bigint } => {
  let base = parseBigIntLike(operator.pendingBaseRewards);
  let selfBondReward = parseBigIntLike(operator.pendingSelfBondRewards);
  let commission = parseBigIntLike(operator.pendingCommission);

  if (!parseBoolLike(operator.active)) {
    return { base, selfBond: selfBondReward, commission };
  }

  const basePaid = parseBigIntLike(operator.baseRewardPerOperatorPaid);
  if (currentIndexes.baseIndex > basePaid) {
    base += currentIndexes.baseIndex - basePaid;
  }

  const stakePaid = parseBigIntLike(operator.stakeRewardPerTokenPaid);
  if (currentIndexes.stakeIndex > stakePaid) {
    const stakeDelta = currentIndexes.stakeIndex - stakePaid;
    const selfBond = parseBigIntLike(operator.selfBond);
    const delegatedStake = parseBigIntLike(operator.delegatedStake);

    selfBondReward += (selfBond * stakeDelta) / WAD;

    const userGross = (delegatedStake * stakeDelta) / WAD;
    commission += (userGross * parseBigIntLike(operator.commissionBps)) / BPS_DIVISOR;
  }

  return { base, selfBond: selfBondReward, commission };
};

const projectedDelegatorIndex = (
  operator: Record<string, any>,
  currentStakeIndex: bigint
): bigint => {
  const stored = parseBigIntLike(operator.delegatorRewardPerStakeStored);
  if (!parseBoolLike(operator.active)) return stored;

  const paid = parseBigIntLike(operator.stakeRewardPerTokenPaid);
  const delegatedStake = parseBigIntLike(operator.delegatedStake);
  if (currentStakeIndex <= paid || delegatedStake <= 0n) return stored;

  const stakeDelta = currentStakeIndex - paid;
  const userGross = (delegatedStake * stakeDelta) / WAD;
  const commission = (userGross * parseBigIntLike(operator.commissionBps)) / BPS_DIVISOR;
  const userNet = userGross - commission;

  return stored + ((userNet * WAD) / delegatedStake);
};

const validatorApyBps = (
  state: Record<string, any>,
  commissionBps: bigint,
  stakeRewardRate: bigint
): bigint => {
  const totalRewardableStake = parseBigIntLike(state.totalRewardableStake);
  if (totalRewardableStake <= 0n) return 0n;

  const now = Math.floor(Date.now() / 1000);
  const periodFinish = Number(state.periodFinish || 0);
  if (!periodFinish || now >= periodFinish) return 0n;

  const grossBps = (stakeRewardRate * YEAR_SECONDS * BPS_DIVISOR) / totalRewardableStake;
  const netCommissionBps = commissionBps >= BPS_DIVISOR ? BPS_DIVISOR : commissionBps;
  return (grossBps * (BPS_DIVISOR - netCommissionBps)) / BPS_DIVISOR;
};

// Network staking APY for the Earn page. v1: best available net schedule APY across
// active operators. v2: realized trailing-week block rewards, on the stake each validator
// had when they were earned, weighted by stake (networkApyBps). Consumed by the earn service
// so the portfolio STRATO row can show combined native + rewards APY.
export const getStratoStakingNetworkApy = async (accessToken: string): Promise<string | null> => {
  const contractState = await getContractState(accessToken);
  if (!contractState) return null;

  const { state, version } = contractState;
  if (version === "v2") {
    const apyBps = networkApyBps(v2ValidatorRecords(state), await getRealizedYields(accessToken, state));
    return apyBps > 0n ? formatBpsAsPercent(apyBps) : null;
  }

  const currentIndexes = projectedRewardIndexes(state);
  const operatorRows = await getOperatorRows(accessToken);

  let bestBps = 0n;
  for (const row of operatorRows) {
    const value = row.value || {};
    if (!parseBoolLike(value.active)) continue;
    const apyBps = validatorApyBps(state, parseBigIntLike(value.commissionBps), currentIndexes.stakeRewardRate);
    if (apyBps > bestBps) bestBps = apyBps;
  }

  return bestBps > 0n ? formatBpsAsPercent(bestBps) : null;
};

export const getStratoStakingInfo = async (
  accessToken: string,
  userAddress?: string,
  fresh = false
): Promise<StratoStakingInfo> => {
  const contractState = await getContractState(accessToken, fresh);
  if (!contractState) return emptyInfo();

  return contractState.version === "v2"
    ? getV2StakingInfo(accessToken, contractState.state, userAddress, fresh)
    : getV1StakingInfo(accessToken, contractState.state, userAddress);
};

// v1: operator-keyed records, rewards projected from the funded schedule. The contract
// has no validator-set, liveness or proposer-fee state, so those read as unset.
const getV1StakingInfo = async (
  accessToken: string,
  state: Record<string, any>,
  userAddress?: string
): Promise<StratoStakingInfo> => {
  const tokenAddress = normalizeAddress(state.stratoToken) || stratoTokenAddress();
  const currentIndexes = projectedRewardIndexes(state);

  const [
    tokenInfo,
    walletBalance,
    operatorRows,
    userDelegatedStake,
    userPendingRewards,
    userRewardPaid,
    unbondingRequests,
    validatorProfiles,
    lifetimeClaimedRewards,
    stratoPriceWad,
  ] = await Promise.all([
    getTokenInfo(accessToken, tokenAddress),
    getTokenBalance(accessToken, tokenAddress, userAddress),
    getOperatorRows(accessToken),
    getUserMap(accessToken, "delegatedStake", userAddress),
    getUserMap(accessToken, "pendingDelegatorRewards", userAddress),
    getUserMap(accessToken, "userRewardPerStakePaid", userAddress),
    getUnbondingRequests(accessToken, userAddress),
    getValidatorProfiles(accessToken, "v1"),
    getLifetimeClaimedRewards(accessToken, userAddress),
    getStratoTokenPriceWad(accessToken),
  ] as const);

  let userTotalStake = 0n;
  let claimableRewards = 0n;
  let userWeightedApyBps = 0n;
  let bestActiveApyBps = 0n;
  let isOperator = false;
  let connectedOperatorAddress = "";
  let operatorStatus: StratoOperatorStatus = 0;
  let operatorPendingBaseRewards = 0n;
  let operatorPendingCommission = 0n;
  let operatorPendingSelfBondRewards = 0n;
  let operatorPendingFees = 0n;
  let currentOperatorCommissionBps = 0n;
  const normalizedUserAddress = normalizeAddress(userAddress);

  const validators = operatorRows.map((row): StratoOperatorInfo => {
    const operatorAddress = normalizeAddress(row.key);
    const value = row.value || {};
    const profile = validatorProfiles.get(operatorAddress) || {};
    const commissionBps = parseBigIntLike(value.commissionBps);
    const selfBond = parseBigIntLike(value.selfBond);
    const delegatedStake = parseBigIntLike(value.delegatedStake);
    const totalStake = selfBond + delegatedStake;
    const userStake = userDelegatedStake.get(operatorAddress) || 0n;
    const pendingStored = userPendingRewards.get(operatorAddress) || 0n;
    const paid = userRewardPaid.get(operatorAddress) || 0n;
    const projectedIndex = projectedDelegatorIndex(value, currentIndexes.stakeIndex);
    const projectedReward = userStake > 0n && projectedIndex > paid
      ? (userStake * (projectedIndex - paid)) / WAD
      : 0n;
    const pendingRewards = pendingStored + projectedReward;
    const apyBps = validatorApyBps(state, commissionBps, currentIndexes.stakeRewardRate);
    const operatorRewards = projectedOperatorRewards(value, currentIndexes);
    const recordFees = parseBigIntLike(value.pendingSelfBondFees) + parseBigIntLike(value.pendingFeeCommission);

    // No consensus-set bookkeeping on v1: an operator's `active` flag *is* its set
    // membership, so deriving the status from it keeps the badges honest.
    const active = parseBoolLike(value.active);
    const status: StratoOperatorStatus = active ? 2 : 3;

    if (operatorAddress && operatorAddress === normalizedUserAddress) {
      isOperator = true;
      connectedOperatorAddress = operatorAddress;
      operatorStatus = status;
      operatorPendingBaseRewards = operatorRewards.base;
      operatorPendingCommission = operatorRewards.commission;
      operatorPendingSelfBondRewards = operatorRewards.selfBond;
      operatorPendingFees = recordFees;
      currentOperatorCommissionBps = commissionBps;
      // Self-bond is part of the operator's position; it earns the stake rate with no
      // commission taken.
      userTotalStake += selfBond;
      userWeightedApyBps += selfBond * validatorApyBps(state, 0n, currentIndexes.stakeRewardRate);
    }

    if (active && apyBps > bestActiveApyBps) {
      bestActiveApyBps = apyBps;
    }

    userTotalStake += userStake;
    claimableRewards += pendingRewards;
    userWeightedApyBps += userStake * apyBps;

    return {
      address: operatorAddress,
      active,
      registryActive: parseBoolLike(profile.active),
      operator: operatorAddress,
      name: profileText(profile.name),
      description: profileText(profile.description),
      metadataURI: profileText(profile.metadataURI),
      protocolValidatorId: profileText(profile.protocolValidatorId),
      validatorAddress: normalizeAddress(profile.validatorAddress),
      status,
      isValidator: active,
      eligible: active,
      isWaiter: false,
      requiredStake: "0",
      requiredStakeCountsDelegations: false,
      jailedUntil: "0",
      exitReadyTime: "0",
      blocksProposed: "0",
      missedProposals: "0",
      consecutiveMisses: "0",
      commissionBps: commissionBps.toString(),
      selfBond: selfBond.toString(),
      delegatedStake: delegatedStake.toString(),
      totalStake: totalStake.toString(),
      estimatedApy: formatBpsAsPercent(apyBps),
      expectedApy: formatBpsAsPercent(apyBps),
      userStake: userStake.toString(),
      pendingRewards: pendingRewards.toString(),
      pendingFees: "0",
      operatorPendingRewards: (operatorRewards.base + operatorRewards.selfBond + operatorRewards.commission).toString(),
      operatorPendingFees: recordFees.toString(),
    };
  });

  // Your actual (stake-weighted) APY once you hold stake; best available
  // across active validators until then.
  const estimatedApy = userTotalStake > 0n
    ? formatBpsAsPercent(userWeightedApyBps / userTotalStake)
    : bestActiveApyBps > 0n
      ? formatBpsAsPercent(bestActiveApyBps)
      : "-";

  return {
    configured: true,
    deployed: true,
    contractVersion: "v1",
    validatorSetDeployed: false,
    stakingAddress: stakingAddress(),
    validatorRegistryAddress: validatorRegistryAddress(),
    stratoTokenAddress: tokenAddress,
    usdstTokenAddress: "",
    ...tokenInfo,
    walletBalance,
    totalUserStake: String(state.totalUserStake || "0"),
    totalSelfBond: String(state.totalSelfBond || "0"),
    totalUnbonding: String(state.totalUnbonding || "0"),
    totalRewardableStake: String(state.totalRewardableStake || "0"),
    totalRewardableStakeUsd: stratoPriceWad > 0n
      ? ((parseBigIntLike(state.totalRewardableStake) * stratoPriceWad) / WAD).toString()
      : "0",
    activeValidatorCount: String(state.activeOperatorCount || "0"),
    rewardReserve: currentIndexes.rewardReserve.toString(),
    rewardPeriodAmount: String(state.rewardPeriodAmount || "0"),
    scheduledRewardRemaining: currentIndexes.scheduledRewardRemaining.toString(),
    baseRewardBps: String(state.baseRewardBps || "0"),
    maxCommissionBps: String(state.maxCommissionBps || "0"),
    maxBatchSize: String(state.maxBatchSize || "0"),
    unbondingSeconds: String(state.unbondingSeconds || "0"),
    periodStart: String(state.periodStart || "0"),
    periodFinish: String(state.periodFinish || "0"),
    rewardPeriodName: String(state.rewardPeriodName || ""),
    rewardPeriodDescription: String(state.rewardPeriodDescription || ""),
    baseRewardRate: currentIndexes.baseRewardRate.toString(),
    stakeRewardRate: currentIndexes.stakeRewardRate.toString(),
    estimatedApy,
    expectedApy: estimatedApy,
    minStake: "0",
    minSelfBond: "0",
    selfBondGraceUntil: "0",
    selfBondRuleActive: false,
    proposerFeeBps: "0",
    maxConsecutiveMisses: "0",
    jailCooldown: "0",
    maxActiveValidators: "0",
    hardCapActiveValidators: "0",
    evictionMarginBps: "0",
    maxSetMutationsPerBlock: "0",
    exitNoticeSeconds: "0",
    unkickCooldown: "0",
    maxOperatorStakeBps: "0",
    // v1 has no permissionless join at all, so "paused" is the honest reading.
    joinsPaused: true,
    joinsOpenFromBlock: "0",
    governanceSyncEnabled: false,
    // No separate set counter on v1; every active operator is in the consensus set,
    // which is exactly what activeOperatorCount counts.
    validatorCount: String(state.activeOperatorCount || "0"),
    trackedUsdst: "0",
    unattributedFees: "0",
    totalFeesCredited: "0",
    totalRewardsCredited: "0",
    userTotalStake: userTotalStake.toString(),
    userTotalStakeUsd: stratoPriceWad > 0n ? ((userTotalStake * stratoPriceWad) / WAD).toString() : "0",
    claimableRewards: claimableRewards.toString(),
    claimableFees: "0",
    totalEarned: (
      lifetimeClaimedRewards +
      claimableRewards +
      operatorPendingBaseRewards +
      operatorPendingCommission +
      operatorPendingSelfBondRewards
    ).toString(),
    isOperator,
    operatedValidators: isOperator ? [connectedOperatorAddress] : [],
    operatorAddress: connectedOperatorAddress,
    operatorStatus,
    operatorClaimableRewards: (operatorPendingBaseRewards + operatorPendingCommission + operatorPendingSelfBondRewards).toString(),
    operatorClaimableFees: operatorPendingFees.toString(),
    operatorPendingBaseRewards: operatorPendingBaseRewards.toString(),
    operatorPendingCommission: operatorPendingCommission.toString(),
    operatorPendingSelfBondRewards: operatorPendingSelfBondRewards.toString(),
    currentOperatorCommissionBps: currentOperatorCommissionBps.toString(),
    validators,
    unbondingRequests,
  };
};

// v2: validator-keyed records from one bloc snapshot. Per-user checkpoints come from the
// same snapshot as the indexes they are measured against, so a claim can never show as
// still pending because Cirrus lagged on one side. Income is pushed per block (block
// rewards, proposer fees), so nothing is projected over time; the frozen schedule indexes
// are not projected either (records on helium are already level with them, and any
// remainder is pendingBaseRewards).
const getV2StakingInfo = async (
  accessToken: string,
  state: Record<string, any>,
  userAddress?: string,
  fresh = false
): Promise<StratoStakingInfo> => {
  const tokenAddress = normalizeAddress(state.stratoToken) || stratoTokenAddress();
  const user = normalizeAddress(userAddress);

  const [
    tokenInfo,
    walletBalance,
    validatorProfiles,
    lifetimeClaimedRewards,
    stratoPriceWad,
    yields,
    governanceState,
  ] = await Promise.all([
    getTokenInfo(accessToken, tokenAddress),
    getTokenBalance(accessToken, tokenAddress, user),
    getValidatorProfiles(accessToken, "v2"),
    getLifetimeClaimedRewards(accessToken, user),
    getStratoTokenPriceWad(accessToken),
    getRealizedYields(accessToken, state),
    getLinkedGovernanceState(accessToken, state, fresh),
  ] as const);

  const now = BigInt(Math.floor(Date.now() / 1000));
  const userStakes = userRow(state.delegatedStake, user);
  const userPendingRewards = userRow(state.pendingDelegatorRewards, user);
  const userRewardPaid = userRow(state.userRewardPerStakePaid, user);
  const userPendingFees = userRow(state.pendingDelegatorFees, user);
  const userFeePaid = userRow(state.userFeePerStakePaid, user);
  const blocksProposedMap = addressKeyed(state.blocksProposed);
  const missedProposalsMap = addressKeyed(state.missedProposals);
  const consecutiveMissesMap = addressKeyed(state.consecutiveMisses);

  let userTotalStake = 0n;
  let claimableRewards = 0n;
  let claimableFees = 0n;
  let userWeightedApyBps = 0n;
  let userWeightedExpectedBps = 0n;
  let activeValidatorCount = 0n;
  let operatorClaimableTotal = 0n;
  const operated: Array<{ record: V2ValidatorRecord; rewards: bigint; fees: bigint }> = [];

  const records = v2ValidatorRecords(state, pinnedOutOf(governanceState));
  const expectedBasis = expectedYieldBasis(state, records, publishedProposerWeights(governanceState));
  const validators = records.map((record): StratoOperatorInfo => {
    const { validator, value } = record;
    const profile = validatorProfiles.get(validator) || {};
    const userStake = parseBigIntLike(userStakes.get(validator));

    const rewardIndex = parseBigIntLike(value.delegatorRewardPerStakeStored);
    const rewardPaid = parseBigIntLike(userRewardPaid.get(validator));
    const pendingRewards = parseBigIntLike(userPendingRewards.get(validator))
      + (userStake > 0n && rewardIndex > rewardPaid ? (userStake * (rewardIndex - rewardPaid)) / WAD : 0n);

    const feeIndex = parseBigIntLike(value.feePerStakeStored);
    const feePaid = parseBigIntLike(userFeePaid.get(validator));
    const pendingFees = parseBigIntLike(userPendingFees.get(validator))
      + (userStake > 0n && feeIndex > feePaid ? (userStake * (feeIndex - feePaid)) / WAD : 0n);

    // claimOperatorRewards pays self-bond share + commission, after folding any retired
    // schedule remainder (pendingBaseRewards) into the self-bond share.
    const operatorPendingRewards = parseBigIntLike(value.pendingSelfBondRewards)
      + parseBigIntLike(value.pendingCommission)
      + parseBigIntLike(value.pendingBaseRewards);
    const operatorPendingFees = parseBigIntLike(value.pendingSelfBondFees) + parseBigIntLike(value.pendingFeeCommission);

    const commissionBps = effectiveCommissionBps(state, record.commissionBps);
    const apyBps = realizedApyBps(yields?.get(validator), commissionBps);
    const expectedBps = expectedApyBps(expectedBasis, record, commissionBps);

    if (user && record.operator === user) {
      operated.push({ record, rewards: operatorPendingRewards, fees: operatorPendingFees });
      operatorClaimableTotal += operatorPendingRewards;
      // Self-bond is part of the operator's position; _creditRewards pays it the per-stake
      // rate with no commission taken.
      userTotalStake += record.selfBond;
      userWeightedApyBps += record.selfBond * realizedApyBps(yields?.get(validator), 0n);
      userWeightedExpectedBps += record.selfBond * expectedApyBps(expectedBasis, record, 0n);
    }
    if (record.active) activeValidatorCount += 1n;

    userTotalStake += userStake;
    claimableRewards += pendingRewards;
    claimableFees += pendingFees;
    userWeightedApyBps += userStake * apyBps;
    userWeightedExpectedBps += userStake * expectedBps;

    return {
      address: validator,
      active: record.active,
      registryActive: parseBoolLike(profile.active),
      operator: record.operator,
      name: profileText(profile.name),
      description: profileText(profile.description),
      metadataURI: profileText(profile.metadataURI),
      protocolValidatorId: profileText(profile.protocolValidatorId),
      validatorAddress: validator,
      status: record.status,
      isValidator: record.isValidator,
      eligible: record.eligible,
      isWaiter: record.isWaiter,
      requiredStake: record.requiredStake.toString(),
      requiredStakeCountsDelegations: record.requiredStakeCountsDelegations,
      jailedUntil: record.jailedUntil.toString(),
      exitReadyTime: record.exitReadyTime.toString(),
      blocksProposed: uintString(blocksProposedMap.get(validator)),
      missedProposals: uintString(missedProposalsMap.get(validator)),
      consecutiveMisses: uintString(consecutiveMissesMap.get(validator)),
      commissionBps: record.commissionBps.toString(),
      selfBond: record.selfBond.toString(),
      delegatedStake: record.delegatedStake.toString(),
      totalStake: record.totalStake.toString(),
      // "-" while the week's history is unavailable; "0.00" when it was read and paid nothing.
      estimatedApy: yields ? formatBpsAsPercent(apyBps) : "-",
      expectedApy: formatBpsAsPercent(expectedBps),
      userStake: userStake.toString(),
      pendingRewards: pendingRewards.toString(),
      pendingFees: pendingFees.toString(),
      operatorPendingRewards: operatorPendingRewards.toString(),
      operatorPendingFees: operatorPendingFees.toString(),
    };
  });

  // Your actual (stake-weighted) APYs once you hold stake; the network's until then.
  const estimatedApy = !yields
    ? "-"
    : apyOrDash(userTotalStake > 0n ? userWeightedApyBps / userTotalStake : networkApyBps(records, yields));
  const expectedApy = apyOrDash(
    userTotalStake > 0n ? userWeightedExpectedBps / userTotalStake : networkExpectedApyBps(expectedBasis, records)
  );

  const primary = operated[0];
  const totalRewardableStake = parseBigIntLike(state.totalRewardableStake);

  return {
    configured: true,
    deployed: true,
    contractVersion: "v2",
    validatorSetDeployed: true,
    stakingAddress: stakingAddress(),
    validatorRegistryAddress: validatorRegistryAddress(),
    stratoTokenAddress: tokenAddress,
    usdstTokenAddress: normalizeAddress(state.usdstToken),
    ...tokenInfo,
    walletBalance,
    totalUserStake: uintString(state.totalUserStake),
    totalSelfBond: uintString(state.totalSelfBond),
    totalUnbonding: uintString(state.totalUnbonding),
    totalRewardableStake: totalRewardableStake.toString(),
    totalRewardableStakeUsd: stratoPriceWad > 0n ? ((totalRewardableStake * stratoPriceWad) / WAD).toString() : "0",
    activeValidatorCount: activeValidatorCount.toString(),
    rewardReserve: "0",
    rewardPeriodAmount: "0",
    scheduledRewardRemaining: "0",
    baseRewardBps: "0",
    maxCommissionBps: uintString(state.maxCommissionBps),
    maxBatchSize: uintString(state.maxBatchSize),
    unbondingSeconds: uintString(state.unbondingSeconds),
    periodStart: "0",
    periodFinish: "0",
    rewardPeriodName: "",
    rewardPeriodDescription: "",
    baseRewardRate: "0",
    stakeRewardRate: "0",
    estimatedApy,
    expectedApy,
    minStake: uintString(state.minStake),
    minSelfBond: selfBondMinimumOf(state).toString(),
    selfBondGraceUntil: uintString(state.selfBondGraceUntil),
    selfBondRuleActive: isSelfBondRuleActive(state, now),
    proposerFeeBps: uintString(state.proposerFeeBps),
    maxConsecutiveMisses: uintString(state.maxConsecutiveMisses),
    jailCooldown: uintString(state.jailCooldown),
    maxActiveValidators: uintString(state.maxActiveValidators),
    hardCapActiveValidators: uintString(state.hardCapActiveValidators),
    evictionMarginBps: uintString(state.evictionMarginBps),
    maxSetMutationsPerBlock: uintString(state.maxSetMutationsPerBlock),
    exitNoticeSeconds: uintString(state.exitNoticeSeconds),
    unkickCooldown: uintString(state.unkickCooldown),
    maxOperatorStakeBps: uintString(state.maxOperatorStakeBps),
    joinsPaused: !isJoinsOpen(state),
    joinsOpenFromBlock: uintString(state.joinsOpenFromBlock),
    governanceSyncEnabled: parseBoolLike(state.governanceSyncEnabled),
    validatorCount: uintString(state.validatorCount),
    trackedUsdst: uintString(state.trackedUsdst),
    unattributedFees: uintString(state.unattributedFees),
    totalFeesCredited: uintString(state.totalFeesCredited),
    totalRewardsCredited: uintString(state.totalRewardsCredited),
    totalEmitted: uintString(state.totalEmitted),
    userTotalStake: userTotalStake.toString(),
    userTotalStakeUsd: stratoPriceWad > 0n ? ((userTotalStake * stratoPriceWad) / WAD).toString() : "0",
    claimableRewards: claimableRewards.toString(),
    claimableFees: claimableFees.toString(),
    totalEarned: (lifetimeClaimedRewards + claimableRewards + operatorClaimableTotal).toString(),
    isOperator: operated.length > 0,
    operatedValidators: operated.map(({ record }) => record.validator),
    operatorAddress: primary?.record.validator || "",
    operatorStatus: primary?.record.status || 0,
    operatorClaimableRewards: (primary?.rewards || 0n).toString(),
    operatorClaimableFees: (primary?.fees || 0n).toString(),
    operatorPendingBaseRewards: "0",
    operatorPendingCommission: uintString(primary?.record.value.pendingCommission),
    // The retired schedule's remainder settles into the self-bond share, so it is
    // reported there and the parts still add up to operatorClaimableRewards.
    operatorPendingSelfBondRewards: primary
      ? (parseBigIntLike(primary.record.value.pendingSelfBondRewards) + parseBigIntLike(primary.record.value.pendingBaseRewards)).toString()
      : "0",
    currentOperatorCommissionBps: (primary?.record.commissionBps || 0n).toString(),
    validators,
    unbondingRequests: v2UnbondingRequests(state, user),
  };
};

// ---- transactions ----

const buildAndPost = async (
  accessToken: string,
  userAddress: string,
  txs: FunctionInput | FunctionInput[]
): Promise<{ status: string; hash: string }> => {
  const builtTx = await buildFunctionTx(txs, userAddress, accessToken);
  const result = await postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, builtTx)
  );
  if (result.status !== "unsigned") invalidateBlocStateCache();
  return result;
};

const stakingCall = (method: string, args: Record<string, unknown> = {}): FunctionInput => ({
  contractName: extractContractName(StratoStaking),
  contractAddress: requireStakingAddress(),
  method,
  args,
});

const registryCall = (method: string, args: Record<string, unknown> = {}): FunctionInput => ({
  contractName: extractContractName(ValidatorRegistry),
  contractAddress: requireValidatorRegistryAddress(),
  method,
  args,
});

const requireValidatorArg = (validator: unknown): string => {
  const address = normalizeAddress(validator);
  if (!isNormalizedAddress(address)) throw badRequest("validator is required");
  return address;
};

const batchSizeFromValue = (value: unknown): number => {
  const parsed = parseBigIntLike(value);
  if (parsed <= 0n) return 1;
  return Number(parsed > BigInt(Number.MAX_SAFE_INTEGER) ? BigInt(Number.MAX_SAFE_INTEGER) : parsed);
};

const batchSizeFromInfo = (info: StratoStakingInfo): number => batchSizeFromValue(info.maxBatchSize);

const getMaxBatchSize = async (accessToken: string): Promise<number> => {
  const contractState = await getContractState(accessToken);
  return batchSizeFromValue(contractState?.state?.maxBatchSize);
};

const assertWithinMaxBatchSize = (count: number, maxBatchSize: number, label: string): void => {
  if (count > maxBatchSize) {
    throw badRequest(`${label} exceeds max batch size of ${maxBatchSize}`);
  }
};

const chunkByMaxBatchSize = <T>(items: T[], maxBatchSize: number): T[][] => {
  const chunks: T[][] = [];
  for (let i = 0; i < items.length; i += maxBatchSize) {
    chunks.push(items.slice(i, i + maxBatchSize));
  }
  return chunks;
};

const normalizeDelegations = (delegations: StakeDelegationInput[]): StakeDelegationInput[] => {
  const normalized = delegations
    .map((delegation) => ({
      validator: normalizeAddress(delegation.validator),
      amount: String(delegation.amount || "0"),
    }))
    .filter((delegation) => delegation.validator && parseBigIntLike(delegation.amount) > 0n);

  if (!normalized.length) {
    throw new Error("At least one delegation is required");
  }

  return normalized;
};

// Stake targets are validators on v2 and operators on v1; the call shapes match.
export const stakeStrato = async (
  accessToken: string,
  userAddress: string,
  delegations: StakeDelegationInput[]
): Promise<{ status: string; hash: string }> => {
  const staking = requireStakingAddress();
  const token = requireStratoTokenAddress();
  const version = await requireContractVersion(accessToken);
  const normalized = normalizeDelegations(delegations);
  const maxBatchSize = await getMaxBatchSize(accessToken);
  assertWithinMaxBatchSize(normalized.length, maxBatchSize, "Delegations");

  const totalAmount = normalized.reduce((sum, delegation) => sum + parseBigIntLike(delegation.amount), 0n);
  const allowance = await getTokenAllowance(accessToken, token, userAddress, staking);

  const targets = normalized.map(({ validator }) => validator);
  const amounts = normalized.map(({ amount }) => amount);
  const stakeTx: FunctionInput = normalized.length === 1
    ? stakingCall("stake", version === "v2"
        ? { validator: targets[0], amount: amounts[0] }
        : { operator: targets[0], amount: amounts[0] })
    : stakingCall("stakeBatch", version === "v2"
        ? { validators: targets, amounts }
        : { stakeOperators: targets, amounts });

  const txs: FunctionInput[] = [];
  if (allowance < totalAmount) {
    txs.push({
      contractName: extractContractName(Token),
      contractAddress: token,
      method: "approve",
      args: {
        spender: staking,
        value: MAX_UINT256.toString(),
      },
    });
  }
  txs.push(stakeTx);

  return await buildAndPost(accessToken, userAddress, txs);
};

export const moveStratoStake = async (
  accessToken: string,
  userAddress: string,
  fromValidator: string,
  toValidator: string,
  amount: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);
  const from = normalizeAddress(fromValidator);
  const to = normalizeAddress(toValidator);

  return await buildAndPost(accessToken, userAddress, stakingCall("moveStake", version === "v2"
    ? { fromValidator: from, toValidator: to, amount }
    : { fromOperator: from, toOperator: to, amount }));
};

export const unstakeStrato = async (
  accessToken: string,
  userAddress: string,
  validator: string,
  amount: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);
  const target = normalizeAddress(validator);

  return await buildAndPost(accessToken, userAddress, stakingCall("unstake", version === "v2"
    ? { validator: target, amount }
    : { operator: target, amount }));
};

// Resolve the records a delegator claim covers: the ones named, or every record with
// something pending, chunked to maxBatchSize.
const resolveClaimTargets = async (
  accessToken: string,
  userAddress: string,
  targets: string[] | undefined,
  claimAll: boolean,
  pending: (validator: StratoOperatorInfo) => string,
  label: string
): Promise<string[][]> => {
  let claimTargets = (targets || []).map(normalizeAddress).filter(Boolean);
  let maxBatchSize = claimTargets.length || 1;

  if (claimAll) {
    const info = await getStratoStakingInfo(accessToken, userAddress);
    maxBatchSize = batchSizeFromInfo(info);
    claimTargets = info.validators
      .filter((validator) => parseBigIntLike(pending(validator)) > 0n)
      .map((validator) => validator.address);
  } else if (claimTargets.length) {
    maxBatchSize = await getMaxBatchSize(accessToken);
    assertWithinMaxBatchSize(claimTargets.length, maxBatchSize, "Claim validators");
  }

  if (!claimTargets.length) {
    throw new Error(`No validators selected for ${label} claim`);
  }

  return chunkByMaxBatchSize(claimTargets, maxBatchSize);
};

export const claimStratoRewards = async (
  accessToken: string,
  userAddress: string,
  validators?: string[],
  claimAll = false
): Promise<{ status: string; hash: string }> => {
  requireStakingAddress();
  const version = await requireContractVersion(accessToken);
  const batches = await resolveClaimTargets(
    accessToken, userAddress, validators, claimAll, (validator) => validator.pendingRewards, "reward");

  return await buildAndPost(accessToken, userAddress, batches.map((batch) =>
    stakingCall("claimRewards", version === "v2" ? { validators: batch } : { claimOperators: batch })));
};

export const claimStratoOperatorRewards = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);

  return await buildAndPost(accessToken, userAddress, version === "v2"
    ? stakingCall("claimOperatorRewards", { validator: requireValidatorArg(validator) })
    : stakingCall("claimOperatorRewards"));
};

// USDST proposer fees have their own claim path, separate from STRATO rewards.
export const claimStratoFeeRewards = async (
  accessToken: string,
  userAddress: string,
  validators?: string[],
  claimAll = false
): Promise<{ status: string; hash: string }> => {
  requireStakingAddress();
  await requireV2(accessToken);
  const batches = await resolveClaimTargets(
    accessToken, userAddress, validators, claimAll, (validator) => validator.pendingFees, "fee");

  return await buildAndPost(accessToken, userAddress, batches.map((batch) =>
    stakingCall("claimFeeRewards", { validators: batch })));
};

export const claimStratoOperatorFeeRewards = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await buildAndPost(accessToken, userAddress,
    stakingCall("claimOperatorFeeRewards", { validator: requireValidatorArg(validator) }));
};

// ---- validator lifecycle (operator / permissionless) ----

// The registry's operator-authorization message: keccak256 over the packed encoding of the
// prefix, uint256 chain id, registry, validator, operator and uint256 nonce, with no
// signed-message prefix (ValidatorRegistry.authorizationDigest); see stakingAuthorization.ts.

export const getStratoAuthorizationDigest = async (
  accessToken: string,
  validator: string,
  operator: string
): Promise<StratoAuthorizationDigest> => {
  const registry = requireValidatorRegistryAddress();
  const validatorAddress = requireValidatorArg(validator);
  const operatorAddress = normalizeAddress(operator);
  if (!isNormalizedAddress(operatorAddress)) throw badRequest("operator is required");
  if (!networkId) throw new Error("Network ID is not configured");
  const chainId = BigInt(networkId);
  await requireV2(accessToken);

  // Read fresh: every register/setOperator spends the nonce, and a digest over a spent
  // nonce can never be accepted. Absent from state = never spent = 0.
  const registryState = await getBlocState(accessToken, extractContractName(ValidatorRegistry), registry, true);
  const nonce = parseBigIntLike(addressKeyed(registryState.authorizationNonce).get(validatorAddress));

  return {
    chainId: chainId.toString(),
    registry,
    validator: validatorAddress,
    operator: operatorAddress,
    nonce: nonce.toString(),
    digest: authorizationDigest(chainId, registry, validatorAddress, operatorAddress, nonce),
  };
};

// One operator runs one validator (validator -> operator is 1:1). The registry does not
// enforce it, so refuse here, reading state fresh, before anything is posted. The validator
// the caller already operates is named by its registry profile when that read succeeds.
const assertOperatesNoOtherValidator = async (accessToken: string, userAddress: string, exceptValidator?: string): Promise<void> => {
  const operated = findOperatedValidator(v2ValidatorRecords(await getStakingBlocState(accessToken, true)), userAddress);
  if (!operated || (exceptValidator && operated.validator === exceptValidator)) return;

  let label = `0x${operated.validator}`;
  try {
    const registryState = await getBlocState(accessToken, extractContractName(ValidatorRegistry), requireValidatorRegistryAddress(), false);
    const name = String(addressKeyed(registryState.operators).get(operated.validator)?.name || "").trim();
    if (name) label = `${name} (0x${operated.validator})`;
  } catch {
    // The address alone is a fine label.
  }
  throw new StratoError(
    `This account already operates validator ${label}. An operator can run one validator; use a different account.`,
    409
  );
};

// List a validator with msg.sender as its operator; joining the consensus set is a
// separate tryActivate. Needs the validator key's consent unless the key itself sends it.
export const registerStratoOperator = async (
  accessToken: string,
  userAddress: string,
  input: RegisterValidatorInput
): Promise<{ status: string; hash: string }> => {
  const validator = requireValidatorArg(input.validator);
  if (input.commissionBps === undefined || input.commissionBps === "") throw badRequest("commissionBps is required");
  await requireV2(accessToken);
  await assertOperatesNoOtherValidator(accessToken, userAddress);

  const signature = splitSignature(input.signature);
  if (!signature && validator !== normalizeAddress(userAddress)) {
    throw badRequest(
      "signature is required: the validator key must sign the operator authorization digest (GET /staking/authorization-digest)"
    );
  }

  try {
    return await buildAndPost(accessToken, userAddress, registryCall("register", {
      validator,
      commissionBps: String(input.commissionBps),
      name: String(input.name || ""),
      description: String(input.description || ""),
      metadataURI: String(input.metadataURI || ""),
      // Ignored by the registry when the validator key is the sender.
      v: signature?.v ?? "0",
      r: signature?.r ?? "0",
      s: signature?.s ?? "0",
    }));
  } catch (error) {
    throw mapRegistryRevert(error);
  }
};

export type SetOperatorInput = {
  validator: string;
  // r || s || v from the validator key over the authorization digest naming the caller.
  signature?: string;
};

export type StratoOperatorChangeResult = {
  status: string;
  hash: string;
  // The record after the change, read fresh from staking; absent for an unsigned
  // (external-wallet) result or when the read-back fails.
  validator?: { address: string; status: StratoOperatorStatus; isValidator: boolean; operator: string };
};

// Hand a listed validator to the caller as its new operator (ValidatorRegistry.setOperator).
// Needs the validator key's consent to the caller unless the key itself sends it. Anyone
// holding a valid signature may submit; the outcome is fixed by the digest, only the timing
// is the submitter's. Staking pays out and unbonds what the outgoing operator owns.
export const setStratoOperator = async (
  accessToken: string,
  userAddress: string,
  input: SetOperatorInput
): Promise<StratoOperatorChangeResult> => {
  const validator = requireValidatorArg(input.validator);
  const newOperator = normalizeAddress(userAddress);
  await requireV2(accessToken);
  // Taking over the validator you already operate is the registry's "same operator" case.
  await assertOperatesNoOtherValidator(accessToken, userAddress, validator);

  const signature = splitSignature(input.signature);
  if (!signature && validator !== newOperator) {
    throw badRequest(
      "signature is required: the validator key must sign the operator authorization digest (GET /staking/authorization-digest)"
    );
  }

  let result: { status: string; hash: string };
  try {
    result = await buildAndPost(accessToken, userAddress, registryCall("setOperator", {
      validator,
      newOperator,
      // Ignored by the registry when the validator key is the sender.
      v: signature?.v ?? "0",
      r: signature?.r ?? "0",
      s: signature?.s ?? "0",
    }));
  } catch (error) {
    throw mapRegistryRevert(error);
  }
  if (result.status === "unsigned") return result;

  // Best effort: tell the caller what the record looks like now. A failed read must not
  // turn a committed transaction into an error.
  try {
    const state = await getStakingBlocState(accessToken, true);
    const record = v2ValidatorRecords(state).find((entry) => entry.validator === validator);
    if (record) {
      return {
        ...result,
        validator: { address: validator, status: record.status, isValidator: record.isValidator, operator: record.operator },
      };
    }
  } catch (error) {
    console.warn(`setOperator read-back failed for ${validator}: ${(error as Error)?.message ?? error}`);
  }
  return result;
};

export const updateStratoOperatorProfile = async (
  accessToken: string,
  userAddress: string,
  input: ValidatorProfileInput
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);
  const profile = {
    name: String(input.name || ""),
    description: String(input.description || ""),
    metadataURI: String(input.metadataURI || ""),
    protocolValidatorId: String(input.protocolValidatorId || ""),
  };

  return await buildAndPost(accessToken, userAddress, version === "v2"
    ? registryCall("updateProfile", { validator: requireValidatorArg(input.validator), ...profile })
    : registryCall("updateProfile", { operator: normalizeAddress(userAddress), ...profile }));
};

// Put an eligible validator into the consensus set.
export const activateStratoOperator = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await buildAndPost(accessToken, userAddress, stakingCall("tryActivate", {
    validator: requireValidatorArg(validator),
  }));
};

// Fill free set slots from the waiters, best first. reconcileSet only considers the
// candidates it is handed (at most maxBatchSize), so the backend does the indexing: the
// same waiters, in the same order (voting weight, then address), as the contract picks from.
export const reconcileStratoValidatorSet = async (
  accessToken: string,
  userAddress: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  const state = await getStakingBlocState(accessToken, true);
  // reconcileSet passes over a waiter that would hold more than maxOperatorStakeBps of the
  // set once seated (_admissibleUnderCap), so those are left out before the batch is cut.
  const records = v2ValidatorRecords(state, await getPinnedOut(accessToken, state, true));
  const capBps = parseBigIntLike(state.maxOperatorStakeBps);
  const consensusWeight = records.reduce((sum, record) => (record.isValidator ? sum + record.totalStake : sum), 0n);
  const candidates = records
    .filter((record) => record.isWaiter
      && (capBps === 0n || record.totalStake * BPS_DIVISOR <= (consensusWeight + record.totalStake) * capBps))
    .sort((a, b) =>
      a.votingWeight !== b.votingWeight
        ? (b.votingWeight > a.votingWeight ? 1 : -1)
        : (a.validator < b.validator ? -1 : 1))
    .slice(0, batchSizeFromValue(state.maxBatchSize))
    .map((record) => record.validator);

  if (!candidates.length) {
    throw badRequest("No eligible validators are waiting to join the set");
  }

  return await buildAndPost(accessToken, userAddress, stakingCall("reconcileSet", { candidates }));
};

export const syncStratoValidator = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await buildAndPost(accessToken, userAddress, stakingCall("syncValidator", {
    validator: requireValidatorArg(validator),
  }));
};

export const requestStratoExit = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await buildAndPost(accessToken, userAddress, stakingCall("requestExit", {
    validator: requireValidatorArg(validator),
  }));
};

export const cancelStratoExit = async (
  accessToken: string,
  userAddress: string,
  validator?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await buildAndPost(accessToken, userAddress, stakingCall("cancelExit", {
    validator: requireValidatorArg(validator),
  }));
};

export const withdrawStratoUnbonded = async (
  accessToken: string,
  userAddress: string,
  requestIds?: string[],
  withdrawAll = false
): Promise<{ status: string; hash: string }> => {
  const staking = requireStakingAddress();
  let ids = (requestIds || []).map((id) => String(id)).filter(Boolean);
  let maxBatchSize = ids.length || 1;

  if (withdrawAll) {
    const info = await getStratoStakingInfo(accessToken, userAddress);
    maxBatchSize = batchSizeFromInfo(info);
    ids = info.unbondingRequests
      .filter((request) => request.ready && !request.claimed)
      .map((request) => request.id);
  } else if (ids.length) {
    maxBatchSize = await getMaxBatchSize(accessToken);
    assertWithinMaxBatchSize(ids.length, maxBatchSize, "Unbonding requests");
  }

  if (!ids.length) {
    throw new Error("No ready unbonding requests selected");
  }

  const batches = chunkByMaxBatchSize(ids, maxBatchSize);
  return await buildAndPost(accessToken, userAddress, batches.map((requestIdsBatch) => ({
    contractName: extractContractName(StratoStaking),
    contractAddress: staking,
    method: "withdrawUnbonded",
    args: {
      requestIds: requestIdsBatch,
    },
  })));
};

// ---- operator stake and commission ----

// v1 operator calls act on msg.sender's own record; v2 names the validator record.
export const setStratoCommission = async (
  accessToken: string,
  userAddress: string,
  validator: string | undefined,
  commissionBps: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);

  return await buildAndPost(accessToken, userAddress, version === "v2"
    ? stakingCall("setCommissionBps", { validator: requireValidatorArg(validator), newCommissionBps: commissionBps })
    : stakingCall("setCommissionBps", { newCommissionBps: commissionBps }));
};

export const setStratoOperatorCommission = async (
  accessToken: string,
  userAddress: string,
  validator: string,
  commissionBps: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);

  return castVoteOnIssue(
    accessToken,
    userAddress,
    requireStakingAddress(),
    version === "v2" ? "setValidatorCommissionBps" : "setOperatorCommissionBps",
    [normalizeAddress(validator), commissionBps]
  );
};

export const selfBondStrato = async (
  accessToken: string,
  userAddress: string,
  validator: string | undefined,
  amount: string
): Promise<{ status: string; hash: string }> => {
  const staking = requireStakingAddress();
  const token = requireStratoTokenAddress();
  const version = await requireContractVersion(accessToken);
  const bondTx = version === "v2"
    ? stakingCall("selfBond", { validator: requireValidatorArg(validator), amount })
    : stakingCall("selfBond", { amount });

  return await buildAndPost(accessToken, userAddress, [
    {
      contractName: extractContractName(Token),
      contractAddress: token,
      method: "approve",
      args: {
        spender: staking,
        value: amount,
      },
    },
    bondTx,
  ]);
};

export const unbondSelfStrato = async (
  accessToken: string,
  userAddress: string,
  validator: string | undefined,
  amount: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);

  return await buildAndPost(accessToken, userAddress, version === "v2"
    ? stakingCall("unbondSelf", { validator: requireValidatorArg(validator), amount })
    : stakingCall("unbondSelf", { amount }));
};

export const depositStratoRewards = async (
  accessToken: string,
  userAddress: string,
  amount: string
): Promise<{ status: string; hash: string }> => {
  const staking = requireStakingAddress();
  const token = requireStratoTokenAddress();
  await requireV1(accessToken, "Reward deposits");

  return await buildAndPost(accessToken, userAddress, [
    {
      contractName: extractContractName(Token),
      contractAddress: token,
      method: "approve",
      args: {
        spender: staking,
        value: amount,
      },
    },
    stakingCall("depositRewards", { amount }),
  ]);
};

// ---- admin (owner votes) ----

// v2 lists validator/operator pairs (addValidator); v1 lists operators (addOperator).
export const addStratoOperator = async (
  accessToken: string,
  userAddress: string,
  input: AddStratoOperatorInput | AddStratoOperatorInput[]
): Promise<{ status: string; hash: string }> => {
  const listings = (Array.isArray(input) ? input : [input]).map((item) => ({
    validator: normalizeAddress(item.validator),
    operator: normalizeAddress(item.operator),
    commissionBps: String(item.commissionBps ?? ""),
    name: String(item.name || ""),
    description: String(item.description || ""),
    metadataURI: String(item.metadataURI || ""),
    protocolValidatorId: String(item.protocolValidatorId || ""),
  }));

  if (!listings.length || listings.some((item) => !item.operator || item.commissionBps === "")) {
    throw badRequest("At least one operator is required");
  }

  const registry = requireValidatorRegistryAddress();
  const version = await requireContractVersion(accessToken);

  if (version === "v2") {
    if (listings.some((item) => !isNormalizedAddress(item.validator))) {
      throw badRequest("validator is required for every listing");
    }
    if (listings.length === 1) {
      const item = listings[0];
      return castVoteOnIssue(accessToken, userAddress, registry, "addValidator", [
        item.validator,
        item.operator,
        item.commissionBps,
        item.name,
        item.description,
        item.metadataURI,
        item.protocolValidatorId,
      ]);
    }
    return castVoteOnIssue(accessToken, userAddress, registry, "addValidators", [
      listings.map(({ validator }) => validator),
      listings.map(({ operator }) => operator),
      listings.map(({ commissionBps }) => commissionBps),
      listings.map(({ name }) => name),
      listings.map(({ description }) => description),
      listings.map(({ metadataURI }) => metadataURI),
      listings.map(({ protocolValidatorId }) => protocolValidatorId),
    ]);
  }

  if (listings.length === 1) {
    const item = listings[0];
    return castVoteOnIssue(accessToken, userAddress, registry, "addOperator", [
      item.operator,
      item.commissionBps,
      item.name,
      item.description,
      item.metadataURI,
      item.protocolValidatorId,
    ]);
  }

  return castVoteOnIssue(accessToken, userAddress, registry, "addOperators", [
    listings.map(({ operator }) => operator),
    listings.map(({ commissionBps }) => commissionBps),
    listings.map(({ name }) => name),
    listings.map(({ description }) => description),
    listings.map(({ metadataURI }) => metadataURI),
    listings.map(({ protocolValidatorId }) => protocolValidatorId),
  ]);
};

export const removeStratoOperator = async (
  accessToken: string,
  userAddress: string,
  validator: string
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);

  return castVoteOnIssue(
    accessToken,
    userAddress,
    requireValidatorRegistryAddress(),
    version === "v2" ? "removeValidator" : "removeOperator",
    [normalizeAddress(validator)]
  );
};

// Hand a validator to a new operator without the validator key's signature (the admins
// vouch for it). Staking pays out and unbonds what the outgoing operator owns.
export const setStratoValidatorOperator = async (
  accessToken: string,
  userAddress: string,
  validator: string,
  operator: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireValidatorRegistryAddress(), "adminSetOperator", [
    requireValidatorArg(validator),
    normalizeAddress(operator),
  ]);
};

// Only the retired operator-keyed V2 registry had setValidatorAddress. The V1 registry never
// had it (a vote would fail on execution), and v2 records are keyed by validator, so there is
// nothing separate to set.
export const setStratoValidatorAddress = async (
  accessToken: string,
  _userAddress: string,
  _operator: string,
  _validatorAddress: string
): Promise<{ status: string; hash: string }> => {
  if ((await requireContractVersion(accessToken)) === "v2") {
    throw badRequest(
      "Validator records are keyed by validator address on this network; use PATCH /staking/admin/operators/operator to change a validator's operator."
    );
  }
  throw badRequest("This network's validator registry has no validator address binding.");
};

export const startStratoRewardSchedule = async (
  accessToken: string,
  userAddress: string,
  rewardAmount: string,
  startTime: string,
  duration: string,
  baseRewardBps: string,
  name: string,
  description: string
): Promise<{ status: string; hash: string }> => {
  await requireV1(accessToken, "Reward schedules");

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "startRewardSchedule", [
    rewardAmount,
    startTime,
    duration,
    baseRewardBps,
    name,
    description,
  ]);
};

export const stopStratoRewardSchedule = async (
  accessToken: string,
  userAddress: string
): Promise<{ status: string; hash: string }> => {
  await requireV1(accessToken, "Reward schedules");

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "stopRewardSchedule", []);
};

// v2 dropped baseRewardBps with the reward schedule.
export const setStratoStakingParams = async (
  accessToken: string,
  userAddress: string,
  args: {
    unbondingSeconds: string;
    baseRewardBps?: string;
    maxCommissionBps: string;
    maxBatchSize: string;
  }
): Promise<{ status: string; hash: string }> => {
  const version = await requireContractVersion(accessToken);
  if (version === "v2") {
    return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setParams", [
      args.unbondingSeconds,
      args.maxCommissionBps,
      args.maxBatchSize,
    ]);
  }

  if (args.baseRewardBps === undefined || args.baseRewardBps === "") {
    throw badRequest("baseRewardBps is required");
  }
  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setParams", [
    args.unbondingSeconds,
    args.baseRewardBps,
    args.maxCommissionBps,
    args.maxBatchSize,
  ]);
};

export const setStratoValidatorParams = async (
  accessToken: string,
  userAddress: string,
  args: {
    minStake: string;
    proposerFeeBps: string;
    maxConsecutiveMisses: string;
    jailCooldown: string;
  }
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setValidatorParams", [
    args.minStake,
    args.proposerFeeBps,
    args.maxConsecutiveMisses,
    args.jailCooldown,
  ]);
};

// End of the self-bond grace period (unix seconds). A time in the past applies the
// self-bond rule immediately and drops under-bonded validators from the set.
export const setStratoSelfBondGrace = async (
  accessToken: string,
  userAddress: string,
  selfBondGraceUntil: string
): Promise<{ status: string; hash: string }> => {
  if (parseBigIntLike(selfBondGraceUntil) <= 0n) throw badRequest("selfBondGraceUntil must be positive");
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setSelfBondGraceUntil", [
    selfBondGraceUntil,
  ]);
};

// The operator's own bond a candidate, or a seat taken under the self-bond rule, needs. A
// higher bar drops such seats that fall short from the set.
export const setStratoSelfBondMinimum = async (
  accessToken: string,
  userAddress: string,
  selfBondMinimum: string
): Promise<{ status: string; hash: string }> => {
  if (parseBigIntLike(selfBondMinimum) <= 0n) throw badRequest("selfBondMinimum must be positive");
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setSelfBondMinimum", [
    selfBondMinimum,
  ]);
};

// The wait before new stake counts toward a validator's vote, in seconds; 0 switches it
// off. A change counts whatever was still waiting under the earlier setting.
export const setStratoStakeDelay = async (
  accessToken: string,
  userAddress: string,
  stakeDelaySeconds: string
): Promise<{ status: string; hash: string }> => {
  if (parseBigIntLike(stakeDelaySeconds) < 0n) throw badRequest("stakeDelaySeconds must not be negative");
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setStakeDelay", [
    stakeDelaySeconds,
  ]);
};

export const setStratoSetParams = async (
  accessToken: string,
  userAddress: string,
  args: {
    maxActiveValidators: string;
    hardCapActiveValidators: string;
    evictionMarginBps: string;
    maxSetMutationsPerBlock: string;
    exitNoticeSeconds: string;
    unkickCooldown: string;
    maxOperatorStakeBps: string;
  }
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setSetParams", [
    args.maxActiveValidators,
    args.hardCapActiveValidators,
    args.evictionMarginBps,
    args.maxSetMutationsPerBlock,
    args.exitNoticeSeconds,
    args.unkickCooldown,
    args.maxOperatorStakeBps,
  ]);
};

export const setStratoGovernance = async (
  accessToken: string,
  userAddress: string,
  governance: string,
  syncEnabled: boolean
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "setGovernance", [
    normalizeAddress(governance) || normalizeAddress(constants.mercataGovernance),
    syncEnabled,
  ]);
};

export const recoverStratoUnattributedFees = async (
  accessToken: string,
  userAddress: string,
  to: string,
  amount: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, requireStakingAddress(), "recoverUnattributedFees", [
    normalizeAddress(to),
    amount,
  ]);
};

// MercataGovernance (0x100): wire the staking contract and bound the validator set.
// Governance grew its staking hooks in the same rollout, so it is gated on v2.
export const setGovernanceStakingContract = async (
  accessToken: string,
  userAddress: string,
  stakingContract?: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, normalizeAddress(constants.mercataGovernance), "setStakingContract", [
    normalizeAddress(stakingContract) || requireStakingAddress(),
  ]);
};

export const setGovernanceHardCap = async (
  accessToken: string,
  userAddress: string,
  hardCap: string
): Promise<{ status: string; hash: string }> => {
  await requireV2(accessToken);

  return await castVoteOnIssue(accessToken, userAddress, normalizeAddress(constants.mercataGovernance), "setHardCapValidators", [
    hardCap,
  ]);
};
