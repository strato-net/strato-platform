import { useState, type ReactNode } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { useQueryClient } from "@tanstack/react-query";
import type { AxiosRequestConfig } from "axios";
import { Loader2 } from "lucide-react";
import type { AirdropView } from "@strato/shared-types";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import CopyButton from "@/components/ui/copy";
import NetworkFee from "@/components/NetworkFee";
import { api, axios, type WalletTxProgressHandler } from "@/lib/axios";
import { requestWalletConnection } from "@/lib/auth";
import { AIRDROP_CLAIM_CALLS } from "@/lib/constants";
import { useTokenContext } from "@/context/TokenContext";
import { useUser } from "@/context/UserContext";
import { useUserTokens } from "@/context/UserTokensContext";
import { useToast } from "@/hooks/use-toast";
import { airdropQueryKey, useAirdrop } from "@/hooks/useAirdrop";
import { feeShortfall } from "@/utils/feeUtils";
import { formatBalance } from "@/utils/numberUtils";

// Cirrus indexes the claim's transfer a few seconds after the block; balances are pulled once it has.
const BALANCE_REFRESH_DELAY_MS = 3000;
// A claim the confirmation poll gave up on usually lands soon after; the allocation is read again then.
const PENDING_REFRESH_DELAY_MS = 15000;

type ClaimTxConfig = AxiosRequestConfig & { walletAuth: true; walletTxProgress: WalletTxProgressHandler };

const formatStrato = (wei: bigint): string => formatBalance(wei, "STRATO", 18, 2, 4);

const formatDay = (seconds: number): string =>
  new Date(seconds * 1000).toLocaleDateString(undefined, { day: "numeric", month: "long", year: "numeric" });

const daysLeft = (seconds: number): string => {
  const days = Math.floor(seconds / 86400);
  if (days < 1) return "less than a day left";
  return `${days} day${days === 1 ? "" : "s"} left`;
};

const Row = ({ label, children }: { label: string; children: ReactNode }) => (
  <div className="flex items-baseline justify-between gap-4">
    <dt className="text-muted-foreground">{label}</dt>
    <dd className="text-right tabular-nums">{children}</dd>
  </div>
);

const Deadline = ({ deadline, now }: { deadline: number; now: number }) => (
  <Row label="Claim by">{formatDay(deadline)} · {daysLeft(deadline - now)}</Row>
);

const NoAllocation = ({ account }: { account: string }) => (
  <>
    <p className="mt-6 text-sm text-muted-foreground">No allocation for</p>
    <p className="mt-1 flex items-center font-mono text-sm break-all">
      0x{account}
      <CopyButton address={`0x${account}`} />
    </p>
    <p className="mt-4 text-sm text-muted-foreground">
      Allocations belong to specific addresses. If you hold Saddogs on Base, connect that wallet; if you earned
      rewards points with another account, sign in with that one.
    </p>
  </>
);

const AirdropSection = () => {
  const { userAddress, isAppAuthenticated, isExternalWalletConnected } = useUser();
  const { fetchTokens } = useUserTokens();
  const { feeQuote, fetchUsdstBalance } = useTokenContext();
  const { toast } = useToast();
  const queryClient = useQueryClient();
  const [, setSearchParams] = useSearchParams();
  const { data, isPlaceholderData } = useAirdrop();
  /** Progress text on the Claim button while a claim is in flight; null when idle. */
  const [progress, setProgress] = useState<string | null>(null);

  // A vault session signs server-side; a wallet-only guest signs the unsigned tx in the wallet.
  const walletSigning = isExternalWalletConnected && !isAppAuthenticated;
  const needsGas = !!feeQuote && !!feeShortfall(feeQuote, AIRDROP_CLAIM_CALLS);

  const signIn = () => {
    // Email sign-in comes back to the current URL, which names the tab only if the user arrived by its link.
    setSearchParams({ tab: "airdrop" }, { replace: true });
    requestWalletConnection();
  };

  const claim = async (amount: string) => {
    const queryKey = airdropQueryKey(userAddress);
    setProgress(walletSigning ? "Preparing…" : "Claiming…");
    const walletTxProgress: WalletTxProgressHandler = (event) =>
      setProgress(event.status === "signing" ? "Sign in your wallet…" : event.status === "submitting" ? "Submitting…" : "Confirming…");
    const txConfig: ClaimTxConfig | undefined = walletSigning ? { walletAuth: true, walletTxProgress } : undefined;

    try {
      const { data: tx } = await api.post<{ status?: string }>("/airdrop/claim", {}, txConfig);
      // Both signing paths answer "Pending" when their confirmation poll times out before the block lands.
      if (tx?.status === "Pending") {
        toast({ title: "Claim submitted", description: "Waiting for the block to confirm. Your STRATO arrives once it lands." });
        setTimeout(() => queryClient.invalidateQueries({ queryKey }), PENDING_REFRESH_DELAY_MS);
      } else {
        queryClient.setQueryData<AirdropView>(queryKey, (previous) => previous && { ...previous, claimed: true });
        toast({ title: "Claimed", description: `${amount} sent to your address`, variant: "success" });
      }
      setTimeout(() => {
        fetchTokens();
        fetchUsdstBalance();
      }, BALANCE_REFRESH_DELAY_MS);
    } catch (failure) {
      // The api instance has already shown a toast for a failed request; a wallet rejection
      // or an on-chain revert of the signed transaction reaches only this handler.
      if (!axios.isAxiosError(failure)) {
        toast({
          title: "Claim failed",
          description: failure instanceof Error ? failure.message : "Please try again.",
          variant: "destructive",
        });
      }
      queryClient.invalidateQueries({ queryKey });
    } finally {
      setProgress(null);
    }
  };

  const renderContent = () => {
    if (!data || isPlaceholderData) {
      return (
        <div className="mt-6 space-y-4">
          <Skeleton className="h-10 w-56" />
          <Skeleton className="h-4 w-full" />
          <Skeleton className="h-10 w-full" />
        </div>
      );
    }

    const now = Date.now() / 1000;
    const closed = now >= data.deadline;

    if (!data.account) {
      return (
        <>
          <p className="mt-2 text-sm text-muted-foreground">
            Accounts with rewards points at the freeze, and Saddogs holders, can claim STRATO here.
          </p>
          {closed ? (
            <p className="mt-6 text-lg font-semibold">Claim window closed</p>
          ) : (
            <dl className="mt-6 text-sm">
              <Deadline deadline={data.deadline} now={now} />
            </dl>
          )}
          <Button className="mt-6 w-full" onClick={signIn}>Sign in</Button>
        </>
      );
    }

    const allocation = BigInt(data.allocation);
    const amount = formatStrato(allocation);

    if (closed) {
      return (
        <>
          <p className="mt-6 text-lg font-semibold">Claim window closed</p>
          {allocation === 0n ? (
            <NoAllocation account={data.account} />
          ) : (
            <p className="mt-1 text-sm text-muted-foreground">{data.claimed ? `Claimed ${amount}` : "You did not claim"}</p>
          )}
        </>
      );
    }

    if (allocation === 0n) return <NoAllocation account={data.account} />;

    if (data.claimed) {
      return (
        <>
          <p className="mt-6 text-2xl font-bold tracking-tight tabular-nums">Claimed {amount}</p>
          <Link to="/dashboard/earn-staking" className="mt-3 inline-block text-sm font-medium text-strato-lightblue hover:underline">
            Stake your STRATO →
          </Link>
        </>
      );
    }

    return (
      <>
        <p className="mt-6 text-xs uppercase tracking-wider text-muted-foreground">Your allocation</p>
        <p className="mt-1 text-4xl font-bold leading-none tracking-tight tabular-nums">{amount}</p>
        <p className="mt-3 text-sm text-muted-foreground">
          Based on your rewards points at the freeze (1 point = 1 STRATO) plus any Saddogs holdings.
        </p>
        <dl className="mt-6 space-y-2 text-sm">
          <Deadline deadline={data.deadline} now={now} />
          <Row label="Network fee"><NetworkFee calls={AIRDROP_CLAIM_CALLS} /></Row>
        </dl>
        <Button className="mt-6 w-full" onClick={() => claim(amount)} disabled={!feeQuote || needsGas || progress !== null}>
          {progress ? (
            <>
              <Loader2 className="h-4 w-4 animate-spin" />
              {progress}
            </>
          ) : "Claim"}
        </Button>
        {needsGas && (
          <p className="mt-3 text-sm text-yellow-600">
            You need gas to claim.{" "}
            <Link to="/dashboard/deposits" className="font-medium underline hover:no-underline">Bridge in →</Link>
          </p>
        )}
      </>
    );
  };

  return (
    <Card className="mx-auto max-w-xl">
      <CardContent className="p-5 md:p-8">
        <h2 className="text-xl font-semibold">STRATO Airdrop</h2>
        {renderContent()}
      </CardContent>
    </Card>
  );
};

export default AirdropSection;
