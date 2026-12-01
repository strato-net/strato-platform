import { eth, strato } from "../../utils/appApiHelper";
import { buildFunctionTx } from "../../utils/txBuilder";
import { postAndWaitForTx } from "../../utils/txHelper";
import { StratoPaths } from "../../config/constants";
import { airdropClaimAddress } from "../../config/config";
import { StratoError } from "../../errors";
import type { AirdropView } from "@strato/shared-types";

// The claim contract (SnapshotClaim) was deployed by a plain account, so it has no Cirrus
// tables, and eth_call of its address-keyed getters returns 0 on current nodes. Its values
// are read from the node's storage API instead: one key per request, no row for an unwritten slot.
const stored = async (accessToken: string, key: string): Promise<string | undefined> => {
  const { data } = await eth.get(accessToken, "/storage", { params: { address: airdropClaimAddress, key } });
  if (!Array.isArray(data)) throw new Error(`Airdrop storage read of ${key} failed`);
  return data[0]?.value;
};

// seal() sets the deadline once and nothing changes it, so it is read only until it is set.
let sealedDeadline = 0;
const getDeadline = async (accessToken: string): Promise<number> => {
  if (!sealedDeadline) sealedDeadline = Number((await stored(accessToken, "deadline")) ?? 0);
  return sealedDeadline;
};

export const getAirdrop = async (accessToken: string, address?: string): Promise<AirdropView> => {
  const deadline = airdropClaimAddress ? await getDeadline(accessToken) : 0;
  // Storage keys take the account as 40 lowercase hex; anything else is no identity.
  const account = (address || "").replace(/^0x/i, "").toLowerCase();
  if (!deadline || !/^[0-9a-f]{40}$/.test(account)) {
    return { deadline, account: null, allocation: "0", claimed: false };
  }
  const [allocation, claimed] = await Promise.all([
    stored(accessToken, `allocation[${account}]`),
    stored(accessToken, `claimed[${account}]`),
  ]);
  return { deadline, account, allocation: allocation ?? "0", claimed: claimed === "true" };
};

// Claims as the request's identity (vault key or external wallet), which pays the network fee.
// Nothing is checked here: the contract's own reverts say why a claim cannot go through.
export const claimAirdrop = async (
  accessToken: string,
  userAddress: string
): Promise<{ status: string; hash: string }> => {
  if (!airdropClaimAddress) {
    throw new StratoError("Airdrop is not configured", 503);
  }
  const builtTx = await buildFunctionTx({
    contractName: "SnapshotClaim",
    contractAddress: airdropClaimAddress,
    method: "claim",
    args: {},
  }, userAddress, accessToken);

  return await postAndWaitForTx(accessToken, () =>
    strato.post(accessToken, StratoPaths.transactionParallel, builtTx)
  );
};
