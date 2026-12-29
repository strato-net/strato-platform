import { useCallback, useEffect, useMemo, useState, type ReactNode } from "react";
import { usePageTitle } from "@/hooks/usePageTitle";
import { useNavigate } from "react-router-dom";
import { useTheme } from "next-themes";
import { useAccount } from "wagmi";
import { formatUnits } from "ethers";
import { ArrowDown, ArrowLeft, ArrowUp, ArrowUpDown, CheckCircle2, Clock, Gift, Info, Layers, Loader2, RefreshCw, Search, TrendingUp, Trophy, Wallet, type LucideIcon } from "lucide-react";
import DashboardSidebar from "@/components/dashboard/DashboardSidebar";
import DashboardHeader from "@/components/dashboard/DashboardHeader";
import MobileBottomNav from "@/components/dashboard/MobileBottomNav";
import GuestSignInBanner from "@/components/ui/GuestSignInBanner";
import { Alert, AlertDescription } from "@/components/ui/alert";
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent, AlertDialogDescription,
  AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip";
import { api } from "@/lib/axios";
import STRATOICON from "@/assets/icon.png";
import STRATOICONDARK from "@/assets/dark-theme-strato-compressed-logo.png";
import { useUser } from "@/context/UserContext";
import { useTokenContext } from "@/context/TokenContext";
import { useEarnContext } from "@/context/EarnContext";
import EarnApyTooltip from "@/components/earn/EarnApyTooltip";
import { EarnApyInfo } from "@/utils/earnUtils";
import { useToast } from "@/hooks/use-toast";
import { STAKING_STAKE_CALLS, STAKING_ACTION_CALLS } from "@/lib/constants";
import { feeShortfall } from "@/utils/feeUtils";
import { computeMaxTransferable } from "@/utils/transferValidation";
import { safeParseUnits, truncateAddress, truncateDecimals } from "@/utils/numberUtils";
import ValidatorStatusBadge, { type ValidatorLifecycle } from "@/components/staking/ValidatorStatusBadge";
import { CopyableText } from "@/components/staking/AuthorizationInstructions";
import BecomeValidatorCard, { type ChangeOperatorInput, type RegisterValidatorInput } from "@/components/staking/BecomeValidatorCard";
import { withHexPrefix } from "@/components/staking/authorization";

type StakingValidator = ValidatorLifecycle & {
  address: string;
  operator: string;
  name: string;
  description: string;
  protocolValidatorId: string;
  validatorAddress: string;
  active: boolean;
  isValidator: boolean;
  eligible: boolean;
  blocksProposed: string;
  missedProposals: string;
  consecutiveMisses: string;
  commissionBps: string;
  selfBond: string;
  delegatedStake: string;
  totalStake: string;
  // V2: the stake this validator's seat is held to, and whether delegated stake counts toward
  // it (only a seat from before the self-bond rule, until its grace ends).
  requiredStake?: string;
  requiredStakeCountsDelegations?: boolean;
  // V2: realized over the trailing 7 days on the stake the validator had when each reward was
  // earned, net of commission. V1: the reward schedule's rate.
  estimatedApy: string;
  // V2: projected from current stake, proposer weight and emission ("0.00" outside the set).
  // V1 and older backends: absent or equal to estimatedApy, and not shown.
  expectedApy?: string;
  userStake: string;
  pendingRewards: string;
  pendingFees: string;
  metadataURI?: string;
  // V2 only: what this validator's operator can claim for it (STRATO rewards, USDST fees).
  operatorPendingRewards?: string;
  operatorPendingFees?: string;
};

type UnbondingRequest = {
  id: string;
  amount: string;
  releaseTime: string;
  claimed: boolean;
  ready: boolean;
};

type StakingActionMode = "stake" | "claim" | "unstake" | "move";

// Move stake is temporarily hidden from the UI; the modal flow and backend
// endpoint remain intact so it can be re-enabled by flipping this flag.
const SHOW_MOVE_BUTTON = false;

type ValidatorSortKey = "blocks" | "uptime" | "totalStake" | "userStake" | "rewards" | "apy" | "expectedApy" | "commission";
type ProcessingAction =
  | "stake" | "claim" | "unstake" | "move" | "withdraw" | "operator-claim" | "commission" | "bond" | "self-unbond"
  | "claim-fees" | "operator-claim-fees" | "register" | "operator" | "activate" | "exit" | "cancel-exit" | "profile";

type StakingInfo = {
  configured: boolean;
  deployed: boolean;
  // False until the validator-set / proposer-fee staking upgrade is deployed on this
  // network: validator addresses, set membership and liveness counters do not exist
  // on chain yet, so the features built on them stay hidden rather than showing zeros.
  validatorSetDeployed: boolean;
  // "v2" = validator-keyed contract: rows keyed by validator address, block rewards and proposer
  // fees only. "v1" = operator-keyed contract with a funded reward schedule. Absent on older backends.
  contractVersion?: "v1" | "v2";
  // V2: minStake phases in as a self-bond requirement at this unix time ("0" = not scheduled);
  // until then delegated stake still counts toward eligibility.
  selfBondGraceUntil?: string;
  selfBondRuleActive?: boolean;
  totalRewardsCredited?: string;
  totalEmitted?: string;
  // V2: validator addresses the connected account operates.
  operatedValidators?: string[];
  stakingAddress: string;
  validatorRegistryAddress: string;
  stratoTokenAddress: string;
  tokenName: string;
  tokenSymbol: string;
  tokenDecimals: string;
  walletBalance: string;
  totalUserStake: string;
  totalSelfBond: string;
  totalUnbonding: string;
  totalRewardableStake: string;
  activeValidatorCount: string;
  // Reward schedule fields below are V1 only ("0"/"" on V2).
  rewardReserve: string;
  baseRewardBps: string;
  maxCommissionBps: string;
  maxBatchSize: string;
  unbondingSeconds: string;
  periodStart: string;
  periodFinish: string;
  rewardPeriodName: string;
  rewardPeriodDescription: string;
  // The user's stake-weighted APYs once they hold stake, the network's until then.
  estimatedApy: string;
  expectedApy?: string;
  minStake: string;
  // V2: the operator's own bond a new seat needs (StratoStaking selfBondMinimum, 10,000 until set).
  minSelfBond: string;
  proposerFeeBps: string;
  joinsPaused: boolean;
  validatorCount: string;
  maxActiveValidators: string;
  hardCapActiveValidators: string;
  exitNoticeSeconds: string;
  userTotalStake: string;
  claimableRewards: string;
  claimableFees: string;
  totalEarned: string;
  isOperator: boolean;
  operatorAddress: string;
  operatorStatus: 0 | 1 | 2 | 3;
  operatorClaimableRewards: string;
  operatorClaimableFees: string;
  operatorPendingBaseRewards: string;
  operatorPendingCommission: string;
  operatorPendingSelfBondRewards: string;
  currentOperatorCommissionBps: string;
  validators: StakingValidator[];
  unbondingRequests: UnbondingRequest[];
};

const formatToken = (value: string | bigint | undefined, decimals: number, maxFractionDigits = 4): string => {
  try {
    // Truncate (never round) so displayed amounts match the portfolio's formatBalance convention.
    const [whole, fraction] = truncateDecimals(formatUnits(value || "0", decimals), maxFractionDigits).split(".");
    const grouped = whole.replace(/\B(?=(\d{3})+(?!\d))/g, ",");
    return fraction ? `${grouped}.${fraction}` : grouped;
  } catch {
    return "0";
  }
};

const formatAmountInput = (value: bigint, decimals: number): string => {
  const [whole, fraction = ""] = formatUnits(value, decimals).split(".");
  const trimmedFraction = fraction.replace(/0+$/, "");
  return trimmedFraction ? `${whole}.${trimmedFraction}` : whole;
};

const formatPercentFromBps = (value: string | undefined): string => {
  const bps = Number(value || "0");
  if (!Number.isFinite(bps)) return "0.00%";
  return `${(bps / 100).toFixed(2)}%`;
};

const parsePercentToBps = (value: string): bigint | null => {
  const raw = value.trim();
  if (!raw || !/^\d+(\.\d{0,2})?$/.test(raw)) return null;

  const [whole, fraction = ""] = raw.split(".");
  return BigInt(whole) * 100n + BigInt((fraction + "00").slice(0, 2));
};

const recordFromUnknown = (value: unknown): Record<string, unknown> | null =>
  value && typeof value === "object" ? value as Record<string, unknown> : null;

const readableErrorMessage = (value: unknown): string | null => {
  if (typeof value === "string") return value || null;
  if (typeof value === "number" || typeof value === "boolean") return String(value);

  const record = recordFromUnknown(value);
  if (!record) return null;

  return readableErrorMessage(record.message) || readableErrorMessage(record.error);
};

const stakingActionErrorMessage = (error: unknown): string => {
  const failure = recordFromUnknown(error);
  const response = recordFromUnknown(failure?.response);
  const data = recordFromUnknown(response?.data);

  return readableErrorMessage(data?.error)
    || readableErrorMessage(data?.message)
    || readableErrorMessage(error)
    || "Please try again.";
};

const formatDuration = (seconds: string | undefined): string => {
  const raw = Number(seconds || "0");
  if (!Number.isFinite(raw) || raw <= 0) return "0 days";
  const days = raw / 86400;
  if (days >= 1) return `${days.toFixed(days >= 10 ? 0 : 1)} days`;
  const hours = raw / 3600;
  return `${hours.toFixed(hours >= 10 ? 0 : 1)} hours`;
};

const formatReleaseTime = (releaseTime: string): string => {
  const ts = Number(releaseTime || "0");
  if (!Number.isFinite(ts) || ts <= 0) return "-";
  return new Date(ts * 1000).toLocaleString();
};

const formatRewardPeriodStatus = (startTime: string | undefined, finishTime: string | undefined): string => {
  const start = Number(startTime || "0");
  const finish = Number(finishTime || "0");
  const now = Date.now() / 1000;

  if (!Number.isFinite(finish) || finish <= 0) return "No period scheduled";
  if (Number.isFinite(start) && now < start) return `Starts ${formatReleaseTime(startTime || "0")}`;
  if (now < finish) return `Active until ${formatReleaseTime(finishTime || "0")}`;
  return `Ended ${formatReleaseTime(finishTime || "0")}`;
};

// "24 hours" / "7 days" from a seconds string, for the exit confirmation.
const formatNotice = (seconds: string): string => {
  const n = Number(seconds || "0");
  if (!Number.isFinite(n) || n <= 0) return "the notice period";
  if (n >= 86400) { const d = Math.round(n / 86400); return `${d} day${d === 1 ? "" : "s"}`; }
  if (n >= 3600) { const h = Math.round(n / 3600); return `${h} hour${h === 1 ? "" : "s"}`; }
  const m = Math.max(1, Math.round(n / 60)); return `${m} minute${m === 1 ? "" : "s"}`;
};

const DEEP_LINK_STORAGE_KEY = "staking.deepLink";

// strato-authorize-operator links to this page with validator/operator/signature/nonce in the URL
// fragment. Read it once: stash it for the login round trip, strip it from the address bar.
const readStakingDeepLink = (): string => {
  const fromHash = window.location.hash.replace(/^#/, "");
  if (fromHash) {
    try { sessionStorage.setItem(DEEP_LINK_STORAGE_KEY, fromHash); } catch { /* storage unavailable */ }
    window.history.replaceState(null, "", window.location.pathname + window.location.search);
    return fromHash;
  }
  try { return sessionStorage.getItem(DEEP_LINK_STORAGE_KEY) || ""; } catch { return ""; }
};

// Share of a validator's proposal slots it actually produced: proposed / (proposed + missed).
const formatUptime = (proposed: string, missed: string): string => {
  const p = Number(proposed || "0");
  const m = Number(missed || "0");
  if (!Number.isFinite(p) || !Number.isFinite(m) || p + m === 0) return "—";
  const pct = (p / (p + m)) * 100;
  return `${pct >= 99.995 ? "100" : pct.toFixed(2)}%`;
};

// V2: the stake a validator's seat is held to. A seat from before the self-bond rule still
// counts delegated stake, until the grace deadline when one is set.
const stakeRequirementText = (minimumLabel: string, countsDelegations: boolean, graceUntil?: string): string => {
  if (!countsDelegations) return `This validator needs ${minimumLabel} of self-bond.`;
  const deadline = Number(graceUntil || "0") > 0 ? ` until ${formatReleaseTime(graceUntil || "0")}, then of self-bond alone` : "";
  return `This validator needs ${minimumLabel} of self-bond plus delegated stake${deadline}.`;
};

const TipLabel = ({ label, tooltip, className }: { label: string; tooltip: string; className?: string }) => (
  <TooltipProvider>
    <Tooltip>
      <TooltipTrigger asChild>
        <span className={`inline-flex items-center gap-1 ${className || ""}`}>
          {label}
          <Info className="h-3 w-3 shrink-0 text-muted-foreground" />
        </span>
      </TooltipTrigger>
      <TooltipContent className="max-w-[16rem]">
        <p>{tooltip}</p>
      </TooltipContent>
    </Tooltip>
  </TooltipProvider>
);

const SortHeader = ({ label, tooltip, active, desc, onSort }: { label: string; tooltip: string; active: boolean; desc: boolean; onSort: () => void }) => (
  <th className="px-4 py-3 text-right text-xs font-medium text-muted-foreground" aria-sort={active ? (desc ? "descending" : "ascending") : "none"}>
    <button type="button" className="inline-flex items-center gap-1 hover:text-foreground" onClick={onSort}>
      <TipLabel label={label} tooltip={tooltip} />
      {active
        ? desc ? <ArrowDown className="h-3.5 w-3.5" /> : <ArrowUp className="h-3.5 w-3.5" />
        : <ArrowUpDown className="h-3.5 w-3.5 opacity-40" />}
    </button>
  </th>
);

const StatCard = ({ label, tooltip, value, icon: Icon }: { label: string; tooltip?: string; value: ReactNode; icon?: LucideIcon }) => (
  <Card>
    <CardContent className="p-4">
      <div className="flex items-center gap-1.5 text-xs text-muted-foreground">
        {Icon && <Icon className="h-3.5 w-3.5 shrink-0" />}
        {tooltip ? <TipLabel label={label} tooltip={tooltip} /> : <span>{label}</span>}
      </div>
      <p className="mt-1 font-semibold">{value}</p>
    </CardContent>
  </Card>
);

// V2 keys every validator by its consensus address (one operator may run several);
// V1 keys validators by their operator.
const validatorKey = (validator: StakingValidator, isV2: boolean): string =>
  isV2 ? validator.address : validator.operator || validator.address;

const sameAddress = (left: string | undefined, right: string | undefined): boolean => {
  const normalized = (left || "").toLowerCase().replace(/^0x/, "");
  return normalized !== "" && normalized === (right || "").toLowerCase().replace(/^0x/, "");
};

type OperatorProfileInput = {
  name: string;
  description: string;
  metadataURI: string;
  protocolValidatorId: string;
};

type OperatorPanelProps = {
  isV2: boolean;
  validator: StakingValidator | undefined;
  claimableRewards: string;
  claimableFees: string;
  rewardBreakdown: string;
  currentCommissionBps: string;
  maxCommissionBps: string;
  walletBalance: string;
  minStake: string;
  decimals: number;
  symbol: string;
  selfBondGraceUntil?: string;
  validatorSetDeployed: boolean;
  canManage: boolean;
  joinsPaused: boolean;
  canCoverActionFee: boolean;
  submitting: boolean;
  // The in-flight action, when it belongs to this panel.
  processing: ProcessingAction | null;
  onClaim: () => Promise<boolean>;
  onClaimFees: () => Promise<boolean>;
  onCommission: (commissionBps: bigint) => Promise<boolean>;
  onSelfBond: (amount: bigint) => Promise<boolean>;
  onSelfUnbond: (amount: bigint) => Promise<boolean>;
  onActivate: () => Promise<boolean>;
  exitNoticeSeconds: string;
  onRequestExit: () => Promise<boolean>;
  onCancelExit: () => Promise<boolean>;
  onUpdateProfile?: (profile: OperatorProfileInput) => Promise<boolean>;
};

// Operator controls for one validator. V1 renders a single panel for the caller's operator
// record; V2 renders one per validator the caller operates, each with its own inputs.
const OperatorPanel = ({
  isV2,
  validator,
  claimableRewards,
  claimableFees,
  rewardBreakdown,
  currentCommissionBps,
  maxCommissionBps,
  walletBalance,
  minStake,
  decimals,
  symbol,
  selfBondGraceUntil,
  validatorSetDeployed,
  canManage,
  joinsPaused,
  canCoverActionFee,
  submitting,
  processing,
  onClaim,
  onClaimFees,
  onCommission,
  onSelfBond,
  onSelfUnbond,
  onActivate,
  exitNoticeSeconds,
  onRequestExit,
  onCancelExit,
  onUpdateProfile,
}: OperatorPanelProps) => {
  const [commissionPercent, setCommissionPercent] = useState("");
  const [selfBondAmount, setSelfBondAmount] = useState("");
  const [selfUnbondAmount, setSelfUnbondAmount] = useState("");
  const [profileDraft, setProfileDraft] = useState<OperatorProfileInput | null>(null);
  const [exitDialogOpen, setExitDialogOpen] = useState(false);

  const active = Boolean(validator?.active);
  const inSet = Boolean(validator?.isValidator);
  const exiting = Number(validator?.exitReadyTime || "0") > 0;
  const canActivate = Boolean(validator?.isWaiter) && !joinsPaused;
  const claimable = BigInt(claimableRewards || "0");
  const fees = BigInt(claimableFees || "0");
  const selfBond = BigInt(validator?.selfBond || "0");
  const wallet = BigInt(walletBalance || "0");
  const commissionBps = parsePercentToBps(commissionPercent);
  const selfBondParsed = safeParseUnits(selfBondAmount, decimals);
  const selfUnbondParsed = safeParseUnits(selfUnbondAmount, decimals);
  const claimReady = canManage && claimable > 0n;
  const commissionReady = canManage && active && commissionBps !== null && commissionBps <= BigInt(maxCommissionBps || "0");
  const selfBondReady = canManage && active && selfBondParsed > 0n && selfBondParsed <= wallet;
  const selfUnbondReady = canManage && selfUnbondParsed > 0n && selfUnbondParsed <= selfBond;
  // V2: the stake this seat is held to (StratoStaking._meetsMinStake). minStake, the new-seat
  // bond, stands in for a backend that does not report it.
  const requiredStake = validator?.requiredStake ?? minStake;
  const countsDelegations = Boolean(validator?.requiredStakeCountsDelegations);
  const heldStake = countsDelegations ? BigInt(validator?.totalStake || "0") : selfBond;
  const belowRequiredStake = heldStake < BigInt(requiredStake || "0");
  const validatorLabel = validator ? validator.name || truncateAddress(validator.address, 8, 6) : "";
  // V2: a seat is only ever taken on self-bond (StratoStaking._meetsMinStake).
  const activationStake = isV2 ? "self-bond" : "total stake";

  const buttonLabel = (action: ProcessingAction, label: string, pendingLabel: string) => (
    processing === action ? (
      <>
        <Loader2 className="mr-2 h-4 w-4 animate-spin" />
        {pendingLabel}
      </>
    ) : label
  );

  const submitClaim = async () => {
    if (!claimReady) return;
    await onClaim();
  };

  const submitCommission = async () => {
    if (!commissionReady || commissionBps === null) return;
    if (await onCommission(commissionBps)) setCommissionPercent("");
  };

  const submitSelfBond = async () => {
    if (!selfBondReady) return;
    if (await onSelfBond(selfBondParsed)) setSelfBondAmount("");
  };

  const submitSelfUnbond = async () => {
    if (!selfUnbondReady) return;
    if (await onSelfUnbond(selfUnbondParsed)) setSelfUnbondAmount("");
  };

  const openProfile = () => {
    if (!validator) return;
    // A forty-zero value is the indexer's rendering of an unset string, never a real profile field.
    const text = (value?: string) => (/^(0x)?0{40}$/i.test((value || "").trim()) ? "" : value || "");
    setProfileDraft({
      name: text(validator.name),
      description: text(validator.description),
      metadataURI: text(validator.metadataURI),
      protocolValidatorId: text(validator.protocolValidatorId),
    });
  };

  const updateProfileField = (field: keyof OperatorProfileInput) => (event: { target: { value: string } }) => {
    const value = event.target.value;
    setProfileDraft((draft) => (draft ? { ...draft, [field]: value } : draft));
  };

  const submitProfile = async () => {
    if (!profileDraft || !onUpdateProfile) return;
    if (await onUpdateProfile(profileDraft)) setProfileDraft(null);
  };

  return (
    <Card>
      <CardContent className="p-5">
        <div className="flex flex-col gap-1 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h2 className="text-lg font-semibold">{isV2 && validator ? `You operate ${validatorLabel}` : "Operator"}</h2>
            <p className="text-sm text-muted-foreground">
              {active
                ? "Claim validator rewards, update commission, or manage self-bond."
                : "Claim accrued validator rewards or unbond existing self-bond."}
            </p>
            {validator && validatorSetDeployed && (
              <p className="mt-1 flex flex-wrap items-center gap-x-1 text-xs text-muted-foreground">
                <span>Validator</span>
                {((isV2 ? validator.address : validator.validatorAddress) || "") ? (
                  <CopyableText
                    value={withHexPrefix((isV2 ? validator.address : validator.validatorAddress) || "")}
                    display={truncateAddress((isV2 ? validator.address : validator.validatorAddress) || "", 8, 6)}
                  />
                ) : <span>not set</span>}
                <span>· {validator.blocksProposed} blocks proposed · {validator.missedProposals} missed</span>
                {inSet || !active ? null : <span>· needs {formatToken(minStake, decimals, 0)} {symbol} {activationStake} to activate</span>}
              </p>
            )}
            {isV2 && validator && (
              <p className={`mt-1 text-xs ${belowRequiredStake ? "text-yellow-600" : "text-muted-foreground"}`}>
                {stakeRequirementText(`${formatToken(requiredStake, decimals, 0)} ${symbol}`, countsDelegations, selfBondGraceUntil)}
                {belowRequiredStake ? ` This validator's ${countsDelegations ? "total stake" : "self-bond"} is ${formatToken(heldStake.toString(), decimals)} ${symbol}.` : ""}
              </p>
            )}
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {validator && <ValidatorStatusBadge validator={validator} />}
            {canActivate && (
              <Button size="sm" onClick={onActivate} disabled={submitting || !canCoverActionFee}>
                {buttonLabel("activate", "Activate", "Activating")}
              </Button>
            )}
            {validatorSetDeployed && inSet && !exiting && (
              <AlertDialog open={exitDialogOpen} onOpenChange={setExitDialogOpen}>
                <Button size="sm" variant="destructive" onClick={() => setExitDialogOpen(true)} disabled={submitting || !canCoverActionFee}>
                  {buttonLabel("exit", "Request exit", "Requesting")}
                </Button>
                <AlertDialogContent>
                  <AlertDialogHeader>
                    <AlertDialogTitle>Request exit for {validator?.name || "this validator"}?</AlertDialogTitle>
                    <AlertDialogDescription>
                      After {formatNotice(exitNoticeSeconds)} this validator leaves the validator set and stops proposing
                      blocks and earning rewards. Its self-bond stays bonded until you unbond it. You can cancel the exit
                      before the notice period ends.
                    </AlertDialogDescription>
                  </AlertDialogHeader>
                  <AlertDialogFooter>
                    <AlertDialogCancel disabled={submitting}>Keep validating</AlertDialogCancel>
                    <AlertDialogAction
                      className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
                      disabled={submitting}
                      onClick={() => { setExitDialogOpen(false); void onRequestExit(); }}
                    >
                      Request exit
                    </AlertDialogAction>
                  </AlertDialogFooter>
                </AlertDialogContent>
              </AlertDialog>
            )}
            {/* After it leaves, a validator stays out until its exit is cancelled. */}
            {validatorSetDeployed && exiting && (
              <Button size="sm" variant="outline" onClick={onCancelExit} disabled={submitting || !canCoverActionFee}>
                {buttonLabel("cancel-exit", inSet ? `Cancel exit (${formatReleaseTime(validator?.exitReadyTime || "0")})` : "Cancel exit", "Cancelling")}
              </Button>
            )}
            {onUpdateProfile && validator && !profileDraft && (
              <Button size="sm" variant="outline" onClick={openProfile} disabled={submitting}>
                Edit
              </Button>
            )}
          </div>
        </div>

        <div className={`mt-4 grid gap-3 ${active || selfBond > 0n ? "lg:grid-cols-2" : "lg:grid-cols-1"}`}>
          <div className="rounded-md bg-muted/30 p-3">
            <p className="text-xs text-muted-foreground">Operator Rewards</p>
            <p className="mt-1 font-semibold">{formatToken(claimableRewards, decimals)} {symbol}</p>
            {rewardBreakdown && (
              <p className="mt-1 text-xs text-muted-foreground">{rewardBreakdown}</p>
            )}
            <Button className="mt-3 w-full" size="sm" onClick={submitClaim} disabled={!claimReady || submitting}>
              {buttonLabel("operator-claim", "Claim", "Claiming")}
            </Button>
            {fees > 0n && (
              <>
                <p className="mt-3 text-xs text-muted-foreground">Fees (USDST)</p>
                <p className="mt-1 font-semibold">{formatToken(claimableFees, 18, 2)} USDST</p>
                <Button className="mt-2 w-full" size="sm" variant="outline" onClick={onClaimFees} disabled={submitting || !canCoverActionFee}>
                  {buttonLabel("operator-claim-fees", "Claim fees", "Claiming")}
                </Button>
              </>
            )}
          </div>

          {(active || selfBond > 0n) && (
            <div className="rounded-md bg-muted/30 p-3">
              <div className="flex items-start justify-between gap-3">
                <div>
                  <p className="text-xs text-muted-foreground">Self-Bond</p>
                  <p className="mt-1 font-semibold">{formatToken(validator?.selfBond, decimals)} {symbol}</p>
                </div>
                {active && (
                  <p className="text-xs text-muted-foreground">Wallet {formatToken(walletBalance, decimals)}</p>
                )}
              </div>
              <div className="mt-3 grid gap-2 sm:grid-cols-2 lg:grid-cols-1 xl:grid-cols-2">
                {active && (
                  <div className="space-y-2">
                    <div className="flex items-center justify-between gap-2">
                      <label className="text-xs font-medium">Add</label>
                      <button
                        type="button"
                        className="text-xs font-medium text-primary disabled:text-muted-foreground"
                        onClick={() => setSelfBondAmount(formatAmountInput(wallet, decimals))}
                        disabled={submitting || wallet <= 0n}
                      >
                        Max
                      </button>
                    </div>
                    <Input
                      value={selfBondAmount}
                      onChange={(event) => setSelfBondAmount(event.target.value)}
                      placeholder={`0 ${symbol}`}
                      inputMode="decimal"
                      disabled={submitting}
                    />
                    <Button className="w-full" size="sm" onClick={submitSelfBond} disabled={!selfBondReady || submitting}>
                      {buttonLabel("bond", "Bond", "Bonding")}
                    </Button>
                  </div>
                )}
                <div className="space-y-2">
                  <div className="flex items-center justify-between gap-2">
                    <label className="text-xs font-medium">Unbond</label>
                    <button
                      type="button"
                      className="text-xs font-medium text-primary disabled:text-muted-foreground"
                      onClick={() => setSelfUnbondAmount(formatAmountInput(selfBond, decimals))}
                      disabled={submitting || selfBond <= 0n}
                    >
                      Max
                    </button>
                  </div>
                  <Input
                    value={selfUnbondAmount}
                    onChange={(event) => setSelfUnbondAmount(event.target.value)}
                    placeholder={`0 ${symbol}`}
                    inputMode="decimal"
                    disabled={submitting || selfBond <= 0n}
                  />
                  <Button className="w-full" variant="outline" size="sm" onClick={submitSelfUnbond} disabled={!selfUnbondReady || submitting}>
                    {buttonLabel("self-unbond", "Unbond", "Unbonding")}
                  </Button>
                </div>
              </div>
            </div>
          )}
        </div>

        {profileDraft && (
          <div className="mt-4 rounded-md bg-muted/30 p-3">
            <p className="text-xs text-muted-foreground">Profile</p>
            <div className="mt-2 grid gap-2 md:grid-cols-2">
              <Input value={profileDraft.name} onChange={updateProfileField("name")} placeholder="Validator name" disabled={submitting} />
              <Input value={profileDraft.description} onChange={updateProfileField("description")} placeholder="Description" disabled={submitting} />
              <Input value={profileDraft.metadataURI} onChange={updateProfileField("metadataURI")} placeholder="Metadata URI (optional)" disabled={submitting} />
              <Input value={profileDraft.protocolValidatorId} onChange={updateProfileField("protocolValidatorId")} placeholder="Protocol validator ID (optional)" disabled={submitting} />
            </div>
            <div className="mt-3 flex gap-2">
              <Button size="sm" onClick={submitProfile} disabled={submitting || !canCoverActionFee}>
                {buttonLabel("profile", "Save profile", "Saving")}
              </Button>
              <Button size="sm" variant="outline" onClick={() => setProfileDraft(null)} disabled={submitting}>
                Cancel
              </Button>
            </div>
            {active && (
              <div className="mt-4 border-t border-border pt-3">
                <div className="flex items-start justify-between gap-3">
                  <div>
                    <p className="text-xs text-muted-foreground">Commission</p>
                    <p className="mt-1 font-semibold">{formatPercentFromBps(currentCommissionBps)}</p>
                  </div>
                  <p className="text-xs text-muted-foreground">Max {formatPercentFromBps(maxCommissionBps)}</p>
                </div>
                <div className="mt-2 flex gap-2 md:max-w-sm">
                  <Input
                    value={commissionPercent}
                    onChange={(event) => setCommissionPercent(event.target.value)}
                    placeholder="New %"
                    inputMode="decimal"
                    disabled={submitting}
                  />
                  <Button size="sm" onClick={submitCommission} disabled={!commissionReady || submitting}>
                    {buttonLabel("commission", "Update", "Updating")}
                  </Button>
                </div>
                <p className="mt-1 text-xs text-muted-foreground">Commission changes are a separate transaction from the profile.</p>
              </div>
            )}
          </div>
        )}
      </CardContent>
    </Card>
  );
};

const EarnStaking = () => {
  const navigate = useNavigate();
  const { isLoggedIn, isAppAuthenticated, userAddress } = useUser();
  const { isConnected } = useAccount();
  const { resolvedTheme } = useTheme();
  const { fetchUsdstBalance, feeQuote } = useTokenContext();
  const { tokenApys } = useEarnContext();
  const { toast } = useToast();
  const [info, setInfo] = useState<StakingInfo | null>(null);
  // Inline error for the validator card's register / operator-change actions (the toast shows it too).
  const [bindingError, setBindingError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [processingAction, setProcessingAction] = useState<ProcessingAction | null>(null);
  const [stakeAmount, setStakeAmount] = useState("");
  const [unstakeAmount, setUnstakeAmount] = useState("");
  const [moveAmount, setMoveAmount] = useState("");
  // Holds a validator key (see validatorKey): the operator on V1, the validator address on V2.
  const [moveTargetOperator, setMoveTargetOperator] = useState("");
  const [validatorSearch, setValidatorSearch] = useState("");
  const [showInactiveValidators, setShowInactiveValidators] = useState(false);
  const [validatorSort, setValidatorSort] = useState<{ key: ValidatorSortKey; desc: boolean }>({ key: "totalStake", desc: true });
  const [showWithdrawnHistory, setShowWithdrawnHistory] = useState(false);
  const [actionMode, setActionMode] = useState<StakingActionMode | null>(null);
  // Validator key of the row the action modal is open for.
  const [actionOperator, setActionOperator] = useState("");
  // Validator key of the operator panel an in-flight action belongs to.
  const [processingTarget, setProcessingTarget] = useState<string | null>(null);

  // Single switch for the validator-keyed staking contract (V2). V1 is operator-keyed with a reward schedule.
  const isV2 = info?.contractVersion === "v2";
  const decimals = Number(info?.tokenDecimals || 18);
  const symbol = info?.tokenSymbol || "STRATO";
  const useExternalWalletSigning = isConnected && !isAppAuthenticated;
  const stakingTxConfig = useExternalWalletSigning ? ({ walletAuth: true } as any) : undefined;

  // `fresh` makes the backend bypass its short bloc-state cache; used right after a transaction.
  const refreshInfo = useCallback(async (fresh = false) => {
    setLoading(true);
    try {
      const endpoint = isLoggedIn ? "/staking/info" : "/staking/info/public";
      const { data } = await api.get<StakingInfo>(endpoint, fresh === true ? { params: { fresh: 1 } } : undefined);
      setInfo(data);
    } finally {
      setLoading(false);
    }
  }, [isLoggedIn]);

  // After a transaction: contract state is read fresh at once; the wallet balance comes from the
  // indexer, which lags the chain by a few seconds, so read again shortly after.
  const refreshAfterAction = useCallback(async () => {
    await refreshInfo(true);
    if (isLoggedIn) fetchUsdstBalance();
    window.setTimeout(() => { refreshInfo(true); }, 4000);
  }, [refreshInfo, isLoggedIn, fetchUsdstBalance]);

  usePageTitle("Stake");

  useEffect(() => {
    window.scrollTo(0, 0);
    refreshInfo();
  }, [refreshInfo]);

  useEffect(() => {
    if (isLoggedIn) fetchUsdstBalance();
  }, [isLoggedIn, fetchUsdstBalance]);

  // Vouchers cover fees first; the rest is charged in the quote's currency.
  const canCoverStakeFee = !!feeQuote && !feeShortfall(feeQuote, STAKING_STAKE_CALLS);
  const canCoverActionFee = !!feeQuote && !feeShortfall(feeQuote, STAKING_ACTION_CALLS);

  // CATA rewards APY for the staking activity, read from the same earn map the
  // portfolio uses so the two screens always show the same combined figure.
  const stakingRewardsApy = useMemo(() => {
    const strato = (info?.stratoTokenAddress || "").toLowerCase().replace(/^0x/, "");
    if (!strato) return 0;
    const entry = tokenApys.find((t) => (t.token || "").toLowerCase().replace(/^0x/, "") === strato);
    const rewards = entry?.apys.find((a) => a.source === "rewards" && a.meta === "staking");
    const parsed = parseFloat(rewards?.apy || "0");
    return Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
  }, [tokenApys, info?.stratoTokenAddress]);

  // Native staking APY plus CATA rewards. Validator commission only applies to
  // the native part; rewards are paid directly by the Rewards contract.
  const combinedApy = (nativeApy: string): string => {
    const native = nativeApy && nativeApy !== "-" ? parseFloat(nativeApy) || 0 : 0;
    const total = native + stakingRewardsApy;
    return total > 0 ? `${total.toFixed(2)}%` : "-";
  };

  // Native / Rewards / Total rows for the shared EarnApyTooltip, matching the
  // breakdown convention used on the portfolio and Earn pages.
  const apyBreakdownInfo = (nativeApy: string): EarnApyInfo | null => {
    const native = nativeApy && nativeApy !== "-" ? parseFloat(nativeApy) || 0 : 0;
    const breakdown = [
      native > 0 ? { label: "Native APY", apy: native.toFixed(2) } : null,
      stakingRewardsApy > 0 ? { label: "Rewards APY", apy: stakingRewardsApy.toFixed(2) } : null,
    ].filter((item): item is { label: string; apy: string } => item !== null);
    if (breakdown.length === 0) return null;
    return { total: native + stakingRewardsApy, source: "staking", breakdown };
  };

  const apyWithBreakdown = (nativeApy: string): ReactNode => (
    <EarnApyTooltip info={apyBreakdownInfo(nativeApy)}>
      <span>{combinedApy(nativeApy)}</span>
    </EarnApyTooltip>
  );

  const actionButtonLabel = (action: ProcessingAction, label: string, pendingLabel: string) => (
    processingAction === action ? (
      <>
        <Loader2 className="mr-2 h-4 w-4 animate-spin" />
        {pendingLabel}
      </>
    ) : label
  );

  const validators = useMemo(
    () => info?.validators || [],
    [info?.validators]
  );

  const walletBalance = useMemo(() => BigInt(info?.walletBalance || "0"), [info?.walletBalance]);
  // V1: the caller's single operator record.
  const operatorValidator = useMemo(
    () => (isV2 ? undefined : validators.find((validator) => validatorKey(validator, false) === info?.operatorAddress)),
    [info?.operatorAddress, isV2, validators]
  );
  // V2: every validator the caller operates.
  const operatedValidators = useMemo(
    () => (isV2
      ? (info?.operatedValidators || [])
        .map((address) => validators.find((validator) => sameAddress(validator.address, address)))
        .filter((validator): validator is StakingValidator => Boolean(validator))
      : info?.isOperator && operatorValidator ? [operatorValidator] : []),
    [info?.operatedValidators, info?.isOperator, isV2, operatorValidator, validators]
  );
  const stakeWithSelfBond = (validator: StakingValidator) =>
    BigInt(validator.userStake || "0") + (operatedValidators.includes(validator) ? BigInt(validator.selfBond || "0") : 0n);
  // A backend that predates the flag still reports the full validator set, so only an
  // explicit false hides these controls.
  const validatorSetDeployed = info?.validatorSetDeployed !== false;

  // Deep link printed by strato-authorize-operator: ?validator=&operator=&signature=&nonce=.
  // The signature only works from the operator account named in it, so a different login gets a
  // notice instead of a prefilled form. The card itself decides between registering a new validator
  // and taking over a listed one. The link carries its parameters in the URL fragment, which never
  // reaches a server (no access-log or returnTo copies); the fragment is stashed in sessionStorage
  // and stripped from the URL on arrival so it survives the login round trip but not history.
  const [deepLinkRaw] = useState<string>(readStakingDeepLink);
  useEffect(() => {
    if (isLoggedIn && deepLinkRaw) {
      try { sessionStorage.removeItem(DEEP_LINK_STORAGE_KEY); } catch { /* storage unavailable */ }
    }
  }, [isLoggedIn, deepLinkRaw]);
  const deepLink = useMemo(() => {
    const params = new URLSearchParams(deepLinkRaw);
    return {
      validator: params.get("validator") || "",
      operator: params.get("operator") || "",
      signature: params.get("signature") || "",
      nonce: params.get("nonce") || "",
    };
  }, [deepLinkRaw]);
  const deepLinkOperatorMismatch = isLoggedIn && !!deepLink.operator && !sameAddress(deepLink.operator, userAddress || undefined);
  const deepLinkProps = isV2 && !deepLinkOperatorMismatch && deepLink.validator
    ? {
      initialValidator: deepLink.validator,
      initialSignature: deepLink.signature || undefined,
      expectedNonce: deepLink.nonce || undefined,
    }
    : {};
  const claimableFees = useMemo(() => BigInt(info?.claimableFees || "0"), [info?.claimableFees]);
  const totalStakeAmount = useMemo(() => safeParseUnits(stakeAmount, decimals), [decimals, stakeAmount]);
  // The stake fee comes out of the STRATO being staked: reserve it from the wallet balance.
  const maxStakeAmount = useMemo(
    () => BigInt(computeMaxTransferable(info?.walletBalance || "0", info?.stratoTokenAddress, STAKING_STAKE_CALLS, feeQuote, () => {})),
    [feeQuote, info?.stratoTokenAddress, info?.walletBalance]
  );
  const apyLabel = isV2 ? "APY (7d)" : "Est. APY";
  // V2 shows a projection beside the realized 7-day figure; V1's schedule rate is already one.
  const showExpectedApy = isV2;
  const expectedApyLabel = "Expected APY";
  const realizedApyTooltip = "Realized over the last 7 days on the stake each validator had when the rewards were earned, net of commission. Active platform rewards add to the displayed rate.";
  const expectedApyTooltip = "Projected from this validator's current stake, the weight consensus currently gives it when choosing block proposers, the current emission rate and its commission. New stake counts toward that weight only after the stake delay and the validator's next sync, so it lowers this figure until then. An estimate: missed proposals, jailing and later stake moves are not accounted for. Active platform rewards add to the displayed rate.";

  const filteredValidators = useMemo(() => {
    const query = validatorSearch.trim().toLowerCase();
    const visibleValidators = showInactiveValidators
      ? validators
      : validators.filter((validator) => validator.active);

    if (!query) return visibleValidators;

    return visibleValidators.filter((validator) => [
      validator.name,
      validator.description,
      validator.protocolValidatorId,
      validator.address,
      validator.validatorAddress,
      validator.operator,
    ].some((value) => (value || "").toLowerCase().includes(query)));
  }, [showInactiveValidators, validatorSearch, validators]);

  const validatorSortValue = (validator: StakingValidator): bigint | number => {
    switch (validatorSort.key) {
      case "blocks": return Number(validator.blocksProposed || "0");
      case "uptime": {
        const proposed = Number(validator.blocksProposed || "0");
        const slots = proposed + Number(validator.missedProposals || "0");
        return slots > 0 ? proposed / slots : -1;
      }
      case "totalStake": return BigInt(validator.totalStake || "0");
      case "userStake": return stakeWithSelfBond(validator);
      case "rewards": return BigInt(validator.pendingRewards || "0");
      case "apy": return parseFloat(validator.estimatedApy) || 0;
      case "expectedApy": return parseFloat(validator.expectedApy || "") || 0;
      case "commission": return Number(validator.commissionBps || "0");
    }
  };
  const displayedValidators = [...filteredValidators].sort((a, b) => {
    const av = validatorSortValue(a);
    const bv = validatorSortValue(b);
    return (av < bv ? -1 : av > bv ? 1 : 0) * (validatorSort.desc ? -1 : 1);
  });
  const sortHeaderProps = (key: ValidatorSortKey) => ({
    active: validatorSort.key === key,
    desc: validatorSort.desc,
    onSort: () => setValidatorSort((current) => ({ key, desc: current.key === key ? !current.desc : true })),
  });

  const actionValidator = useMemo(
    () => validators.find((validator) => validatorKey(validator, isV2) === actionOperator),
    [actionOperator, isV2, validators]
  );

  const actionValidatorOperator = actionValidator ? validatorKey(actionValidator, isV2) : "";
  const actionValidatorLabel = actionValidator
    ? actionValidator.name || truncateAddress(actionValidatorOperator, 8, 6)
    : "";
  const activeMoveTargetValidators = useMemo(
    () => validators.filter((validator) => validator.active && validatorKey(validator, isV2) !== actionValidatorOperator),
    [actionValidatorOperator, isV2, validators]
  );
  const moveTargetValidator = useMemo(
    () => validators.find((validator) => validatorKey(validator, isV2) === moveTargetOperator),
    [isV2, moveTargetOperator, validators]
  );
  const actionValidatorStake = BigInt(actionValidator?.userStake || "0");
  const actionValidatorRewards = BigInt(actionValidator?.pendingRewards || "0");
  const unstakeAmountParsed = useMemo(() => safeParseUnits(unstakeAmount, decimals), [decimals, unstakeAmount]);
  const moveAmountParsed = useMemo(() => safeParseUnits(moveAmount, decimals), [decimals, moveAmount]);
  const stakeReady =
    isLoggedIn &&
    canCoverStakeFee &&
    !!actionValidator?.active &&
    totalStakeAmount > 0n &&
    totalStakeAmount <= maxStakeAmount;
  const claimReady =
    isLoggedIn &&
    canCoverActionFee &&
    !!actionValidator &&
    actionValidatorRewards > 0n;
  const unstakeReady =
    isLoggedIn &&
    canCoverActionFee &&
    !!actionValidator &&
    actionValidatorStake > 0n &&
    unstakeAmountParsed > 0n &&
    unstakeAmountParsed <= actionValidatorStake;
  const moveReady =
    isLoggedIn &&
    canCoverActionFee &&
    !!actionValidator &&
    actionValidatorStake > 0n &&
    moveAmountParsed > 0n &&
    moveAmountParsed <= actionValidatorStake &&
    !!moveTargetValidator?.active &&
    moveTargetOperator !== actionValidatorOperator;

  const readyUnbondingRequests = useMemo(
    () => (info?.unbondingRequests || []).filter((request) => request.ready && !request.claimed),
    [info?.unbondingRequests]
  );

  const withdrawalQueue = useMemo(() => {
    const requests = info?.unbondingRequests || [];
    const active = requests
      .filter((request) => !request.claimed)
      .sort((a, b) => (a.ready === b.ready ? Number(a.releaseTime) - Number(b.releaseTime) : a.ready ? -1 : 1));
    const withdrawn = requests.filter((request) => request.claimed);

    let unbondingTotal = 0n;
    let readyTotal = 0n;
    for (const request of active) {
      if (request.ready) {
        readyTotal += BigInt(request.amount || "0");
      } else {
        unbondingTotal += BigInt(request.amount || "0");
      }
    }

    return { active, withdrawn, unbondingTotal, readyTotal };
  }, [info?.unbondingRequests]);

  // Resolves true once the transaction and the refresh both succeed.
  const runAction = async (
    action: () => Promise<void>,
    successTitle: string,
    processing: ProcessingAction,
    target?: string,
    onError?: (message: string) => void
  ): Promise<boolean> => {
    try {
      setSubmitting(true);
      setProcessingAction(processing);
      setProcessingTarget(target ?? null);
      await action();
      toast({ title: successTitle, variant: "success" });
      await refreshAfterAction();
      return true;
    } catch (error: unknown) {
      const message = stakingActionErrorMessage(error);
      onError?.(message);
      toast({
        title: "Transaction failed",
        description: message,
        variant: "destructive",
      });
      return false;
    } finally {
      setSubmitting(false);
      setProcessingAction(null);
      setProcessingTarget(null);
    }
  };

  const openActionModal = (validator: StakingValidator, mode: StakingActionMode) => {
    const key = validatorKey(validator, isV2);
    const defaultMoveTarget = mode === "move"
      ? validators.find((candidate) => candidate.active && validatorKey(candidate, isV2) !== key)
      : null;

    setActionOperator(key);
    setActionMode(mode);
    setStakeAmount("");
    setUnstakeAmount("");
    setMoveAmount("");
    setMoveTargetOperator(defaultMoveTarget ? validatorKey(defaultMoveTarget, isV2) : "");
  };

  const closeActionModal = () => {
    setActionMode(null);
    setActionOperator("");
    setStakeAmount("");
    setUnstakeAmount("");
    setMoveAmount("");
    setMoveTargetOperator("");
  };

  // Request bodies name validators on V2; V1 bodies stay exactly what the operator-keyed contract expects.
  const delegationTarget = (key: string) => (isV2 ? { validator: key } : { operator: key });
  const claimTargets = (key: string) => (isV2 ? { validators: [key] } : { operators: [key] });
  // Operator writes: V2 targets one validator; V1 acts on the caller's operator record.
  const operatorBody = (validator: string, v1Body?: Record<string, string>) =>
    (isV2 ? { ...v1Body, validator } : v1Body);

  const handleStake = async () => {
    if (!stakeReady || !actionValidatorOperator) return;
    await runAction(
      async () => {
        await api.post("/staking/stake", {
          delegations: [{ ...delegationTarget(actionValidatorOperator), amount: totalStakeAmount.toString() }],
        }, stakingTxConfig);
        closeActionModal();
        setStakeAmount("");
      },
      "Stake submitted",
      "stake"
    );
  };

  const handleUnstake = async () => {
    if (!unstakeReady || !actionValidatorOperator) return;

    await runAction(
      async () => {
        await api.post("/staking/unstake", { ...delegationTarget(actionValidatorOperator), amount: unstakeAmountParsed.toString() }, stakingTxConfig);
        closeActionModal();
        setUnstakeAmount("");
      },
      "Unstake submitted",
      "unstake"
    );
  };

  const handleMoveStake = async () => {
    if (!moveReady || !actionValidatorOperator || !moveTargetOperator) return;

    await runAction(
      async () => {
        const amount = moveAmountParsed.toString();
        await api.post("/staking/move", isV2
          ? { fromValidator: actionValidatorOperator, toValidator: moveTargetOperator, amount }
          : { fromOperator: actionValidatorOperator, toOperator: moveTargetOperator, amount },
        stakingTxConfig);
        closeActionModal();
        setMoveAmount("");
      },
      "Move submitted",
      "move"
    );
  };

  const handleClaim = async (operator?: string) => {
    await runAction(
      async () => {
        await api.post("/staking/claim", operator ? claimTargets(operator) : { claimAll: true }, stakingTxConfig);
      },
      "Claim submitted",
      "claim"
    );
  };

  const handleModalClaim = async () => {
    if (!claimReady || !actionValidatorOperator) return;
    await runAction(
      async () => {
        await api.post("/staking/claim", claimTargets(actionValidatorOperator), stakingTxConfig);
        closeActionModal();
      },
      "Claim submitted",
      "claim"
    );
  };

  const handleWithdrawReady = async () => {
    await runAction(
      async () => {
        await api.post("/staking/withdraw-unbonded", { withdrawAll: true }, stakingTxConfig);
      },
      "Withdrawal submitted",
      "withdraw"
    );
  };

  const handleOperatorClaim = (validator: string) =>
    runAction(
      async () => {
        await api.post("/staking/operator/claim", operatorBody(validator), stakingTxConfig);
      },
      "Operator claim submitted",
      "operator-claim",
      validator
    );

  const handleOperatorCommission = (validator: string, commissionBps: bigint) =>
    runAction(
      async () => {
        await api.post("/staking/commission", operatorBody(validator, { commissionBps: commissionBps.toString() }), stakingTxConfig);
      },
      "Commission update submitted",
      "commission",
      validator
    );

  const handleSelfBond = (validator: string, amount: bigint) =>
    runAction(
      async () => {
        await api.post("/staking/self-bond", operatorBody(validator, { amount: amount.toString() }), stakingTxConfig);
      },
      "Self-bond submitted",
      "bond",
      validator
    );

  const handleSelfUnbond = (validator: string, amount: bigint) =>
    runAction(
      async () => {
        await api.post("/staking/self-unbond", operatorBody(validator, { amount: amount.toString() }), stakingTxConfig);
      },
      "Self-unbond submitted",
      "self-unbond",
      validator
    );

  const handleClaimFees = async () => {
    await runAction(
      async () => {
        await api.post("/staking/claim-fees", { claimAll: true }, stakingTxConfig);
      },
      "Fee claim submitted",
      "claim-fees"
    );
  };

  const handleOperatorClaimFees = (validator: string) =>
    runAction(
      async () => {
        await api.post("/staking/operator/claim-fees", operatorBody(validator), stakingTxConfig);
      },
      "Operator fee claim submitted",
      "operator-claim-fees",
      validator
    );

  const handleRegister = (input: RegisterValidatorInput) => {
    setBindingError(null);
    return runAction(
      async () => {
        const body = isV2
          ? {
            validator: input.validator,
            commissionBps: input.commissionBps,
            name: input.name,
            description: input.description,
            ...(input.signature ? { signature: input.signature } : {}),
          }
          : {
            name: input.name,
            description: input.description,
            commissionBps: input.commissionBps,
            validatorAddress: input.validator,
          };
        await api.post("/staking/register", body, stakingTxConfig);
      },
      "Registration submitted",
      "register",
      undefined,
      setBindingError
    );
  };

  // ValidatorRegistry.setOperator(validator, caller, v, r, s): the caller takes over a listed validator.
  const handleChangeOperator = (input: ChangeOperatorInput) => {
    setBindingError(null);
    return runAction(
      async () => {
        await api.post(
          "/staking/operator",
          { validator: input.validator, ...(input.signature ? { signature: input.signature } : {}) },
          stakingTxConfig
        );
      },
      "Operator change submitted",
      "operator",
      input.validator,
      setBindingError
    );
  };

  const handleUpdateProfile = (validator: string, profile: OperatorProfileInput) =>
    runAction(
      async () => {
        await api.post("/staking/profile", { validator, ...profile }, stakingTxConfig);
      },
      "Profile update submitted",
      "profile",
      validator
    );

  const handleActivate = (validator: string) =>
    runAction(
      async () => {
        await api.post("/staking/activate", operatorBody(validator, {}), stakingTxConfig);
      },
      "Activation submitted",
      "activate",
      validator
    );

  const handleRequestExit = (validator: string) =>
    runAction(
      async () => {
        await api.post("/staking/exit", operatorBody(validator), stakingTxConfig);
      },
      "Exit requested",
      "exit",
      validator
    );

  const handleCancelExit = (validator: string) =>
    runAction(
      async () => {
        await api.post("/staking/exit/cancel", operatorBody(validator), stakingTxConfig);
      },
      "Exit cancelled",
      "cancel-exit",
      validator
    );

  const setMaxStakeAmount = () => {
    if (!info) return;
    setStakeAmount(formatAmountInput(maxStakeAmount, decimals));
  };

  const setMaxUnstakeAmount = () => {
    setUnstakeAmount(formatAmountInput(actionValidatorStake, decimals));
  };

  const setMaxMoveAmount = () => {
    setMoveAmount(formatAmountInput(actionValidatorStake, decimals));
  };

  const renderOperatorPanel = (
    key: string,
    validator: StakingValidator | undefined,
    earnings: Pick<OperatorPanelProps, "claimableRewards" | "claimableFees" | "rewardBreakdown" | "currentCommissionBps">
  ) => (
    <OperatorPanel
      key={key || "operator"}
      isV2={isV2}
      validator={validator}
      {...earnings}
      maxCommissionBps={info?.maxCommissionBps || "0"}
      walletBalance={info?.walletBalance || "0"}
      minStake={(isV2 ? info?.minSelfBond : info?.minStake) || "0"}
      decimals={decimals}
      symbol={symbol}
      selfBondGraceUntil={info?.selfBondGraceUntil}
      validatorSetDeployed={validatorSetDeployed}
      canManage={isLoggedIn && (isV2 || !!info?.isOperator)}
      joinsPaused={Boolean(info?.joinsPaused)}
      canCoverActionFee={canCoverActionFee}
      submitting={submitting}
      processing={processingTarget === key ? processingAction : null}
      onClaim={() => handleOperatorClaim(key)}
      onClaimFees={() => handleOperatorClaimFees(key)}
      onCommission={(commissionBps) => handleOperatorCommission(key, commissionBps)}
      onSelfBond={(amount) => handleSelfBond(key, amount)}
      onSelfUnbond={(amount) => handleSelfUnbond(key, amount)}
      onActivate={() => handleActivate(key)}
      exitNoticeSeconds={info?.exitNoticeSeconds || "0"}
      onRequestExit={() => handleRequestExit(key)}
      onCancelExit={() => handleCancelExit(key)}
      onUpdateProfile={isV2 ? (profile) => handleUpdateProfile(key, profile) : undefined}
    />
  );

  const pageContent = () => {
    if (loading && !info) {
      return (
        <Card>
          <CardContent className="p-6 text-sm text-muted-foreground">Loading staking...</CardContent>
        </Card>
      );
    }

    if (!info) {
      return (
        <Card>
          <CardContent className="p-6 text-sm text-muted-foreground">No staking data.</CardContent>
        </Card>
      );
    }

    const creditedBlockRewards = BigInt(info.totalRewardsCredited || "0") + BigInt(info.totalEmitted || "0");

    return (
      <div className="space-y-5">
        <div className="grid gap-3 md:grid-cols-3 xl:grid-cols-5">
          <StatCard
            label="Available to Stake"
            tooltip="STRATO available in your wallet to stake."
            value={`${formatToken(info.walletBalance, decimals)} ${symbol}`}
            icon={Wallet}
          />
          <StatCard
            label="Amount Staked"
            tooltip="Your delegated STRATO plus your operator self-bond across all validators."
            value={`${formatToken(info.userTotalStake, decimals)} ${symbol}`}
            icon={Layers}
          />
          <StatCard
            label="APY"
            tooltip={isV2
              ? "Realized: the past 7 days of STRATO block rewards, annualized on the stake each validator had when they were earned, net of commission and weighted across your stake (the network's rate until you stake). Expected: projected from each validator's current stake and its weight in block-proposer selection; an estimate that does not account for missed proposals, jailing or later stake moves. Active platform rewards add to both."
              : "Estimated annual yield for delegating STRATO. Native APY comes from the staking reward schedule, net of validator commission. Rewards APY comes from platform reward emissions."}
            value={showExpectedApy ? (
              <>
                {apyWithBreakdown(info.estimatedApy)}
                <span className="block text-xs font-normal text-muted-foreground">
                  {expectedApyLabel} {combinedApy(info.expectedApy || "-")}
                </span>
              </>
            ) : apyWithBreakdown(info.estimatedApy)}
            icon={TrendingUp}
          />
          <StatCard
            label="Total Rewards"
            tooltip="Lifetime STRATO you've earned through staking, including rewards already claimed."
            value={`${formatToken(info.totalEarned, decimals)} ${symbol}`}
            icon={Trophy}
          />
          <StatCard
            label="Claimable"
            tooltip="Rewards you've earned and can claim now without unstaking your delegated STRATO. Claiming doesn't affect your staked balance."
            value={`${formatToken(info.claimableRewards, decimals)} ${symbol}`}
            icon={Gift}
          />
          {claimableFees > 0n && (
            <StatCard
              label="Claimable Fees"
              tooltip="Your share of the transaction fees earned by the validators you delegate to, paid in USDST."
              value={`${formatToken(info.claimableFees, 18, 2)} USDST`}
              icon={Gift}
            />
          )}
        </div>

        {isLoggedIn && !canCoverStakeFee && (
          <p className="text-xs text-yellow-600">
            You need {feeQuote?.currency ?? "STRATO"} or gas sponsored transactions to cover transaction fees — fund your account before staking.
          </p>
        )}

        <Card>
          <CardContent className="flex items-center gap-4 p-4">
            <img
              src={resolvedTheme === "dark" ? STRATOICONDARK : STRATOICON}
              alt="STRATO"
              className="h-14 w-14 shrink-0 rounded-lg"
            />
            <div className="min-w-0">
              {isV2 ? (
                <>
                  <p className="text-xs text-muted-foreground">Staking Rewards</p>
                  <p className="mt-1 text-lg font-semibold">STRATO block rewards</p>
                  <p className="mt-1 text-sm text-muted-foreground">
                    Eligible validators earn STRATO for producing blocks. Operators and delegators share each reward in
                    proportion to stake, and commission comes from the delegators’ share. The native rate annualizes
                    block rewards credited over the past 7 days.
                  </p>
                </>
              ) : (
                <>
                  <p className="text-xs text-muted-foreground">Reward Period</p>
                  <p className="mt-1 text-lg font-semibold">{info.rewardPeriodName || "STRATO staking rewards"}</p>
                  {info.rewardPeriodDescription && (
                    <p className="mt-1 text-sm text-muted-foreground">{info.rewardPeriodDescription}</p>
                  )}
                </>
              )}
              <p className="mt-2 text-sm text-muted-foreground">
                {isV2
                  ? `${formatToken(creditedBlockRewards, decimals)} ${symbol} credited to date`
                  : formatRewardPeriodStatus(info.periodStart, info.periodFinish)}
                {" · "}
                <a
                  href="https://docs.strato.nexus/tokenomics/"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="font-medium text-primary hover:underline"
                >
                  Learn More &raquo;
                </a>
              </p>
            </div>
          </CardContent>
        </Card>

        {isLoggedIn && !isV2 && info.isOperator && renderOperatorPanel(info.operatorAddress, operatorValidator, {
          claimableRewards: info.operatorClaimableRewards,
          claimableFees: info.operatorClaimableFees,
          rewardBreakdown: `Base ${formatToken(info.operatorPendingBaseRewards, decimals)} · Commission ${formatToken(info.operatorPendingCommission, decimals)} · Self-bond ${formatToken(info.operatorPendingSelfBondRewards, decimals)}`,
          currentCommissionBps: info.currentOperatorCommissionBps,
        })}

        {isLoggedIn && isV2 && operatedValidators.map((validator) => renderOperatorPanel(validator.address, validator, {
          claimableRewards: validator.operatorPendingRewards || "0",
          claimableFees: validator.operatorPendingFees || "0",
          // The info-level split describes a single operated validator; with several there is no per-validator split.
          rewardBreakdown: operatedValidators.length === 1
            ? `Self-bond ${formatToken(info.operatorPendingSelfBondRewards, decimals)} · Commission ${formatToken(info.operatorPendingCommission, decimals)}`
            : "",
          currentCommissionBps: validator.commissionBps,
        }))}

        {deepLinkOperatorMismatch && (
          <Alert>
            <Info className="h-4 w-4" />
            <AlertDescription>
              This authorization is for {truncateAddress(withHexPrefix(deepLink.operator), 8, 6)}; log in as that account.
            </AlertDescription>
          </Alert>
        )}

        {isLoggedIn && isV2 && operatedValidators[0] && deepLink.validator && !deepLinkOperatorMismatch && (
          <Alert>
            <AlertDescription>
              {sameAddress(deepLink.validator, operatedValidators[0].address)
                ? "You already operate this validator."
                : `This account already operates ${operatedValidators[0].name || truncateAddress(withHexPrefix(operatedValidators[0].address), 8, 6)}. An operator can run one validator; log in with a different account to bind ${truncateAddress(withHexPrefix(deepLink.validator), 8, 6)}.`}
            </AlertDescription>
          </Alert>
        )}

        {isLoggedIn && (isV2 ? operatedValidators.length === 0 : !info.isOperator) && validatorSetDeployed && (
          <BecomeValidatorCard
            isV2={isV2}
            connectedAddress={userAddress}
            operatedValidator={operatedValidators[0] ?? null}
            minStake={formatToken(isV2 ? info.minSelfBond : info.minStake, decimals, 0)}
            maxCommissionBps={info.maxCommissionBps}
            symbol={symbol}
            disabled={!canCoverActionFee}
            submitting={submitting && (processingAction === "register" || processingAction === "operator")}
            onRegister={handleRegister}
            onChangeOperator={isV2 ? handleChangeOperator : undefined}
            validators={validators}
            minStakeRaw={isV2 ? info.minSelfBond : info.minStake}
            joinsPaused={Boolean(info.joinsPaused)}
            errorMessage={bindingError}
            {...deepLinkProps}
          />
        )}

        {!isLoggedIn && <GuestSignInBanner message="Connect your wallet to stake STRATO." />}


        <Card>
          <CardContent className="p-5">
            <div className="flex flex-col gap-3 lg:flex-row lg:items-start lg:justify-between">
              <div>
                <h2 className="text-lg font-semibold">Validators</h2>
                <p className="text-sm text-muted-foreground">
                  {info.validatorCount} in the validator set{Number(info.maxActiveValidators || "0") > 0 ? ` of ${info.maxActiveValidators}` : ""}
                  {validatorSetDeployed ? ` · ${info.activeValidatorCount} listed` : ""} · unbonding {formatDuration(info.unbondingSeconds)}
                </p>
              </div>
              <div className="flex flex-wrap gap-2">
                <Button variant="outline" size="sm" onClick={() => refreshInfo(true)} disabled={loading || submitting}>
                  <RefreshCw className="mr-2 h-4 w-4" />
                  Refresh
                </Button>
                {claimableFees > 0n && (
                  <Button variant="outline" size="sm" onClick={handleClaimFees} disabled={!isLoggedIn || submitting || !canCoverActionFee}>
                    {actionButtonLabel("claim-fees", "Claim Fees", "Claiming")}
                  </Button>
                )}
                <Button
                  size="sm"
                  onClick={() => handleClaim()}
                  disabled={!isLoggedIn || submitting || BigInt(info.claimableRewards || "0") <= 0n}
                >
                  {actionButtonLabel("claim", "Claim All", "Claiming")}
                </Button>
              </div>
            </div>

            <div className="mt-5">
              <div className="mb-3 flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
                <div className="flex flex-col gap-2 sm:flex-row sm:items-center">
                  <div className="relative sm:w-80">
                    <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
                    <Input
                      value={validatorSearch}
                      onChange={(event) => setValidatorSearch(event.target.value)}
                      placeholder="Search validators"
                      className="pl-9"
                    />
                  </div>
                  <div className="flex rounded-md border border-border p-1">
                    <Button
                      variant={!showInactiveValidators ? "default" : "ghost"}
                      size="sm"
                      className="h-8"
                      onClick={() => setShowInactiveValidators(false)}
                    >
                      Active
                    </Button>
                    <Button
                      variant={showInactiveValidators ? "default" : "ghost"}
                      size="sm"
                      className="h-8"
                      onClick={() => setShowInactiveValidators(true)}
                    >
                      All
                    </Button>
                  </div>
                </div>
                <p className="text-sm text-muted-foreground">
                  Showing {displayedValidators.length} of {validators.length}
                </p>
              </div>

              <div className="space-y-3 md:hidden">
                {displayedValidators.map((validator) => {
                  const rowKey = validatorKey(validator, isV2);
                  const label = validator.name || truncateAddress(rowKey, 8, 6);
                  const userStake = BigInt(validator.userStake || "0");
                  const pendingRewards = BigInt(validator.pendingRewards || "0");
                  const hasMoveTarget = validators.some((candidate) => candidate.active && validatorKey(candidate, isV2) !== rowKey);

                  return (
                    <div key={rowKey} className="rounded-lg border border-border px-4 py-3">
                      <div className="flex items-start justify-between gap-3">
                        <div className="min-w-0">
                          <p className="font-medium">{label}</p>
                          {validator.description && (
                            <p className="mt-0.5 line-clamp-2 text-xs text-muted-foreground">{validator.description}</p>
                          )}
                          {isV2 && validator.operator && (
                            <p className="mt-0.5 text-xs text-muted-foreground">Operator {truncateAddress(validator.operator, 8, 6)}</p>
                          )}
                        </div>
                        <ValidatorStatusBadge validator={validator} />
                      </div>

                      <div className="mt-3 grid grid-cols-2 gap-2 text-sm">
                        <div className="rounded-md bg-muted/30 px-3 py-2">
                          <p className="text-xs text-muted-foreground">Total Stake</p>
                          <p className="font-semibold">{formatToken(validator.totalStake, decimals)} {symbol}</p>
                        </div>
                        {validatorSetDeployed && (
                          <div className="rounded-md bg-muted/30 px-3 py-2">
                            <p className="text-xs text-muted-foreground">Blocks</p>
                            <p className="font-semibold tabular-nums">{validator.blocksProposed}</p>
                          </div>
                        )}
                        {validatorSetDeployed && (
                          <div className="rounded-md bg-muted/30 px-3 py-2">
                            <p className="text-xs text-muted-foreground">Uptime</p>
                            <p className="font-semibold tabular-nums">{formatUptime(validator.blocksProposed, validator.missedProposals)}</p>
                          </div>
                        )}
                        <div className="rounded-md bg-muted/30 px-3 py-2">
                          <p className="text-xs text-muted-foreground">Your Stake</p>
                          <p className="font-semibold">{formatToken(stakeWithSelfBond(validator), decimals)} {symbol}</p>
                        </div>
                        <div className="rounded-md bg-muted/30 px-3 py-2">
                          <p className="text-xs text-muted-foreground">Rewards</p>
                          <p className="font-semibold">{formatToken(validator.pendingRewards, decimals)} {symbol}</p>
                        </div>
                        <div className="rounded-md bg-muted/30 px-3 py-2">
                          <p className="text-xs text-muted-foreground">{apyLabel}</p>
                          <p className="font-semibold">{apyWithBreakdown(validator.estimatedApy)}</p>
                        </div>
                        {showExpectedApy && (
                          <div className="rounded-md bg-muted/30 px-3 py-2">
                            <p className="text-xs text-muted-foreground">{expectedApyLabel}</p>
                            <p className="font-semibold">{apyWithBreakdown(validator.expectedApy || "-")}</p>
                          </div>
                        )}
                        <div className="rounded-md bg-muted/30 px-3 py-2">
                          <p className="text-xs text-muted-foreground">Commission</p>
                          <p className="font-semibold">{formatPercentFromBps(validator.commissionBps)}</p>
                        </div>
                      </div>

                      <div className="mt-3 grid grid-cols-2 gap-2">
                        <Button
                          className="w-full"
                          size="sm"
                          onClick={() => openActionModal(validator, "stake")}
                          disabled={!isLoggedIn || !canCoverStakeFee || !validator.active || submitting}
                        >
                          Stake
                        </Button>
                        <Button
                          className="w-full"
                          variant="outline"
                          size="sm"
                          onClick={() => openActionModal(validator, "claim")}
                          disabled={!isLoggedIn || !canCoverActionFee || pendingRewards <= 0n || submitting}
                        >
                          Claim
                        </Button>
                        {SHOW_MOVE_BUTTON && (
                          <Button
                            className="w-full"
                            variant="outline"
                            size="sm"
                            onClick={() => openActionModal(validator, "move")}
                            disabled={!isLoggedIn || userStake <= 0n || !hasMoveTarget || submitting}
                          >
                            Move
                          </Button>
                        )}
                        <Button
                          className="w-full"
                          variant="outline"
                          size="sm"
                          onClick={() => openActionModal(validator, "unstake")}
                          disabled={!isLoggedIn || !canCoverActionFee || userStake <= 0n || submitting}
                        >
                          Unstake
                        </Button>
                      </div>
                    </div>
                  );
                })}

                {filteredValidators.length === 0 && (
                  <div className="rounded-lg border border-border p-4 text-sm text-muted-foreground">
                    No validators.
                  </div>
                )}
              </div>

              <div className="hidden max-h-[34rem] overflow-auto rounded-lg border border-border md:block">
                <table className={`w-full ${showExpectedApy ? "min-w-[1300px]" : "min-w-[1180px]"}`}>
                  <thead className="sticky top-0 z-10 bg-muted">
                    <tr className="border-b border-border">
                      <th className="px-4 py-3 text-left text-xs font-medium text-muted-foreground">Validator</th>
                      <th className="px-4 py-3 text-left text-xs font-medium text-muted-foreground">
                        <TipLabel
                          label="Status"
                          tooltip={`Active validators are in the consensus set and propose blocks in proportion to their stake. Registered ${isV2 ? "validators" : "operators"} can receive stake but are not yet in the set.`}
                        />
                      </th>
                      {validatorSetDeployed && (
                        <SortHeader label="Blocks" tooltip="Blocks this validator has proposed." {...sortHeaderProps("blocks")} />
                      )}
                      {validatorSetDeployed && (
                        <SortHeader label="Uptime" tooltip="Share of this validator's proposal slots it actually produced: blocks proposed over blocks proposed plus proposals missed." {...sortHeaderProps("uptime")} />
                      )}
                      <SortHeader label="Total Stake" tooltip="All STRATO staked with this validator, including delegations and the operator's self-bond." {...sortHeaderProps("totalStake")} />
                      <SortHeader label="Your Stake" tooltip="Your delegation to this validator plus any self-bond you hold as its operator." {...sortHeaderProps("userStake")} />
                      <SortHeader label="Rewards" tooltip="Rewards you've accrued from this validator and can claim now." {...sortHeaderProps("rewards")} />
                      <SortHeader
                        label={apyLabel}
                        tooltip={isV2
                          ? realizedApyTooltip
                          : "Estimated annual yield from this validator: Native APY after its commission, plus platform Rewards APY when active."}
                        {...sortHeaderProps("apy")}
                      />
                      {showExpectedApy && (
                        <SortHeader label={expectedApyLabel} tooltip={expectedApyTooltip} {...sortHeaderProps("expectedApy")} />
                      )}
                      <SortHeader label="Commission" tooltip="The percentage of your staking rewards this validator keeps as a fee for operating the node." {...sortHeaderProps("commission")} />
                      <th className="px-4 py-3 text-right text-xs font-medium text-muted-foreground">Actions</th>
                    </tr>
                  </thead>
                  <tbody>
                    {displayedValidators.map((validator) => {
                      const rowKey = validatorKey(validator, isV2);
                      const label = validator.name || truncateAddress(rowKey, 8, 6);
                      const userStake = BigInt(validator.userStake || "0");
                      const pendingRewards = BigInt(validator.pendingRewards || "0");
                      const hasMoveTarget = validators.some((candidate) => candidate.active && validatorKey(candidate, isV2) !== rowKey);

                      return (
                        <tr key={rowKey} className="border-b border-border/50 last:border-b-0 hover:bg-muted/40">
                          <td className="w-56 max-w-[14rem] px-4 py-3">
                            <div className="min-w-0 max-w-[12rem]">
                              <p className="truncate font-medium" title={label}>{label}</p>
                              {validator.description && (
                                <p className="mt-0.5 truncate text-xs text-muted-foreground" title={validator.description}>{validator.description}</p>
                              )}
                              {isV2 && validator.operator && (
                                <p className="mt-0.5 text-xs text-muted-foreground">Operator {truncateAddress(validator.operator, 8, 6)}</p>
                              )}
                            </div>
                          </td>
                          <td className="px-4 py-3 text-sm"><ValidatorStatusBadge validator={validator} /></td>
                          {validatorSetDeployed && (
                            <td className="px-4 py-3 text-right text-sm tabular-nums">{validator.blocksProposed}</td>
                          )}
                          {validatorSetDeployed && (
                            <td className="px-4 py-3 text-right text-sm tabular-nums">{formatUptime(validator.blocksProposed, validator.missedProposals)}</td>
                          )}
                          <td className="px-4 py-3 text-right text-sm">{formatToken(validator.totalStake, decimals)}</td>
                          <td className="px-4 py-3 text-right text-sm">{formatToken(stakeWithSelfBond(validator), decimals)}</td>
                          <td className="px-4 py-3 text-right text-sm">{formatToken(validator.pendingRewards, decimals)}</td>
                          <td className="px-4 py-3 text-right text-sm">{apyWithBreakdown(validator.estimatedApy)}</td>
                          {showExpectedApy && (
                            <td className="px-4 py-3 text-right text-sm">{apyWithBreakdown(validator.expectedApy || "-")}</td>
                          )}
                          <td className="px-4 py-3 text-right text-sm">{formatPercentFromBps(validator.commissionBps)}</td>
                          <td className="px-4 py-3">
                            <div className="flex justify-end gap-2">
                              <Button
                                size="sm"
                                onClick={() => openActionModal(validator, "stake")}
                                disabled={!isLoggedIn || !canCoverStakeFee || !validator.active || submitting}
                              >
                                Stake
                              </Button>
                              <Button
                                variant="outline"
                                size="sm"
                                onClick={() => openActionModal(validator, "claim")}
                                disabled={!isLoggedIn || !canCoverActionFee || pendingRewards <= 0n || submitting}
                              >
                                Claim
                              </Button>
                              {SHOW_MOVE_BUTTON && (
                                <Button
                                  variant="outline"
                                  size="sm"
                                  onClick={() => openActionModal(validator, "move")}
                                  disabled={!isLoggedIn || userStake <= 0n || !hasMoveTarget || submitting}
                                >
                                  Move
                                </Button>
                              )}
                              <Button
                                variant="outline"
                                size="sm"
                                onClick={() => openActionModal(validator, "unstake")}
                                disabled={!isLoggedIn || !canCoverActionFee || userStake <= 0n || submitting}
                              >
                                Unstake
                              </Button>
                            </div>
                          </td>
                        </tr>
                      );
                    })}

                    {filteredValidators.length === 0 && (
                      <tr>
                        <td className="px-4 py-6 text-sm text-muted-foreground" colSpan={9}>
                          No validators.
                        </td>
                      </tr>
                    )}
                  </tbody>
                </table>
              </div>
            </div>
          </CardContent>
        </Card>

        <Card>
          <CardContent className="p-5">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <div className="flex items-center gap-2">
                <Clock className="h-5 w-5 text-muted-foreground" />
                <div>
                  <h2 className="text-lg font-semibold">Withdrawals</h2>
                  <p className="text-sm text-muted-foreground">
                    Unbonding{" "}
                    <span className="font-semibold text-foreground">
                      {formatToken(withdrawalQueue.unbondingTotal.toString(), decimals)} {symbol}
                    </span>
                    {" · "}
                    Ready{" "}
                    <span className="font-semibold text-foreground">
                      {formatToken(withdrawalQueue.readyTotal.toString(), decimals)} {symbol}
                    </span>
                  </p>
                </div>
              </div>
              <Button
                variant="outline"
                onClick={handleWithdrawReady}
                disabled={!isLoggedIn || !canCoverActionFee || submitting || readyUnbondingRequests.length === 0}
              >
                {processingAction === "withdraw" ? (
                  <Loader2 className="mr-2 h-4 w-4 animate-spin" />
                ) : (
                  <CheckCircle2 className="mr-2 h-4 w-4" />
                )}
                {processingAction === "withdraw" ? "Withdrawing" : "Withdraw"}
              </Button>
            </div>

            <div className="mt-4 space-y-2">
              {withdrawalQueue.active.map((request) => (
                <div key={request.id} className="flex flex-col gap-1 rounded-lg border border-border px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
                  <p className="font-medium">{formatToken(request.amount, decimals)} {symbol}</p>
                  <div className="flex items-center gap-2 text-sm text-muted-foreground">
                    <span>{request.ready ? "Ready" : formatReleaseTime(request.releaseTime)}</span>
                    {request.ready && <Badge variant="secondary">Ready</Badge>}
                  </div>
                </div>
              ))}

              {withdrawalQueue.active.length === 0 && (
                <div className="rounded-lg border border-border p-4 text-sm text-muted-foreground">
                  No pending withdrawals.
                </div>
              )}

              {withdrawalQueue.withdrawn.length > 0 && (
                <div className="pt-1">
                  <button
                    type="button"
                    className="text-sm text-muted-foreground hover:text-foreground hover:underline"
                    onClick={() => setShowWithdrawnHistory((current) => !current)}
                  >
                    {showWithdrawnHistory ? "Hide" : "Show"} withdrawn ({withdrawalQueue.withdrawn.length})
                  </button>

                  {showWithdrawnHistory && (
                    <div className="mt-2 space-y-2">
                      {withdrawalQueue.withdrawn.map((request) => (
                        <div key={request.id} className="flex flex-col gap-1 rounded-lg border border-border/50 px-4 py-3 text-muted-foreground sm:flex-row sm:items-center sm:justify-between">
                          <p className="font-medium">{formatToken(request.amount, decimals)} {symbol}</p>
                          <span className="text-sm">Withdrawn</span>
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              )}
            </div>
          </CardContent>
        </Card>
      </div>
    );
  };

  return (
    <div className="min-h-screen bg-background pb-20 md:pb-0">
      <DashboardSidebar />

      <div
        className="transition-all duration-300 md:pl-64"
        style={{ paddingLeft: "var(--sidebar-width, 0rem)" }}
      >
        <DashboardHeader title="Stake STRATO" />

        <main className="p-4 md:p-6">
          <Button variant="ghost" size="sm" className="mb-4" onClick={() => navigate("/dashboard/earn")}>
            <ArrowLeft className="mr-2 h-4 w-4" />
            Earn
          </Button>

          {pageContent()}

          <Dialog open={!!actionMode} onOpenChange={(open) => (!open ? closeActionModal() : undefined)}>
            <DialogContent className="sm:max-w-md">
              <DialogHeader>
                <DialogTitle>
                  {actionMode === "stake" && "Stake STRATO"}
                  {actionMode === "claim" && "Claim Rewards"}
                  {actionMode === "unstake" && "Unstake STRATO"}
                  {actionMode === "move" && "Move Stake"}
                </DialogTitle>
                <DialogDescription>
                  {actionValidatorLabel || "Validator action"}
                </DialogDescription>
              </DialogHeader>

              {actionValidator && (
                <div className="space-y-4">
                  <div className="rounded-lg border border-border p-3">
                    <p className="font-medium">{actionValidatorLabel}</p>
                    {actionValidator.description && (
                      <p className="mt-1 text-sm text-muted-foreground">{actionValidator.description}</p>
                    )}
                  </div>

                  <div className={`grid gap-2 text-sm ${showExpectedApy ? "grid-cols-3" : "grid-cols-2"}`}>
                    <div className="rounded-md bg-muted/40 px-3 py-2">
                      <p className="text-xs text-muted-foreground">
                        {isV2 ? <TipLabel label={apyLabel} tooltip={realizedApyTooltip} /> : apyLabel}
                      </p>
                      <p className="font-semibold">{apyWithBreakdown(actionValidator.estimatedApy)}</p>
                    </div>
                    {showExpectedApy && (
                      <div className="rounded-md bg-muted/40 px-3 py-2">
                        <p className="text-xs text-muted-foreground">
                          <TipLabel label={expectedApyLabel} tooltip={expectedApyTooltip} />
                        </p>
                        <p className="font-semibold">{apyWithBreakdown(actionValidator.expectedApy || "-")}</p>
                      </div>
                    )}
                    <div className="rounded-md bg-muted/40 px-3 py-2">
                      <p className="text-xs text-muted-foreground">Commission</p>
                      <p className="font-semibold">{formatPercentFromBps(actionValidator.commissionBps)}</p>
                    </div>
                  </div>

                  {actionMode === "stake" && (
                    <div className="space-y-2">
                      <div className="flex items-center justify-between gap-3">
                        <label className="text-sm font-medium">Amount</label>
                        <button
                          type="button"
                          className="text-xs font-medium text-primary disabled:text-muted-foreground"
                          onClick={setMaxStakeAmount}
                          disabled={!isLoggedIn || walletBalance <= 0n || !actionValidator.active}
                        >
                          Max
                        </button>
                      </div>
                      <Input
                        value={stakeAmount}
                        onChange={(event) => setStakeAmount(event.target.value)}
                        placeholder={`0 ${symbol}`}
                        inputMode="decimal"
                        disabled={!isLoggedIn || !actionValidator.active}
                      />
                      <p className="text-xs text-muted-foreground">
                        Wallet: {formatToken(info?.walletBalance, decimals)} {symbol}
                      </p>
                    </div>
                  )}

                  {actionMode === "claim" && (
                    <div className="rounded-md bg-muted/40 px-3 py-2 text-sm">
                      <p className="text-xs text-muted-foreground">Claimable</p>
                      <p className="font-semibold">{formatToken(actionValidator.pendingRewards, decimals)} {symbol}</p>
                    </div>
                  )}

                  {actionMode === "unstake" && (
                    <div className="space-y-2">
                      <div className="flex items-center justify-between gap-3">
                        <label className="text-sm font-medium">Amount</label>
                        <button
                          type="button"
                          className="text-xs font-medium text-primary disabled:text-muted-foreground"
                          onClick={setMaxUnstakeAmount}
                          disabled={!isLoggedIn || actionValidatorStake <= 0n}
                        >
                          Max
                        </button>
                      </div>
                      <Input
                        value={unstakeAmount}
                        onChange={(event) => setUnstakeAmount(event.target.value)}
                        placeholder={`0 ${symbol}`}
                        inputMode="decimal"
                        disabled={!isLoggedIn || actionValidatorStake <= 0n}
                      />
                      <p className="text-xs text-muted-foreground">
                        Your delegation: {formatToken(actionValidator.userStake, decimals)} {symbol} · unbonding {formatDuration(info?.unbondingSeconds)}
                      </p>
                    </div>
                  )}

                  {actionMode === "move" && (
                    <div className="space-y-3">
                      <div className="space-y-2">
                        <label className="text-sm font-medium">To Validator</label>
                        <Select
                          value={moveTargetOperator}
                          onValueChange={setMoveTargetOperator}
                          disabled={!isLoggedIn || activeMoveTargetValidators.length === 0}
                        >
                          <SelectTrigger>
                            <SelectValue placeholder="Select validator" />
                          </SelectTrigger>
                          <SelectContent>
                            {activeMoveTargetValidators.map((validator) => {
                              const targetKey = validatorKey(validator, isV2);
                              const label = validator.name || truncateAddress(targetKey, 8, 6);
                              return (
                                <SelectItem key={targetKey} value={targetKey}>
                                  {label}
                                </SelectItem>
                              );
                            })}
                          </SelectContent>
                        </Select>
                      </div>
                      <div className="space-y-2">
                        <div className="flex items-center justify-between gap-3">
                          <label className="text-sm font-medium">Amount</label>
                          <button
                            type="button"
                            className="text-xs font-medium text-primary disabled:text-muted-foreground"
                            onClick={setMaxMoveAmount}
                            disabled={!isLoggedIn || actionValidatorStake <= 0n}
                          >
                            Max
                          </button>
                        </div>
                        <Input
                          value={moveAmount}
                          onChange={(event) => setMoveAmount(event.target.value)}
                          placeholder={`0 ${symbol}`}
                          inputMode="decimal"
                          disabled={!isLoggedIn || actionValidatorStake <= 0n}
                        />
                        <p className="text-xs text-muted-foreground">
                          Your delegation: {formatToken(actionValidator.userStake, decimals)} {symbol}
                        </p>
                      </div>
                    </div>
                  )}

                  <DialogFooter>
                    <Button variant="outline" onClick={closeActionModal} disabled={submitting}>
                      Cancel
                    </Button>
                    {actionMode === "stake" && (
                      <Button onClick={handleStake} disabled={!stakeReady || submitting}>
                        {actionButtonLabel("stake", "Stake", "Staking")}
                      </Button>
                    )}
                    {actionMode === "claim" && (
                      <Button onClick={handleModalClaim} disabled={!claimReady || submitting}>
                        {actionButtonLabel("claim", "Claim", "Claiming")}
                      </Button>
                    )}
                    {actionMode === "unstake" && (
                      <Button onClick={handleUnstake} disabled={!unstakeReady || submitting}>
                        {actionButtonLabel("unstake", "Unstake", "Unstaking")}
                      </Button>
                    )}
                    {actionMode === "move" && (
                      <Button onClick={handleMoveStake} disabled={!moveReady || submitting}>
                        {actionButtonLabel("move", "Move", "Moving")}
                      </Button>
                    )}
                  </DialogFooter>
                </div>
              )}
            </DialogContent>
          </Dialog>
        </main>
      </div>

      <MobileBottomNav />
    </div>
  );
};

export default EarnStaking;
