// ---------------- Oauth Types ----------------
export interface TokenCache {
  serviceToken?: string;
  expiresAt?: number;
}

export interface StratoKeyResponse {
  address?: string;
}

// ---------------- Transaction Types ----------------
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

export interface DeployTx {
  payload: {
    contract: string;
    src: string | Record<string, string>;
    args: TxPayloadArgs;
  };
  type: "CONTRACT";
}

export interface BuiltTx {
  txs: (DeployTx | FunctionTx)[];
  txParams: {
    gasLimit: number;
    gasPrice: number;
  };
}

export interface DeployInput {
  contractName: string;
  source: string;
  args: TxPayloadArgs;
}

export interface FunctionInput {
  contractName: string;
  contractAddress: string;
  method: string;
  args: TxPayloadArgs;
}
export type TxInput = DeployInput | FunctionInput;

/** RouterTypes.RouteStepData, as TokenRouter.executeRouteWithActions takes it */
export interface RouteStepData {
  /** RouteAction ordinal (ROUTE_ACTION) */
  action: number;
  target: string;
  tokenIn: string;
  tokenOut: string;
  minAmountOut: string;
  /** V3: sqrtPriceLimitX96; stable: coin index i */
  parameter1: string;
  /** stable: coin index j */
  parameter2: string;
  /** V2: isAToB; V3: zeroForOne */
  direction: boolean;
  /** V2/stable: index in PoolFactory.allPools (used when pools(a,b) does not name the pool) */
  factoryPoolIndex: string;
}
