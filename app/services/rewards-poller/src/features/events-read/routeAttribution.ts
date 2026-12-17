import { normalizeAddressNoPrefix } from "../../shared/core/address";
import type { CirrusEvent, RoutedExecution } from "../../shared/types";
import { parseJson, ZERO_ADDRESS } from "./eventRecord.mapper";

export const resolveRoutedActivityUser = ({
  attributedUser,
  routedCaller,
  routedRecipient,
  isPositionDeposit,
  tokenRouter,
  externalAssetBridge,
  nativeBridge,
}: {
  attributedUser?: string;
  routedCaller?: string;
  routedRecipient?: string;
  isPositionDeposit?: boolean;
  tokenRouter?: string;
  externalAssetBridge?: string;
  nativeBridge?: string;
}): string | null => {
  if (normalizeAddressNoPrefix(attributedUser || "") !== normalizeAddressNoPrefix(tokenRouter || "")) {
    return attributedUser || null;
  }
  const caller = normalizeAddressNoPrefix(routedCaller || "");
  if (!/^[a-f0-9]{40}$/.test(caller) || caller === ZERO_ADDRESS) {
    throw new Error("Routed activity caller is unresolved; retry before advancing rewards cursor");
  }
  // Both bridges must be known: an unset one would be rewarded as if it were the user.
  const bridges = [externalAssetBridge, nativeBridge].map(address => normalizeAddressNoPrefix(address || ""));
  if (bridges.some(address => !/^[a-f0-9]{40}$/.test(address) || address === ZERO_ADDRESS)) {
    throw new Error("Missing or invalid configured bridge address; cannot attribute routed rewards safely");
  }
  if (bridges.includes(caller)) {
    if (!isPositionDeposit) return null;
    const recipient = normalizeAddressNoPrefix(routedRecipient || "");
    if (!/^[a-f0-9]{40}$/.test(recipient) || recipient === ZERO_ADDRESS) {
      throw new Error("Bridge-routed position recipient is unresolved; retry before advancing rewards cursor");
    }
    return routedRecipient!;
  }
  return routedCaller!;
};


export const indexRouteExecutions = (
  events: Pick<CirrusEvent, "transaction_hash" | "event_index" | "attributes">[],
): Map<string, RoutedExecution[]> => {
  const routes = new Map<string, RoutedExecution[]>();
  for (const event of events) {
    const eventIndex = Number(event.event_index);
    if (!/^(0x)?[a-f0-9]{64}$/i.test(event.transaction_hash || "") ||
        !/^\d+$/.test(String(event.event_index)) || !Number.isSafeInteger(eventIndex)) {
      throw new Error("Invalid router event identity; cannot attribute rewards safely");
    }
    const transactionHash = normalizeAddressNoPrefix(event.transaction_hash);
    const attributes = parseJson(event.attributes);
    const caller = typeof attributes?.caller === "string" && /^(0x)?[a-f0-9]{40}$/i.test(attributes.caller)
      && normalizeAddressNoPrefix(attributes.caller) !== ZERO_ADDRESS ? attributes.caller : undefined;
    const recipient = typeof attributes?.recipient === "string" && /^(0x)?[a-f0-9]{40}$/i.test(attributes.recipient)
      && normalizeAddressNoPrefix(attributes.recipient) !== ZERO_ADDRESS ? attributes.recipient : undefined;
    const executions = routes.get(transactionHash) || [];
    executions.push({ eventIndex, caller, recipient });
    routes.set(transactionHash, executions);
  }
  for (const executions of routes.values()) {
    executions.sort((a, b) => a.eventIndex - b.eventIndex);
    if (executions.some((execution, index) => index > 0 && execution.eventIndex === executions[index - 1].eventIndex)) {
      throw new Error("Duplicate router event index; cannot attribute rewards safely");
    }
  }
  return routes;
};

export const getRoutedActivityExecution = (
  routes: Map<string, RoutedExecution[]>, transactionHash: string, eventIndex: number,
): RoutedExecution | undefined => {
  if (!transactionHash || !Number.isSafeInteger(eventIndex) || eventIndex < 0) return undefined;
  // TokenRouter is non-reentrant and emits RouteExecuted after the route's activities.
  return routes.get(normalizeAddressNoPrefix(transactionHash))?.find(route => route.eventIndex > eventIndex);
};
