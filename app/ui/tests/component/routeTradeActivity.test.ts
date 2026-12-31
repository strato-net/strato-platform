import { describe, expect, it } from "vitest";
import type { Event } from "@strato/shared-types";
import { activityTypes } from "@/components/dashboard/activityTypes";
import { ACTIVITY_FILTER_CONFIGS } from "../../../backend/src/api/services/activityFilterConfigs";

const USER = "8".repeat(40);
const USDT = "1".repeat(40);
const ETH = "3".repeat(40);

const routeExecuted = {
  id: 7,
  address: "9".repeat(40),
  contract_name: "TokenRouter",
  event_name: "RouteExecuted",
  block_timestamp: "2026-12-29 12:00:00 UTC",
  attributes: {
    caller: USER,
    recipient: USER,
    tokenIn: USDT,
    amountIn: "300000000000000000000",
    tokenOut: ETH,
    amountOut: "990000000000000000",
  },
} as unknown as Event;

describe("routed trade activity", () => {
  it("is a Trade read from the router's RouteExecuted event", () => {
    const config = activityTypes.RouteTrade;
    expect(config.contract_name).toBe("TokenRouter");
    expect(config.event_name).toBe("RouteExecuted");
    expect(config.displayName).toBe(activityTypes.Swap.displayName);
    expect(config.getTokenAddress!(routeExecuted)).toEqual([USDT, ETH]);

    const card = config.handler(routeExecuted, new Map([[USDT, "USDT"], [ETH, "ETH"]]), USER)!;
    expect(card.title).toBe("Trade");
    const field = (label: string) => card.fields.find((f) => f.label === label)!;
    expect(field("Amount In").badge).toBe("USDT");
    expect(field("Amount In").rawAmount).toBe("300");
    expect(field("Amount Out").badge).toBe("ETH");
    expect(field("Amount Out").rawAmount).toBe("0.99");
    expect(field("By").isUserAddress).toBe(true);
  });

  it("matches the caller or the recipient in My Activity", () => {
    expect(ACTIVITY_FILTER_CONFIGS["TokenRouter:RouteExecuted"]).toEqual({ type: "or", attributes: ["caller", "recipient"] });
  });

  it("every activity type the feed requests has a backend filter config", () => {
    const missing = Object.values(activityTypes)
      .map((config) => `${config.contract_name}:${config.event_name}`)
      .filter((pair) => !ACTIVITY_FILTER_CONFIGS[pair]);
    expect(missing).toEqual([]);
  });
});
