export type NonEmptyArray<T> = [T, ...T[]];

export type TxPayloadArgs = Record<string, any>;

export interface FunctionTx {
  payload: {
    contractName: string;
    contractAddress: string;
    method: string;
    args: TxPayloadArgs;
  };
  type: "FUNCTION";
}

export interface BuiltTx {
  txs: FunctionTx[];
  txParams: {
    gasLimit: number;
    gasPrice: number;
  };
}

export interface FunctionInput {
  contractName: string;
  contractAddress: string;
  method: string;
  args: TxPayloadArgs;
}

export interface TxResult {
  status: string;
  hash: string;
  txResult?: { message?: string };
  error?: string;
  message?: string;
}

export interface TxResponse {
  status: "Success" | "Failure" | "Pending";
  hash: string;
}

export interface RetryConfig {
  maxAttempts?: number;
  logPrefix?: string;
}

export interface ClientOptions {
  authenticated?: boolean;
  timeout?: number;
  logPrefix?: string;
}

export interface ApiClient {
  get<T = any>(url: string, config?: any): Promise<T>;
  post<T = any>(url: string, data?: any, config?: any): Promise<T>;
}

export interface ProtocolEvent {
  address: string;
  event_name: string;
  block_number: number;
  block_timestamp: string;
  event_index: number;
  transaction_sender: string;
  recipient?: string; // share transfers: stake moves from transaction_sender to recipient
  amount: string;
}

export interface PositionEventRule {
  action: "Deposit" | "Withdraw";
  userAttribute: string;
  amountAttribute: string;
}

export interface PositionEventSource {
  networkId: string;
  sourceContract: string;
  targetActivitySourceAttribute: string;
  events: Record<string, PositionEventRule>;
}

export type PositionActivityAction = PositionEventRule["action"] | "Transfer";

export type PositionActivityRoutes = Map<
  string,
  Partial<Record<PositionActivityAction, string>>
>;

export interface RewardsAction {
  sourceContract: string;
  eventName: string;
  user: string;
  recipient?: string;
  amount: string;
  blockNumber: number;
  block_timestamp: string;
  eventIndex: number;
}

export interface BonusTokenConfig {
  address: string;
  maxMultiplier: number;
  conversionRate: number;
}

export interface BonusTokenBalance {
  sourceContract: string;
  user: string;
  balance: string;
}

export interface BonusCredit {
  sourceContract: string;
  eventName: string;
  user: string;
  amount: string;
  blockNumber: number;
  eventIndex: number;
}

export type BonusBalanceSnapshots = Record<string, Record<string, string[]>>;

export interface BonusRunState {
  lastSuccessfulTimestamp: string | null;
  pendingCredits: BonusCredit[];
  balanceSnapshots: BonusBalanceSnapshots;
}

export interface BonusEligibleUser {
  sourceContract: string;
  user: string;
  boostCapUsd: string;
}

export interface UserActivityInfo {
  activityId: string;
  activityName: string;
  activityType: string;
  sourceContract: string;
  personalEmissionRate: bigint;
  userStake: bigint;
  totalStake: bigint;
}

export interface EventCursor {
  blockNumber: number;
  block_timestamp: string;
  eventIndex: number;
}

export interface CirrusEvent {
  address: string;
  block_number: string;
  block_timestamp: string;
  event_index: number;
  event_name: string;
  transaction_hash: string;
  transaction_sender: string;
  attributes: Record<string, any>;
}

export interface RoutedExecution {
  eventIndex: number;
  caller?: string;
  recipient?: string;
}
