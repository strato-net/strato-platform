import { bloc, cirrus, eth, strato } from "../../utils/appApiHelper";
import { constants } from "../../config/constants";
import { buildFunctionTx } from "../../utils/txBuilder";
import { postAndWaitForTx, until } from "../../utils/txHelper";
import { StratoPaths } from "../../config/constants";
import { extractContractName } from "../../utils/utils";
import { StratoError } from "../../errors";
import JSONBig from "json-bigint";
import { normalizeLegacyEscapes, repairStructuredJson } from "../helpers/jsonStringParsing.helper";
import { FunctionInput } from "../../types/types";
import { validateAddressField } from "../validators/common.validators";
import { partnerReferralsUrl, partnerReferralsKey, networkName, networkId } from "../../config/config";
import { recoverPersonalSigner } from "../../utils/personalSign";
import { requestContext } from "../../utils/requestContext";
const { AdminRegistry, adminRegistry, DAY_MS } = constants;
const JSONBigString = JSONBig({ storeAsString: true });
const JSONBigNumber = JSONBig({ useNativeBigInt: true });

type AbiType = {
  tag?: string;
  signed?: boolean;
  bytes?: number;
  entry?: AbiType;
  length?: number;
  actual?: AbiType;
  contents?: string;
  typedef?: string;
};

/** One request to the partner referrals service's internal signups endpoint: a signup to record, or a query. */
const partnerSignups = (query: string, signup?: object): Promise<Response> =>
  fetch(`${partnerReferralsUrl}/partner-api/referrals/signups${query}`, {
    method: signup ? "POST" : "GET",
    headers: { Authorization: `Bearer ${partnerReferralsKey}`, ...(signup ? { "Content-Type": "application/json" } : {}) },
    body: signup && JSON.stringify(signup),
    signal: AbortSignal.timeout(5000),
  });

/**
 * Records the partner referral code a new account signed up with. Not
 * awaited: a signup never waits on, or fails with, the partner referrals
 * service. While the service cannot be reached the call is tried again, for
 * up to a day. The first failure and a final one are logged with the code,
 * account and signup time, which is what it takes to replay the signup by
 * hand. The signup time is sent along, so a signup that arrives late still
 * counts in the period it happened in.
 */
export const recordPartnerReferral = async (code: string, account: string, email?: string): Promise<void> => {
  if (!partnerReferralsUrl || !partnerReferralsKey) return;
  const signedUpAt = new Date().toISOString();
  const giveUpAt = Date.now() + DAY_MS;
  for (let attempt = 1; ; attempt++) {
    let failure: unknown;
    let refused = false;
    try {
      const res = await partnerSignups("", { code, account, email, signed_up_at: signedUpAt });
      if (res.ok) {
        if (attempt > 1) console.info("Partner referral recorded on attempt %d (code %s, account %s)", attempt, code, account);
        return;
      }
      failure = `HTTP ${res.status}`;
      // Refused, not unavailable: trying again would be refused the same way
      refused = res.status < 500 && res.status !== 429;
    } catch (error) {
      failure = error;
    }
    const final = refused || Date.now() >= giveUpAt;
    if (attempt === 1 || final) console.error("Partner referral not recorded%s (code %s, account %s, signed up %s):", final ? "" : " yet", code, account, signedUpAt, failure);
    if (final) return;
    await new Promise((resolve) => setTimeout(resolve, Math.min(4 ** attempt * 1000, 5 * 60 * 1000)));
  }
};

// A wallet confirms a referral with the message it was just given: one
// issued up to ten minutes ago, with a minute's allowance between clocks.
const CLAIM_MAX_AGE_MS = 10 * 60 * 1000;
const CLAIM_MAX_AHEAD_MS = 60 * 1000;

const partnerReferralsUnavailable = () => new StratoError("Partner referrals are unavailable", 503);

/**
 * The text an external wallet signs to confirm that a partner code referred
 * it. `address` is 40 lowercase hex characters. Always built here, for the
 * wallet to sign and again to check what it signed: never taken from a
 * caller.
 */
export const partnerClaimMessage = (code: string, address: string, issuedAt: string): string =>
  [
    "STRATO referral",
    "",
    `I confirm that I was referred by code ${code}.`,
    "Signing is free and sends no transaction.",
    "",
    `Wallet: 0x${address}`,
    `Network: ${networkName ?? networkId}`,
    `Issued: ${issuedAt}`,
  ].join("\n");

/**
 * What the wallet at `address` signs to confirm `code`, or null when there
 * is nothing to confirm: no partner issued the code, the wallet is the
 * code owner's own, or it is referred already. Asked before the wallet is
 * prompted, so that a visitor is not asked to sign for nothing.
 */
export const partnerClaim = async (code: string, address: string): Promise<{ message: string; issuedAt: string } | null> => {
  if (!partnerReferralsUrl || !partnerReferralsKey) throw partnerReferralsUnavailable();
  const res = await partnerSignups(`?code=${code}&account=${address}`).catch(() => null);
  if (!res?.ok) throw partnerReferralsUnavailable();
  if (!(await res.json()).claimable) return null;
  const issuedAt = new Date().toISOString();
  return { message: partnerClaimMessage(code, address, issuedAt), issuedAt };
};

/**
 * Records the referral an external wallet confirmed by signing
 * partnerClaimMessage, to count from now on. The signature is the only proof
 * that the caller owns `address` (the wallet header on the request is not
 * one), so the signer is recovered from the message as rebuilt here. One
 * awaited call rather than recordPartnerReferral's retries: signing with a
 * fresh key costs nothing, so a retry loop per claim could be piled up
 * without limit while the service is down.
 */
export const claimPartnerReferral = async (code: string, address: string, issuedAt: string, signature: string): Promise<boolean> => {
  const age = Date.now() - Date.parse(issuedAt);
  if (!(age <= CLAIM_MAX_AGE_MS && age >= -CLAIM_MAX_AHEAD_MS)) throw new StratoError("The referral message has expired");
  if (recoverPersonalSigner(partnerClaimMessage(code, address, issuedAt), signature) !== address) {
    throw new StratoError("The referral message is not signed by this wallet");
  }
  if (!partnerReferralsUrl || !partnerReferralsKey) throw partnerReferralsUnavailable();
  const res = await partnerSignups("", { code, account: address, since: new Date().toISOString() }).catch(() => null);
  if (!res?.ok) throw partnerReferralsUnavailable();
  return (await res.json()).recorded === true;
};

export const isUserAdmin = async (
  accessToken: string,
  userAddress: string
): Promise<boolean> => {
  try {
    const response = await cirrus.get(accessToken, "/" + AdminRegistry + "-adminMap", {
      params: {
        address: "eq." + adminRegistry,
        key: "eq." + userAddress,
        select: "key,value",
        limit: "1"
      },
    });

    if (response.status !== 200) {
      return false;
    }

    if (!response.data || !Array.isArray(response.data) || response.data.length === 0) {
      return false;
    }

    const adminRecord = response.data[0];
    return adminRecord && adminRecord.value > 0;
  } catch (error) {
    return false;
  }
}; 

export const getAdmin = async (
  accessToken: string
): Promise<string[]> => {
  try {
    const response = await cirrus.get(accessToken, "/" + AdminRegistry, {
      params: {
        select: "key,value",
        value: "eq.true"
      },
    });

    if (response.status !== 200) {
      return [];
    }

    if (!response.data || !Array.isArray(response.data)) {
      return [];
    }

    return response.data.map(admin => admin.key);
  } catch (error) {
    return [];
  }
};

// Add a new admin to the registry
export const addAdmin = async (
  accessToken: string,
  userAddress: string,
  adminAddress: string
): Promise<{ status: string; hash: string }> => {
  try {
    const tx = await buildFunctionTx({
      contractName: extractContractName(AdminRegistry),
      contractAddress: adminRegistry,
      method: "addAdmin",
      args: {
        _admin: adminAddress,
      },
    }, userAddress, accessToken);

    const { status, hash } = await postAndWaitForTx(accessToken, () =>
      strato.post(accessToken, StratoPaths.transactionParallel, tx)
    );

    return { status, hash };
  } catch (error) {
    throw error;
  }
};

// Remove an admin from the registry
export const removeAdmin = async (
  accessToken: string,
  userAddress: string,
  adminAddress: string
): Promise<{ status: string; hash: string }> => {
  try {
    const tx = await buildFunctionTx({
      contractName: extractContractName(AdminRegistry),
      contractAddress: adminRegistry,
      method: "removeAdmin", 
      args: {
        _admin: adminAddress,
      },
    }, userAddress, accessToken);

    const { status, hash } = await postAndWaitForTx(accessToken, () =>
      strato.post(accessToken, StratoPaths.transactionParallel, tx)
    );

    return { status, hash };
  } catch (error) {
    throw error;
  }
};

// Cast a vote on an issue in the registry
export const castVoteOnIssue = async (
  accessToken: string,
  userAddress: string,
  target: string,
  func: string, 
  args: any[],
): Promise<{ status: string; hash: string }> => {
  try {
    const txArgs: Record<string, any> = {
      _func: func,
      _target: target,
      _args: args
    };
    
    const tx = await buildFunctionTx({
      contractName: extractContractName(AdminRegistry),
      contractAddress: adminRegistry,
      method: "castVoteOnIssue",
      args: txArgs,
    }, userAddress, accessToken);

    const { status, hash } = await postAndWaitForTx(accessToken, () =>
      strato.post(accessToken, StratoPaths.transactionParallel, tx, {
        transformRequest: [(data) => JSONBigNumber.stringify(data)],
      })
    );

    return { status, hash };
  } catch (error) {
    throw error;
  }
};

// Dismiss an issue (only works if proposer is the only voter)
export const dismissIssue = async (
  accessToken: string,
  userAddress: string,
  issueId: string,
): Promise<{ status: string; hash: string }> => {
  const tx = await buildFunctionTx({
    contractName: extractContractName(AdminRegistry),
    contractAddress: adminRegistry,
    method: "dismissIssue",
    args: { _issueId: issueId },
  }, userAddress, accessToken);

  const { status, hash } = await postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, tx)
  );

  return { status, hash };
};

const sameAddress = (a: string, b: string): boolean =>
  (a || "").toLowerCase().replace(/^0x/, "") === (b || "").toLowerCase().replace(/^0x/, "");

const solidityTypeName = (type: any): string => {
  switch (type?.tag) {
    case "Int":
      return `${type.signed ? "" : "u"}int${type.bytes ? type.bytes * 8 : ""}`;
    case "String":
    case "Bytes":
    case "Bool":
    case "Address":
    case "Account":
    case "Decimal":
      return type.tag.toLowerCase() + (type.tag === "Bytes" && type.bytes ? type.bytes : "");
    case "Array":
      return `${solidityTypeName(type.entry)}[${type.length ?? ""}]`;
    case "UnknownLabel":
      return type.contents || "";
    case "Struct":
    case "Enum":
    case "Error":
    case "Contract":
      return type.typedef || "";
    case "UserDefined":
      return solidityTypeName(type.actual);
    case "Variadic":
      return "variadic";
    default:
      return "";
  }
};

// Ordered [name, Solidity type] pairs for a function's parameters
const fetchFuncArgs = async (
  accessToken: string,
  address: string,
  func: string,
): Promise<{ contractName: string; funcArgs: [string, AbiType][] }> => {
  const details: any = await getContractDetails(accessToken, address);
  const funcArgs = details?._functions?.[func]?._funcArgs;
  if (!Array.isArray(funcArgs)) {
    throw new Error(`Function ${func} not found on contract ${address}`);
  }
  const result: [string, AbiType][] = funcArgs
    .slice()
    .sort((a, b) => (a?.[1]?.index ?? 0) - (b?.[1]?.index ?? 0))
    .map((entry): [string, AbiType] => [entry?.[0] ?? "", entry?.[1]?.type || {}]);
  const contractName = details._contractName || details.contractName;
  if (!contractName) {
    throw new Error(`Contract name not found for ${address}`);
  }
  return { contractName, funcArgs: result };
};

// Parse a textual transaction arg back to a raw value (strings/arrays/numbers are
// JSON-encoded in transaction args); non-JSON text passes through verbatim
const parseTxArg = (text: string): any => {
  try {
    return JSONBigString.parse(normalizeLegacyEscapes(text));
  } catch {
    return text;
  }
};

// A bytes value is recorded as hex"…", which is not JSON: re-sent as that text it would
// be a string. Hinted as bytes it hashes like the original, whatever its declared width
const parseVariadicArg = (text: string): any => {
  const bytes = /^hex"((?:[0-9a-fA-F]{2})*)"$/.exec(text);
  if (bytes) return { type: "bytes", value: bytes[1] };
  return text.startsWith('"') ? text : parseTxArg(text);
};

const formatArg = (type: AbiType, value: any): any => {
  const typeName = solidityTypeName(type);
  if (value === undefined) {
    throw new StratoError(`Missing ${typeName || "function"} argument`);
  }

  switch (type.tag) {
    case "String":
      return String(value);
    case "Int": {
      // Accepts the node's own integer literal forms, e.g. 20000e18, expanded exactly so
      // either spelling hashes to the same issueId
      const match = /^(-?\d+)(?:[eE](\d{1,2}))?$/.exec(String(value).trim());
      if (!match || (!type.signed && match[1].startsWith("-"))) {
        throw new StratoError(`Invalid ${typeName}: ${value}`);
      }
      return JSONBigNumber.parse((BigInt(match[1]) * 10n ** BigInt(match[2] ?? 0)).toString());
    }
    case "Decimal": {
      const decimal = String(value).trim();
      if (!/^-?(?:\d+(?:\.\d*)?|\.\d+)$/.test(decimal)) {
        throw new StratoError(`Invalid decimal: ${value}`);
      }
      return JSONBigNumber.parse(decimal);
    }
    case "Bool":
      if (typeof value === "boolean") return value;
      if (/^true$/i.test(value)) return true;
      if (/^false$/i.test(value)) return false;
      throw new StratoError(`Invalid bool: ${value}`);
    case "Address":
    case "Account":
    case "Contract": {
      const address = String(value).trim().toLowerCase().replace(/^0x/, "");
      if (!/^[0-9a-f]{1,40}$/.test(address)) {
        throw new StratoError(`Invalid address: ${value}`);
      }
      return `0x${address}`;
    }
    case "Bytes": {
      const bytes = String(value).trim().replace(/^0x/, "");
      if (!/^(?:[0-9a-fA-F]{2})*$/.test(bytes) || (type.bytes && bytes.length !== type.bytes * 2)) {
        throw new StratoError(`Invalid ${typeName}: ${value}`);
      }
      return bytes;
    }
    case "Array": {
      if (!Array.isArray(value)) {
        throw new StratoError(`Invalid ${typeName}: expected an array`);
      }
      if (type.length !== undefined && value.length !== type.length) {
        throw new StratoError(`Invalid ${typeName}: expected ${type.length} values`);
      }
      return value.map((entry) => formatArg(type.entry || {}, entry));
    }
    case "UserDefined":
      return formatArg(type.actual || {}, value);
    case "Enum":
      return /^-?\d+$/.test(String(value).trim())
        ? JSONBigNumber.parse(String(value).trim())
        : value;
    default:
      return value;
  }
};

const hintedArg = (type: AbiType, value: any): any => {
  const typeName = solidityTypeName(type);
  const formattedValue = formatArg(type, value);

  return typeName && type.tag !== "Variadic"
    ? { type: typeName, value: formattedValue }
    : formattedValue;
};

// Submit one contract call, with large integers serialized at full precision
const callTargetFunction = async (
  accessToken: string,
  userAddress: string,
  contractName: string,
  contractAddress: string,
  method: string,
  args: Record<string, any>,
): Promise<{ status: string; hash: string }> => {
  const tx = await buildFunctionTx({
    contractName,
    contractAddress,
    method,
    args,
  }, userAddress, accessToken);

  return postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, tx, {
      transformRequest: [(data) => JSONBigNumber.stringify(data)],
    })
  );
};

type ContractCall = {
  contractName: string;
  contractAddress: string;
  method: string;
  args: Record<string, any>;
};

// The registry call a vote resolves to, whose args it hashes into the issueId
const castVoteCall = (target: string, func: string, typedArgs: any[], registry: string = adminRegistry): ContractCall => ({
  contractName: extractContractName(AdminRegistry),
  contractAddress: registry,
  method: "castVoteOnIssue",
  args: { _func: func, _target: target, _args: typedArgs },
});

// Positional args for the registry's variadic _args, each hinted with the target's
// declared Solidity type: unhinted, the VM infers them instead (a digit-only address
// becomes an int), which changes both the call and its issueId. A variadic parameter
// takes every remaining arg, so its values go flat into _args.
// Enum fields inside struct args must be ordinals: hints don't reach struct fields,
// and only an ordinal hashes to the same issueId as the coerced enum
const governedArgs = (funcArgs: [string, AbiType][], args: any[]): any[] =>
  funcArgs.flatMap(([, type], i) =>
    type.tag === "Variadic"
      ? args.slice(i).map((arg) => hintedArg(type, arg))
      : [hintedArg(type, args[i])]);

// The registry call that runs target.func(args) under governance, given the same named
// args as a direct call: a whitelisted caller executes it at once, an admin's call is
// recorded as their vote. Integers come back JSON-safe (large ones as decimal strings,
// which the node coerces the same way), so it posts like any other function input
export const governedInput = async (
  accessToken: string,
  { contractAddress, method, args }: FunctionInput,
  registry: string = adminRegistry,
): Promise<FunctionInput> => {
  const { funcArgs } = await fetchFuncArgs(accessToken, contractAddress, method);
  const positional = funcArgs.flatMap(([name, type]) =>
    type.tag === "Variadic" ? args[name] ?? [] : [args[name]]);
  const typedArgs = JSONBigString.parse(JSONBigNumber.stringify(governedArgs(funcArgs, positional)));
  return castVoteCall(contractAddress, method, typedArgs, registry);
};

// For a target an account may own: the direct call when its owner is an account, or a
// vote through the owner when that is a registry (its ABI has castVoteOnIssue)
export const ownerInput = async (
  accessToken: string,
  input: FunctionInput,
  owner: string,
): Promise<FunctionInput> => {
  const details: any = await getContractDetails(accessToken, owner);
  return details?._functions?.castVoteOnIssue ? governedInput(accessToken, input, owner) : input;
};

// Resolve an issue into the registry call that creates it, plus its args coerced to
// the target's declared Solidity types, which keeps the issueId aligned across voters
const resolveIssueCall = async (
  accessToken: string,
  target: string,
  func: string,
  args: any[],
): Promise<{ call: ContractCall; typedArgs: any[] }> => {
  const { funcArgs } = await fetchFuncArgs(accessToken, target, func);
  const typedArgs = governedArgs(funcArgs, args);
  return { call: castVoteCall(target, func, typedArgs), typedArgs };
};

// Cirrus indexes a block only once it is mined, so the vote's event trails its receipt
const ISSUE_EVENT_TIMEOUT_MS = 8000;

// The issueId from whichever vote event the transaction emitted, or null if it
// emitted neither — meaning nothing reached the registry
const findIssueIdForTx = async (accessToken: string, hash: string): Promise<string | null> => {
  // The vote already succeeded on chain, so a lookup failure must never fail it
  const firstRow = (event: string) =>
    cirrus
      .get(accessToken, "/" + AdminRegistry + "-" + event, {
        params: { transaction_hash: `eq.${hash}`, limit: "1" },
      })
      .then((res) => res.data?.[0])
      .catch(() => undefined);

  const fetchIssueId = async (): Promise<string | null> => {
    const [created, voted] = await Promise.all([firstRow("IssueCreated"), firstRow("IssueVoted")]);
    return created?.issueId ?? voted?.issueId ?? null;
  };

  return until((issueId) => issueId !== null, fetchIssueId, ISSUE_EVENT_TIMEOUT_MS);
};

// Report the issue the vote landed on, read back from the transaction's events rather
// than assumed, since only an issue the registry recorded exists for others to vote on
export const createIssue = async (
  accessToken: string,
  userAddress: string,
  target: string,
  func: string,
  args: any[],
  requireGovernance = false,
): Promise<{ status: string; hash: string; issueId: string | null; governed: boolean }> => {
  const { call } = await resolveIssueCall(accessToken, target, func, args);
  const { status, hash } = await callTargetFunction(
    accessToken, userAddress, call.contractName, call.contractAddress, call.method, call.args);
  if (requireGovernance && status !== "Success") {
    throw new StratoError(`Governance vote was not finalized (status ${status || "unknown"})`, 409);
  }
  // A wallet signs and submits the transaction after this returns: nothing to look up yet
  const issueId = status === "unsigned" ? null : await findIssueIdForTx(accessToken, hash);
  if (requireGovernance && !issueId) {
    throw new StratoError(`Governance vote transaction ${hash} completed without recording an issue`, 409);
  }

  return { status, hash, issueId, governed: issueId !== null };
};

// Run a call in the node's VM sandbox as userAddress: nothing is signed or committed.
// Forwarded to the node's bloc simulate endpoint, which the UI can't reach
const simulateCall = async (
  accessToken: string,
  userAddress: string,
  call: ContractCall,
  params?: Record<string, unknown>,
): Promise<any> => {
  const body = {
    txs: [{ payload: { ...call, metadata: {} }, type: "FUNCTION" }],
    address: userAddress.replace(/^0x/, ""),
  };
  const response = await bloc.post(accessToken, "/transaction/simulate", body, {
    params,
    // A replayed call's large integers are BigInts (formatArg), which JSON.stringify rejects
    transformRequest: [(data) => JSONBigNumber.stringify(data)],
  });
  const data = response.data;
  return Array.isArray(data) ? data[0] : data;
};

// Dry-run the issue in the node's VM sandbox (nothing is signed or committed), so
// admins can preview its real impact before voting. Always simulated as the
// registry's castVoteOnIssue, since the node derives the issue's `effect` only for
// that method, using the same typed args the live call sends so both agree on the
// issueId.
export const simulateCastVoteOnIssue = async (
  accessToken: string,
  userAddress: string,
  target: string,
  func: string,
  args: any[],
): Promise<any> => {
  const { typedArgs } = await resolveIssueCall(accessToken, target, func, args);
  return simulateCall(accessToken, userAddress, castVoteCall(target, func, typedArgs), { trace: true });
};

// Arguments as the node rendered them into the IssueCreated event. They are not
// strict JSON — structs carry their type name — so fall back to repairing the node's
// own notation when a plain parse does not yield the argument list
const parseIssueEventArgs = (raw: unknown): any[] => {
  if (Array.isArray(raw)) return raw;
  const text = typeof raw === "string" ? raw : JSONBigString.stringify(raw ?? []);
  for (const decode of [normalizeLegacyEscapes, repairStructuredJson]) {
    try {
      const parsed = JSONBigString.parse(decode(text));
      if (Array.isArray(parsed)) return parsed;
    } catch {
      // try the next decoder
    }
  }
  throw new Error(`Could not read the issue's recorded arguments: ${text}`);
};

const sameIssueId = (a: string, b: string): boolean =>
  (a || "").toLowerCase().replace(/^0x/, "") === (b || "").toLowerCase().replace(/^0x/, "");

// A vote that hashes to a different issue has silently opened a new one instead of
// voting, which is the failure this whole flow exists to prevent. Say so loudly rather
// than reporting success. Also serves as the wait for the vote's events to land, which
// callers depend on before refetching the issue lists
const verifyVoteLandedOn = async (
  accessToken: string,
  issueId: string,
  hash: string,
): Promise<void> => {
  const landed = await findIssueIdForTx(accessToken, hash);
  if (landed && !sameIssueId(landed, issueId)) {
    throw new Error(
      `Vote landed on issue ${landed} instead of ${issueId}. A new issue may now be open — ` +
      `check Open Issues before retrying.`);
  }
};

// Whether a second attempt at this vote is safe. The hazard is re-submitting a vote
// that already succeeded: if the first attempt crossed the threshold, _executeIssue
// clears the issue, and an identical submission re-opens it as new — resurrecting an
// already-executed action for someone to vote through again. Refuse the retry unless
// the chain still shows the issue waiting for this admin's vote, and refuse it on an
// unreadable index too, since that is not evidence of anything
const voteStillPending = async (
  accessToken: string,
  issue: any,
  userAddress: string,
): Promise<boolean> => {
  const rows = (event: string, params: Record<string, string>) =>
    cirrus
      .get(accessToken, "/" + AdminRegistry + "-" + event, { params })
      .then((res) => (Array.isArray(res.data) ? res.data : []))
      .catch(() => null);

  const [executed, votes] = await Promise.all([
    rows("IssueExecuted", { issueId: `eq.${issue.issueId}`, select: "issueId,block_number" }),
    rows("votes", { key: `eq.${issue.issueId}` }),
  ]);
  if (executed === null || votes === null) return false;

  // Only an execution at or after this issue's creation retired *this* issue; the same
  // arguments may well have been proposed and executed before
  const createdAt = Number(issue.block_number ?? 0);
  if (executed.some((row: any) => Number(row.block_number ?? 0) >= createdAt)) return false;

  return !votes.some((row: any) => sameAddress(row.value, userAddress));
};

// Vote through the registry's own castVoteOnIssue, with the issue's arguments in its
// variadic slot. The VM infers types there instead of coercing them to the target's
// declared ones, which is what lets values the node can render but not re-parse — an
// enum member, rendered as its ordinal — still reach the same issueId. keccak256 hashes
// an enum as its bare ordinal (rlpEncodeValue: SEnumVal _ _ i -> rlpEncode i), so the id
// is unchanged, and coerceFromInt restores the member on execution
const registryVoteCall = async (accessToken: string, issue: any): Promise<ContractCall> => {
  const { funcArgs } = await fetchFuncArgs(accessToken, issue.target, issue.func);
  const typedArgs = parseIssueEventArgs(issue.args)
    .map((arg, i) => hintedArg(funcArgs[i]?.[1] || {}, arg));
  return castVoteCall(issue.target, issue.func, typedArgs);
};

// What a simulated call would do to this issue: count a vote on it, count a vote that
// opens it anew (it has no current votes: it was executed or dismissed, or a registry
// config change cleared them, since it was proposed), or the reason it is not a vote on
// it at all. Every vote the registry counts emits IssueVoted. Events from other
// contracts, such as a nested multisig the issue would execute, are not this vote
const simulatedVote = (result: any, issueId: string): { reopens: boolean } | { problem: string } => {
  if (result?.status !== "Success") return { problem: result?.error || "its simulation failed" };
  const registryEvent = (name: string) => (result.events ?? [])
    .find((event: any) => event.name === name && sameAddress(event.address, adminRegistry));
  const voted = registryEvent("IssueVoted");
  if (!voted) return { problem: "it would record no vote: this admin has already voted on the issue" };
  if (!sameIssueId(voted.args?.issueId, issueId)) return { problem: `it would vote on issue ${voted.args?.issueId} instead` };
  return { reopens: !!registryEvent("IssueCreated") };
};

type VoteAttempt = { what: string; via: "replay" | "registry"; call: () => Promise<ContractCall> };

// The registry votes that run an issue, in order: the original transaction's decoded
// call sent through the registry, for a transaction its target forwarded the old way
// (which the registry now rejects), its variadic tail flat as the issueId covers it (the
// event renders the tail nested); and the vote rebuilt from the event, for a transaction
// record that does not decode
const registryVoteAttempts = (accessToken: string, issue: any, replay: Promise<ContractCall>): VoteAttempt[] => [
  {
    what: "voting through the registry with the original transaction's arguments",
    via: "registry",
    call: async () => {
      const original = await replay;
      if (sameAddress(original.contractAddress, adminRegistry)) {
        throw new Error("the original transaction already went through the registry");
      }
      // The replay's args are already typed: only its variadic tail is laid out flat
      const { funcArgs } = await fetchFuncArgs(accessToken, original.contractAddress, original.method);
      return castVoteCall(original.contractAddress, original.method, funcArgs.flatMap(([name, type]) =>
        type.tag === "Variadic" ? original.args[name] ?? [] : [original.args[name]]));
    },
  },
  {
    what: "voting through the registry with the issue's recorded arguments",
    via: "registry",
    call: () => registryVoteCall(accessToken, issue),
  },
];

// The first attempt whose simulation is this admin's vote on the issue, so no call that
// would miss it (opening another issue) is ever submitted
const chooseVoteCall = async (
  accessToken: string,
  userAddress: string,
  issue: any,
  attempts: VoteAttempt[],
): Promise<{ call: ContractCall; votedVia: "replay" | "registry" }> => {
  // A vote that opens the issue anew restarts it, which is this vote unless the issue
  // was executed since it was proposed: then it would resurrect a finished action
  const voteProblem = async (call: ContractCall): Promise<string | null> => {
    const vote = simulatedVote(await simulateCall(accessToken, userAddress, call), issue.issueId);
    if ("problem" in vote) return vote.problem;
    if (vote.reopens && !(await voteStillPending(accessToken, issue, userAddress))) {
      return "it would open the issue anew, and the chain does not show it still waiting for this admin's vote";
    }
    return null;
  };

  const problems: string[] = [];
  for (const attempt of attempts) {
    try {
      const call = await attempt.call();
      const problem = await voteProblem(call);
      if (!problem) return { call, votedVia: attempt.via };
      problems.push(`${attempt.what}: ${problem}`);
    } catch (error: any) {
      problems.push(`${attempt.what}: ${error?.message ?? String(error)}`);
    }
  }
  // A conflict with the issue's state, not a server fault: the reason reaches the admin
  throw new StratoError(`No vote reaches this issue (${problems.join("; ")})`, 409);
};

// Cast a vote on an existing issue by replaying the exact transaction that created
// it, so the call hashes to the same issueId instead of opening a new issue.
//
// The replay decodes the node's record of the arguments back into the target's declared
// types, which the node cannot always accept back — a struct array does not survive as
// strict JSON, and an enum comes back as an ordinal where only its member name parses.
// When that happens, fall back to a vote through the registry's castVoteOnIssue, the
// first of registryVoteAttempts that simulates as a vote on this issue. The fallback is
// gated on the chain still showing the vote as pending, so a first attempt that actually
// succeeded is never submitted twice.
export const castVoteOnIssueById = async (
  accessToken: string,
  userAddress: string,
  issueId: string,
): Promise<{ status: string; hash: string; votedVia: "replay" | "registry" }> => {
  const issueResponse = await cirrus.get(accessToken, "/" + AdminRegistry + "-IssueCreated", {
    params: {
      issueId: `eq.${issueId}`,
      limit: "1",
    },
  });
  const issue = issueResponse.data?.[0];
  if (!issue?.transaction_hash) {
    throw new Error("Issue not found");
  }

  const submit = (call: ContractCall) => callTargetFunction(
    accessToken, userAddress, call.contractName, call.contractAddress, call.method, call.args);

  const replayCall = async (): Promise<ContractCall> => {
    const txResponse = await eth.get(accessToken, "/transaction", { params: { hash: issue.transaction_hash } });
    const tx = Array.isArray(txResponse.data) ? txResponse.data[0] : null;
    if (!tx?.funcName || !Array.isArray(tx.args)) {
      throw new Error("Original issue transaction not found");
    }

    // Fixed args are decoded once from the original transaction source. Variadic
    // tails have no ABI types to recover, so each element goes back in the shape the
    // node's inference will type exactly as it did at creation (see parseVariadicArg)
    const { contractName, funcArgs } = await fetchFuncArgs(accessToken, tx.to, tx.funcName);
    const namedArgs = Object.fromEntries(funcArgs.map(([name, type], i) =>
      [name, type.tag === "Variadic" ? tx.args.slice(i).map(parseVariadicArg) : hintedArg(type, parseTxArg(tx.args[i]))]));

    return { contractName, contractAddress: tx.to, method: tx.funcName, args: namedArgs };
  };
  const replay = replayCall();

  // A wallet signs and submits the vote after the request returns, so neither the check
  // that it landed on this issue nor the fallback on a failed replay can run on the real
  // transaction. Both run on simulations instead, the replay first
  if (requestContext.getStore()?.externalSigning) {
    const { call, votedVia } = await chooseVoteCall(accessToken, userAddress, issue, [
      { what: "replaying the original transaction", via: "replay", call: () => replay },
      ...registryVoteAttempts(accessToken, issue, replay),
    ]);
    return { ...(await submit(call)), votedVia };
  }

  // Whether the replay got as far as submitting. A decode that fails before this
  // changed nothing on chain; a failure after it may or may not have
  let replaySubmitted = false;
  const replayOriginalTransaction = async (): Promise<{ status: string; hash: string }> => {
    const call = await replay;
    replaySubmitted = true;
    return submit(call);
  };

  let replayed: { status: string; hash: string } | null = null;
  let replayError: any;
  try {
    replayed = await replayOriginalTransaction();
  } catch (error) {
    replayError = error;
  }

  if (replayed) {
    // Callers refetch the issue lists from Cirrus as soon as this responds, so let the
    // vote's events land first — otherwise those lists read back pre-vote state
    await verifyVoteLandedOn(accessToken, issueId, replayed.hash);
    return { ...replayed, votedVia: "replay" };
  }

  // Retry only a failure that provably left no vote behind: one raised before the
  // transaction was submitted, or a transaction the node reported back as Failure,
  // which SolidVM applies no state for. Anything else — a timeout, a dropped socket, an
  // unreadable result — leaves the outcome unknown, and Cirrus may not have indexed a
  // vote that did land, so the chain check below cannot be trusted to catch it either
  const replayLeftNoVote =
    !replaySubmitted || (replayError instanceof StratoError && replayError.status === 400);
  if (!replayLeftNoVote) throw replayError;

  if (!(await voteStillPending(accessToken, issue, userAddress))) throw replayError;

  console.warn(
    `Replaying issue ${issueId} failed, voting via the registry instead: ${replayError?.message ?? replayError}`);

  let result: { status: string; hash: string };
  try {
    const { call } = await chooseVoteCall(accessToken, userAddress, issue, registryVoteAttempts(accessToken, issue, replay));
    result = await submit(call);
  } catch (error: any) {
    if (error instanceof Error) {
      error.message = `${error.message} (after replaying the original transaction failed: ${replayError?.message ?? replayError})`;
    }
    throw error;
  }

  await verifyVoteLandedOn(accessToken, issueId, result.hash);
  return { ...result, votedVia: "registry" };
};

// Deduplicate issues by issueId, keeping the most recent one based on block_number,
// then sort by block_number descending (newest first)
const latestPerIssue = (rows: any[]): any[] => {
  const issuesMap = new Map();
  rows.forEach((issue: any) => {
    const existingIssue = issuesMap.get(issue.issueId);
    if (!existingIssue ||
        (issue.block_number && existingIssue.block_number &&
         Number(issue.block_number) > Number(existingIssue.block_number))) {
      issuesMap.set(issue.issueId, issue);
    }
  });
  return Array.from(issuesMap.values()).sort((a, b) => {
    if (a.block_number && b.block_number) {
      return Number(b.block_number) - Number(a.block_number);
    }
    return 0;
  });
};

export const getOpenIssues = async (
  accessToken: string,
  page: number = 1,
  limit: number = 10
): Promise<object> => {
  try {
    const response = await cirrus.get(accessToken, "/" + AdminRegistry, {
      params: {
        address: `eq.${adminRegistry}`,
        select: `defaultVotingThresholdBps,admins:${AdminRegistry}-admins(address:value),votes:${AdminRegistry}-votes(issueId:key,voter:value),thresholds:${AdminRegistry}-votingThresholds(target:key,func:key2,threshold:value)`,
        ['votes.value']: 'neq.""',
        ['votes.value->>length']: 'is.null',
      },
    });

    if (response.status !== 200) {
      return {};
    }

    if (!response.data || !Array.isArray(response.data) || response.data.length === 0) {
      return {};
    }

    const { admins: adminsRaw, votes, defaultVotingThresholdBps, thresholds } = response.data[0];
    const admins = adminsRaw.filter((admin: any) => admin.address && admin.address !== 'Unknown'); // remove blank admins

    const issueIds = new Set(votes.map((v: any) => v.issueId));

    // The whole open set is needed to deduplicate and order before slicing, but it is
    // fetched without args, which is over 90% of the payload and is only read for the
    // issues on the requested page
    const indexResponse = await cirrus.get(accessToken, "/" + AdminRegistry + "-IssueCreated", {
      params: {
        issueId: `in.(${[...issueIds].join(',')})`,
        select: 'issueId,block_number',
      },
    });

    const orderedIssues = latestPerIssue(indexResponse?.data || []);
    const pageIssueIds = orderedIssues
      .slice((page - 1) * limit, page * limit)
      .map((issue: any) => issue.issueId);

    const issuesResponse = pageIssueIds.length
      ? await cirrus.get(accessToken, "/" + AdminRegistry + "-IssueCreated", {
          params: {
            issueId: `in.(${pageIssueIds.join(',')})`,
            select: 'issueId,target,func,args,block_number',
          },
        })
      : null;

    return { 
      admins, 
      votes, 
      globalThreshold: defaultVotingThresholdBps, 
      thresholds, 
      issues: latestPerIssue(issuesResponse?.data || []),
      issuesTotal: orderedIssues.length
    };
  } catch (error) {
    return {};
  }
};

export const getExecutedIssues = async (
  accessToken: string,
  page: number = 1,
  limit: number = 10
): Promise<object> => {
  try {
    const offset = (page - 1) * limit;
    // Both queries sort/aggregate the whole table unless they are bounded. block_timestamp
    // is the only usable bound: block_number is stored as text (so range comparisons are
    // lexicographic) and anchoring on id would need a max(id) lookup that costs as much as
    // the sort it replaces. Read off constants so the network-specific window applies.
    const since = new Date(Date.now() - constants.EXECUTED_ISSUES_LOOKBACK_DAYS * DAY_MS)
      .toISOString()
      .slice(0, 10);
    const [executedResponse, executedCountResponse] = await Promise.all([
      cirrus.get(accessToken, "/" + AdminRegistry + "-IssueExecuted", {
        params: {
          select: 'issueId,target,func,args,executor',
          block_timestamp: `gte.${since}`,
          order: 'block_timestamp.desc',
          limit: limit.toString(),
          offset: offset.toString(),
        },
      }),
      cirrus.get(accessToken, "/" + AdminRegistry + "-IssueExecuted", {
        params: {
          select: 'count()',
          block_timestamp: `gte.${since}`,
        },
      }),
    ]);

    const executed = executedResponse?.data || [];
    const executedTotal = executedCountResponse?.data?.[0]?.count || 0;

    return { 
      executed, 
      executedTotal 
    };
  } catch (error) {
    return { executed: [], executedTotal: 0 };
  }
};

export const contractSearch = async (
  accessToken: string,
  search: string,
): Promise<object> => {
  try {
    const accountResponse = await eth.get(accessToken, "/account", {
      params: {
        search
      },
    });

    const storageResponse = await eth.get(accessToken, "/storage", {
      params: {
        search
      },
    });

    if (storageResponse.status !== 200) {
      return {};
    }

    let responseData: any[] = [];

    if (accountResponse.data && Array.isArray(storageResponse.data)) {
      responseData = [ ...responseData, ...accountResponse.data];
    }

    if (storageResponse.data && Array.isArray(storageResponse.data)) {
      responseData = [ ...responseData, ...storageResponse.data];
    }

    return responseData;
  } catch (error) {
    return [];
  }
};

export const getContractDetails = async (
  accessToken: string,
  address: string,
): Promise<object> => {
  address = await validateAddressField("Contract address").validateAsync(address);
  try {
    const response = await bloc.get(accessToken, `/contracts/contract/${address}/details`);

    if (response.status !== 200) {
      return {};
    }

    if (!response.data) {
      return {};
    }

    return response.data;
  } catch (error) {
    return {};
  }
};
