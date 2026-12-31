import { ReactNode } from "react";
import { HelpCircle } from "lucide-react";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";
import { SWAP_CALLS } from "@/lib/constants";
import NetworkFee from "@/components/NetworkFee";
import { LoadingSpinner } from "@/components/swap/TokenInputPanel";
import { RoutePath } from "@/components/swap/RoutePath";
import { TradeRouteLeg } from "@/interface";

// ============================================================================
// SWAP DETAILS
// Exchange rate (with oracle spot reference), transaction fee, price impact,
// and warnings — one rendering path for every pool type, fed by the quote.
// The routing pool itself is shown by the widget's collapsible Pool row; a
// multi-hop route also lists its hops here.
// ============================================================================
interface SwapDetailsProps {
  tokenInSymbol: string;
  tokenOutSymbol: string;
  exchangeRate?: string;
  invertedExchangeRate?: string;
  oracleExchangeRate?: string;
  invertedOracleExchangeRate?: string;
  priceImpact: number | null;
  warnings: string[];
  /** hops of the active multi-hop route, if the trade is routed */
  route?: TradeRouteLeg[];
  /** slippage control slot */
  children?: ReactNode;
}

export const SwapDetails = ({
  tokenInSymbol,
  tokenOutSymbol,
  exchangeRate,
  invertedExchangeRate,
  oracleExchangeRate,
  invertedOracleExchangeRate,
  priceImpact,
  warnings,
  route,
  children,
}: SwapDetailsProps) => (
  <div className="flex flex-col gap-3 bg-muted/50 p-3 md:p-4 rounded-lg border border-border">
    {/* Exchange Rate */}
    <div className="flex flex-col gap-1 text-sm">
      <div className="flex flex-col md:flex-row md:justify-between gap-1">
        <span className="text-muted-foreground">Exchange Rate</span>
        {!exchangeRate ? (
          <LoadingSpinner />
        ) : (
          <span className="font-medium text-foreground text-xs md:text-sm">
            1 {tokenInSymbol} ≈ {exchangeRate}{oracleExchangeRate ? ` (${oracleExchangeRate}*)` : ""} {tokenOutSymbol}
          </span>
        )}
      </div>
      {exchangeRate && (
        <>
          <div className="md:text-right">
            <span className="text-muted-foreground/70 text-xs md:text-sm">
              1 {tokenOutSymbol} ≈ {invertedExchangeRate}{invertedOracleExchangeRate ? ` (${invertedOracleExchangeRate}*)` : ""} {tokenInSymbol}
            </span>
          </div>
          {oracleExchangeRate && (
            <div className="md:text-right">
              <span className="text-xs text-muted-foreground/70">* spot price</span>
            </div>
          )}
        </>
      )}
    </div>

    {/* Transaction Fee */}
    <div className="flex flex-col md:flex-row md:justify-between gap-1 text-sm">
      <span className="text-muted-foreground">Transaction Fee</span>
      <span className="font-medium text-xs md:text-sm"><NetworkFee calls={SWAP_CALLS} /></span>
    </div>

    {/* Price Impact */}
    <div className="flex flex-col md:flex-row md:justify-between md:items-center gap-1 text-sm">
      <div className="flex items-center gap-1">
        <span className="text-muted-foreground">Price Impact</span>
        <Tooltip>
          <TooltipTrigger asChild>
            <HelpCircle className="h-3.5 w-3.5 text-muted-foreground hover:text-foreground cursor-help" />
          </TooltipTrigger>
          <TooltipContent className="max-w-xs">
            <p>Difference between the current pool price and your average trade price. Larger trades cause higher impact.</p>
          </TooltipContent>
        </Tooltip>
      </div>
      <span className={`font-medium text-xs md:text-sm ${
        priceImpact === null ? 'text-muted-foreground' :
        priceImpact < 1 ? 'text-foreground' :
        priceImpact < 5 ? 'text-yellow-600' :
        'text-red-600'
      }`}>
        {priceImpact === null ? '—' : `${priceImpact.toFixed(2)}% ${priceImpact < 1 ? '(Low)' : priceImpact < 5 ? '(Medium)' : '(High)'}`}
      </span>
    </div>
    {priceImpact !== null && priceImpact >= 5 && (
      <p className="text-yellow-600 text-sm mt-1">
        ⚠️ High price impact — you may receive fewer tokens than expected.
      </p>
    )}

    {route && (
      <div className="flex flex-col md:flex-row md:justify-between gap-1 text-sm">
        <span className="text-muted-foreground">Route</span>
        <span className="flex flex-col md:items-end gap-0.5 text-xs md:text-sm">
          {route.map((leg) => (
            <span key={leg.poolAddress} className="font-medium">
              {leg.poolLabel} · <RoutePath route={[leg]} />
            </span>
          ))}
        </span>
      </div>
    )}

    {warnings.map((warning) => (
      <p key={warning} className="text-yellow-600 text-sm mt-1">
        {warning}
      </p>
    ))}

    {children}
  </div>
);
