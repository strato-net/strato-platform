import { TradeRouteLeg } from "@/interface";

/** A multi-hop route's token path, e.g. "USDT → USDST → ETH" */
export const RoutePath = ({ route, className }: { route: TradeRouteLeg[]; className?: string }) => (
  <span className={className}>
    {[route[0]?.tokenIn.symbol, ...route.map((leg) => leg.tokenOut.symbol)].join(" → ")}
  </span>
);
