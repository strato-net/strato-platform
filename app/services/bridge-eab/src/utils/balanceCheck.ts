import { cirrus, fetch, relayerStrato } from "./api";
import { config } from "../config";
import { logError } from "./logger";
import { getBAUserAddress } from "../auth";
import { processingIssueService } from "../services/processingIssueService";
import { processingIssue } from "./processingIssues";

const DECIDER_STATE = "0x00000000000000000000000000000000dec1de02";
const GET_IMPL_CONTRACT = "0x56557016"; // getImplContract()
const STRATO_FEE_QUOTE = "0x462d073f"; // stratoFeeQuote() -> (fee, priceVersion, valid)
const ACTIVATION_BLOCK = "0x80faa3d2"; // activationBlock(): legacy USDST fee before it
const BALANCE_OF = "0x70a08231"; // balanceOf(address)

const rpc = (method: string, params: unknown[]) =>
  fetch.post<any>(`${config.api.nodeUrl}/rpc`, { jsonrpc: "2.0", id: 1, method, params });

const ethCall = async (to: string, data: string): Promise<bigint[] | null> => {
  const res = await rpc("eth_call", [{ to, data }, "latest"]);
  if (res?.error) {
    if (/no function for selector/.test(res.error.message || "")) return null;
    throw new Error(`eth_call ${data} failed: ${res.error.message}`);
  }
  const hex = String(res.result || "").replace(/^0x/, "");
  return (hex.match(/.{64}/g) || []).map((word) => BigInt(`0x${word}`));
};

const stratoFee = async (): Promise<{ fee: bigint; valid: boolean } | null> => {
  const impl = await ethCall(DECIDER_STATE, GET_IMPL_CONTRACT);
  if (!impl?.length) return null;
  const router = `0x${impl[0].toString(16).padStart(40, "0")}`;
  const activation = await ethCall(router, ACTIVATION_BLOCK);
  if (activation?.length && activation[0] > BigInt((await rpc("eth_blockNumber", [])).result || "0")) return null;
  const words = await ethCall(router, STRATO_FEE_QUOTE);
  return words && words.length >= 3 ? { fee: words[0], valid: words[2] !== 0n } : null;
};

const balanceOf = async (table: string, contract: string, userAddress: string): Promise<bigint> => {
  const response = await cirrus.get<any[]>(`/${table}`, {
    params: {
      address: `eq.${contract}`,
      key: `eq.${userAddress}`,
      select: 'balance:value::text',
    },
  });
  if (response?.[0]?.balance != null) return BigInt(response[0].balance);
  const words = await ethCall(
    `0x${contract.replace(/^0x/, "")}`,
    `${BALANCE_OF}${userAddress.replace(/^0x/, "").padStart(64, "0")}`,
  );
  if (!words?.length) throw new Error(`Unable to read ${contract} balance for ${userAddress}`);
  return words[0];
};

/**
 * Checks how many contract calls the service account can still pay for (vouchers, then
 * STRATO, then USDST buying STRATO) and records a durable issue below the threshold.
 */
export const checkBalances = async (): Promise<void> => {
  try {
    const [operatorAddress, relayerKey, quote] = await Promise.all([
      getBAUserAddress(),
      relayerStrato.get<{ address: string }>("/key"),
      stratoFee(),
    ]);
    const accounts = [
      { role: "operator", address: operatorAddress },
      { role: "relayer", address: relayerKey.address },
    ].filter((account, index, all) =>
      all.findIndex(other => other.address.toLowerCase() === account.address.toLowerCase()) === index);
    const configurationContext = {
      source: "eab" as const,
      chainId: "strato",
      bridge: config.externalAssetBridge.address!,
      reference: "service-fee-configuration",
      stage: "fee-configuration",
    };
    if (quote && !config.strato.tokenAddress) {
      await processingIssueService.record(configurationContext, {
        issues: [processingIssue("CONFIGURATION", {
          operation: "Set STRATO_TOKEN_ADDRESS for FeeRouter balance monitoring",
        })],
      });
      await Promise.all(accounts.map(({ role, address }) =>
        processingIssueService.resolve({
          source: "eab",
          chainId: "strato",
          bridge: config.externalAssetBridge.address!,
          reference: `${role}-fee-balance`,
          stage: "fee-funding",
          account: address,
        })));
      return;
    }
    await processingIssueService.resolve(configurationContext);

    await Promise.all(accounts.map(async ({ role, address }) => {
      const [voucherBalance, usdstBalance, stratoBalance] = await Promise.all([
        balanceOf('BlockApps-Voucher-_balances', config.voucher.contractAddress, address),
        balanceOf('BlockApps-Token-_balances', config.usdst.address, address),
        config.strato.tokenAddress
          ? balanceOf('BlockApps-Token-_balances', config.strato.tokenAddress, address)
          : 0n,
      ]);
      const voucherTransactions = voucherBalance / config.balance.gasFeeVoucher;
      const stratoTransactions =
        quote?.valid && quote.fee > 0n ? stratoBalance / quote.fee : 0n;
      const usdstTransactions =
        quote && !quote.valid
          ? 0n
          : usdstBalance /
            (quote
              ? config.balance.gasFeeUSDST * 2n
              : config.balance.gasFeeUSDST);
      const totalTransactions =
        voucherTransactions + stratoTransactions + usdstTransactions;
      const fundingContext = {
        source: "eab" as const,
        chainId: "strato",
        bridge: config.externalAssetBridge.address!,
        reference: `${role}-fee-balance`,
        stage: "fee-funding",
        account: address,
      };

      if (totalTransactions <= config.balance.minTransactionsThreshold) {
        const error = `WARNING: ${role} possible transactions (${totalTransactions}) below minimum threshold (${config.balance.minTransactionsThreshold}). Vouchers: ${voucherTransactions}, STRATO: ${Number(stratoBalance) / 1e18} (${stratoTransactions} txs), USDST: ${Number(usdstBalance) / 1e18} (${usdstTransactions} txs)`;
        logError('BalanceChecker', new Error(error));
        await processingIssueService.record(fundingContext, {
          issues: [processingIssue("FUNDING_REQUIRED", {
            account: address,
            available: String(totalTransactions),
            required: String(config.balance.minTransactionsThreshold),
            feeAsset: "Voucher STRATO or USDST",
            units: "transactions",
          })],
        });
      } else {
        await processingIssueService.resolve(fundingContext);
      }
    }));
  } catch (error) {
    logError('BalanceChecker', error as Error);
  }
};
