import assert from "node:assert/strict";
import test from "node:test";
import axios from "axios";
import { cirrus } from "../../utils/appApiHelper";
import { constants } from "../../config/constants";
import * as config from "../../config/config";
import * as oracleHelper from "../helpers/oracle.helper";
import * as rpcConfig from "../../config/rpc.config";
import {
  buildDepositActionCatalog,
  getBridgeableTokens,
  getBridgeTransactions,
  getBridgeTransferContractName,
  getDepositRouterMajor,
  getNetworkConfigs,
  getWithdrawalSummary,
  getWithdrawalCancellation,
  cancelUserWithdrawal,
  validateNativeWithdrawalRoute,
} from "./bridge.service";
import {
  parseNativeBridgeAssets,
  parseNativeLockedBalances,
  parseNativeTokenBridgeConfigs,
  parseBridgeRouteMappings,
  LEGACY_QUERY_CONFIGS,
  getDepositOutcomeIdentity,
  QUERY_CONFIGS,
} from "../helpers/bridge.helper";
import type { BridgeToken } from "@strato/shared-types";

test("network queries read the EAB address initialized after service imports", async (t) => {
  const originalEnv = process.env.EXTERNAL_ASSET_BRIDGE_ADDRESS;
  const originalAddress = config.externalAssetBridge;
  t.after(() => {
    if (originalEnv === undefined) delete process.env.EXTERNAL_ASSET_BRIDGE_ADDRESS;
    else process.env.EXTERNAL_ASSET_BRIDGE_ADDRESS = originalEnv;
    (config as any).externalAssetBridge = originalAddress;
  });
  const chainInfo = {
    enabled: true,
    chainName: "sepolia",
    depositRouter: "1".repeat(40),
    vault: "2".repeat(40),
  };
  t.mock.method(cirrus, "get", async (_token: string, table: string, options: any) => {
    assert.equal(table, "/BlockApps-ExternalAssetBridge-chains");
    assert.equal(options.params.address, `eq.${config.externalAssetBridge}`);
    assert.equal(options.params["value->>enabled"], "eq.true");
    return { data: [{ externalChainId: "11155111", ChainInfo: { ...chainInfo } }] };
  });
  for (const address of ["3".repeat(40), "4".repeat(40)]) {
    process.env.EXTERNAL_ASSET_BRIDGE_ADDRESS = address;
    config.setExternalAssetBridgeConfig("114784819836269");
    assert.equal(constants.externalAssetBridge, address);
    const networks = await getNetworkConfigs("test-token");
    assert.equal(networks.length, 1);
    assert.equal(networks[0].chainInfo.chainName, "sepolia");
    assert.equal(networks[0].chainInfo.depositRouter, `0x${chainInfo.depositRouter}`);
  }
});

const route = (
  id: string,
  externalChainId: string,
  stratoToken: string,
  enabled = true
): BridgeToken => ({
  id,
  routeType: "standard",
  stratoToken,
  stratoTokenName: id,
  stratoTokenSymbol: id,
  externalChainId,
  externalName: id,
  externalToken: `0x${id.padStart(40, "0")}`,
  externalSymbol: id,
  externalDecimals: "18",
  maxPerWithdrawal: "0",
  enabled,
});

test("selects router-scoped deposit identity and transaction metadata", () => {
  assert.match(QUERY_CONFIGS.deposit.selectFields, /depositRouter:key2/);
  assert.match(QUERY_CONFIGS.deposit.selectFields, /depositId:key3/);
  assert.match(
    QUERY_CONFIGS.deposit.selectFields,
    /externalTxHash:value->>externalTxHash/,
  );
});

test("keeps the legacy MercataBridge deposit query on its original keys", () => {
  assert.match(LEGACY_QUERY_CONFIGS.deposit.selectFields, /externalTxHash:key2/);
  assert.doesNotMatch(LEGACY_QUERY_CONFIGS.deposit.selectFields, /key3/);
});

test("correlates action outcomes by router-scoped deposit identity", () => {
  const txHash = "0xabc";
  assert.notEqual(
    getDepositOutcomeIdentity("1", "0x1111111111111111111111111111111111111111", "1", txHash),
    getDepositOutcomeIdentity("1", "0x1111111111111111111111111111111111111111", "2", txHash),
  );
  assert.equal(
    getDepositOutcomeIdentity(undefined, undefined, undefined, txHash),
    txHash,
  );
});

test("builds actions only for eligible routes and configured products", () => {
  const usdc = "0x1111111111111111111111111111111111111111";
  const vault = "0x2222222222222222222222222222222222222222";
  const metal = "0x3333333333333333333333333333333333333333";
  const routes = [
    route("usdc-1", "1", usdc),
    route("usdc-2", "2", usdc),
    route("usdst-1", "1", constants.USDST),
    route("disabled", "1", "0x4444444444444444444444444444444444444444", false),
  ];
  const bridgeActionRoutes = new Map(
    routes.map((item) => [
      [
        item.externalToken?.toLowerCase().replace(/^0x/, ""),
        String(item.externalChainId),
        item.stratoToken.toLowerCase().replace(/^0x/, ""),
      ].join(":"),
      { autoForge: false, autoSave: false, autoRoute: true },
    ])
  );
  const base = {
    routes,
    actionChainIds: new Set(["1"]),
    psmState: {
      mintableToken: constants.USDST,
      mintPaused: false,
      mintConfigs: new Map([
        [usdc.slice(2), { isEnabled: true, maxBalance: "1000", feeBps: "25" }],
      ]),
    },
    saveState: {
      vaultAddress: vault,
      assetAddress: constants.USDST,
      shareSymbol: "saveUSDST",
      projectedExchangeRate: "1000000000000000000",
      totalShares: "1000",
      pricingAssets: "1000",
      maxDeposit: "1000000000000000000",
      paused: false,
    },
    forgeConfigs: {
      payTokens: [{ address: constants.USDST, symbol: "USDST", name: "USDST", imageUrl: "", price: "1" }],
      metals: [{
        address: metal,
        symbol: "GOLDST",
        name: "Gold",
        imageUrl: "",
        isEnabled: true,
        mintCap: "1000",
        feeBps: "50",
        totalMinted: "100",
        price: "2000",
      }],
    },
    bridgeActionRoutes,
  };

  const actions = buildDepositActionCatalog(base);

  assert.equal(actions.length, 4);
  assert.deepEqual(new Set(actions.map(({ action }) => action)), new Set([4]));
  assert.ok(actions.every(({ externalChainIds }) => externalChainIds.join() === "1"));
  assert.ok(actions.filter(({ payToken }) => payToken === usdc).every(({ psmFeeBps }) => psmFeeBps === "25"));
  assert.ok(actions.filter(({ payToken }) => payToken === constants.USDST).every(({ psmFeeBps }) => psmFeeBps === "0"));
  assert.ok(actions.filter(({ id }) => id.startsWith("save-")).every(({ oraclePrice }) => oraclePrice === "1000000000000000000"));

  const pausedPsmActions = buildDepositActionCatalog({
    ...base,
    psmState: { ...base.psmState, mintPaused: true },
  });
  assert.ok(pausedPsmActions.every(({ payToken }) => payToken === constants.USDST));

  const disabledRouteActions = new Map(bridgeActionRoutes);
  const usdcRoute = routes[0];
  disabledRouteActions.set(
    [
      usdcRoute.externalToken?.toLowerCase().replace(/^0x/, ""),
      String(usdcRoute.externalChainId),
      usdcRoute.stratoToken.toLowerCase().replace(/^0x/, ""),
    ].join(":"),
    { autoForge: false, autoSave: false, autoRoute: false }
  );
  const routeDisabledActions = buildDepositActionCatalog({
    ...base,
    bridgeActionRoutes: disabledRouteActions,
  });
  assert.equal(
    routeDisabledActions.filter(({ payToken }) => payToken === usdc).length,
    0
  );

  assert.deepEqual(buildDepositActionCatalog({ ...base, actionChainIds: new Set() }), []);
});

test("parses ExternalAssetBridge route controls", () => {
  const routes = parseBridgeRouteMappings([{
    externalToken: "1111111111111111111111111111111111111111",
    externalChainId: "1",
    targetStratoToken: "2222222222222222222222222222222222222222",
    mappingValue: {
      depositsEnabled: true,
      withdrawalsEnabled: false,
      externalDecimals: "6",
      externalName: "USD Coin",
      externalSymbol: "USDC",
      maxPerWithdrawal: "1000000",
      manualReviewThreshold: "500000",
    },
  }]);

  assert.equal(routes.length, 1);
  assert.equal(routes[0].AssetInfo.enabled, true);
  assert.equal(routes[0].AssetInfo.depositsEnabled, true);
  assert.equal(routes[0].AssetInfo.withdrawalsEnabled, false);
  assert.equal(routes[0].AssetInfo.manualReviewThreshold, "500000");
});

test("adds token-specific native bridge controls to routes", () => {
  const stratoToken = "1111111111111111111111111111111111111111";
  const tokenConfigs = parseNativeTokenBridgeConfigs([{
    key: stratoToken,
    value: {
      depositsDisabled: true,
      withdrawalsDisabled: false,
      maxOutstandingWithdrawal: "100000000000000000000",
    },
  }]);
  const lockedBalances = parseNativeLockedBalances([{
    key: stratoToken,
    lockedBalance: "75000000000000000000",
  }]);
  const routes = parseNativeBridgeAssets([{
    key: stratoToken,
    key2: "1",
    value: {
      enabled: true,
      externalBridge: "2222222222222222222222222222222222222222",
      representationToken: "3333333333333333333333333333333333333333",
      externalName: "Native token",
      externalSymbol: "NATIVE",
      maxPerWithdrawal: "50000000000000000000",
      instantWithdrawalThreshold: "0",
    },
  }], {}, tokenConfigs, lockedBalances);

  assert.equal(routes.length, 1);
  assert.equal(routes[0].AssetInfo.depositsDisabled, true);
  assert.equal(routes[0].AssetInfo.withdrawalsDisabled, false);
  assert.equal(routes[0].AssetInfo.maxOutstandingWithdrawal, "100000000000000000000");
  assert.equal(routes[0].AssetInfo.outstandingWithdrawal, "75000000000000000000");
  assert.equal(routes[0].AssetInfo.remainingOutstandingWithdrawal, "25000000000000000000");
});

test("rejects native withdrawals that are disabled or exceed remaining capacity", () => {
  const nativeRoute: BridgeToken = {
    ...route("native", "1", "0x1111111111111111111111111111111111111111"),
    routeType: "native",
    withdrawalsDisabled: false,
    maxPerWithdrawal: "50000000000000000000",
    maxOutstandingWithdrawal: "100000000000000000000",
    outstandingWithdrawal: "75000000000000000000",
    remainingOutstandingWithdrawal: "25000000000000000000",
  };

  assert.doesNotThrow(() =>
    validateNativeWithdrawalRoute(nativeRoute, "25000000000000000000")
  );
  assert.throws(
    () => validateNativeWithdrawalRoute(nativeRoute, "25000000000000000001"),
    { status: 400, message: /remaining aggregate capacity/ }
  );
  assert.throws(
    () => validateNativeWithdrawalRoute({ ...nativeRoute, withdrawalsDisabled: true }, "1"),
    { status: 400, message: /withdrawals are disabled/ }
  );
});

test("invalid withdrawal input is a 400, not a generic 500", async () => {
  const { validateRequestWithdrawal, validateTransactionType } = await import("../validators/bridge.validators");
  const base = {
    externalChainId: "11155111",
    externalToken: "0x2222222222222222222222222222222222222222",
    stratoToken: "0x1111111111111111111111111111111111111111",
    stratoTokenAmount: "1000",
    externalRecipient: "0x3333333333333333333333333333333333333333",
  };
  assert.doesNotThrow(() => validateRequestWithdrawal(base));
  for (const args of [
    { ...base, externalChainId: "0" },
    { ...base, routeType: "native" },
    { ...base, stratoTokenAmount: "not-a-number" },
    // Raw-integer base units only: a decimal would make downstream BigInt() throw a 500.
    { ...base, stratoTokenAmount: "1.5" },
    { ...base, stratoTokenAmount: "0" },
    undefined,
  ]) assert.throws(() => validateRequestWithdrawal(args), { status: 400 });
  assert.equal(validateTransactionType("deposit"), "deposit");
  assert.throws(() => validateTransactionType("mint"), { status: 400, message: /Invalid transaction type/ });
});

test("uses the saveUSDST vault ABI for native withdrawal approvals", () => {
  const saveUsdstVault = "0x1111111111111111111111111111111111111111";

  assert.equal(
    getBridgeTransferContractName(saveUsdstVault, saveUsdstVault.slice(2)),
    "SaveUSDSTVault"
  );
  assert.equal(
    getBridgeTransferContractName("0x2222222222222222222222222222222222222222", saveUsdstVault),
    "Token"
  );
});

test("withdrawal summary uses normalized route balances with WAD-scaled USD values", async (t) => {
  const nativeBridge = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  const custodyVault = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
  const stratoToken = "1111111111111111111111111111111111111111";
  const user = "2222222222222222222222222222222222222222";
  let decimals = 18;
  let balance = "2000000000000000000";
  let includeHistory = false;
  const price = "3000000000000000000";

  const previousNativeBridge = config.stratoNativeBridge;
  const previousCustodyVault = config.stratoNativeCustodyVault;
  (config as any).stratoNativeBridge = nativeBridge;
  (config as any).stratoNativeCustodyVault = custodyVault;
  t.after(() => {
    (config as any).stratoNativeBridge = previousNativeBridge;
    (config as any).stratoNativeCustodyVault = previousCustodyVault;
  });

  t.mock.method(oracleHelper, "getCompletePriceMap", async () =>
    new Map([[stratoToken, price]])
  );

  t.mock.method(cirrus, "get", async (_token: string, path: string, request?: any) => {
    const params = request?.params || {};

    if (path === "/mapping" || path === `/${constants.ExternalAssetBridge}-routes`
      || path === `/${constants.ExternalAssetBridge}-depositActionConfigs`) {
      return { status: 200, data: [] };
    }

    // An EAB rebase entry on the Native route's own tuple must not apply to it.
    if (path === `/${constants.ExternalAssetBridge}-routeRebaseRequired`) {
      return { status: 200, data: [{ key: "4444444444444444444444444444444444444444", key2: "1", key3: stratoToken, value: true }] };
    }

    if (path === `/${constants.StratoNativeBridge}-autoRouteEnabled`) {
      return { status: 200, data: [{ key: stratoToken, key2: "1", value: true }] };
    }

    if (path === `/${constants.StratoNativeBridge}-assets`) {
      assert.equal(params.address, `eq.${nativeBridge}`);
      return {
        status: 200,
        data: [{
          key: stratoToken,
          key2: "1",
          value: {
            enabled: true,
            externalBridge: "3333333333333333333333333333333333333333",
            representationToken: "4444444444444444444444444444444444444444",
            externalName: "Native Token",
            externalSymbol: "NATIVE",
            maxPerWithdrawal: "0",
            instantWithdrawalThreshold: "0",
          },
        }],
      };
    }

    if (path === `/${constants.StratoNativeBridge}`) {
      return { status: 200, data: [{ depositsPaused: false, withdrawalsPaused: false }] };
    }

    if (
      path === `/${constants.StratoNativeBridge}-tokenBridgeConfigs`
      || path === `/${constants.StratoNativeCustodyVault}-lockedBalance`
    ) {
      return { status: 200, data: [] };
    }

    if (path === `/${constants.Token}`) {
      return {
        status: 200,
        data: [{
          address: stratoToken,
          customDecimals: decimals,
          _name: "Native Token",
          _symbol: "NATIVE",
          status: "2",
          images: [],
        }],
      };
    }

    if (path === `/${constants.PriceOracle}-rebaseFactors`) {
      return { status: 200, data: [{ asset: stratoToken, factor: "2000000000000000000" }] };
    }

    if (path === `/${constants.Token}-_balances`) {
      assert.equal(params.address, `in.(${stratoToken})`);
      assert.equal(params.key, `eq.${user}`);
      return { status: 200, data: [{ address: stratoToken, balance }] };
    }

    if (includeHistory && path === `/${constants.StratoNativeBridge}-withdrawals`) {
      return { data: [{ stratoToken, stratoTokenAmount: String((params["value->>bridgeStatus"] === "eq.3" ? 3n : 1n) * 10n ** BigInt(decimals)) }] };
    }

    if (
      path === `/${constants.MercataBridge}-withdrawals`
      || path === `/${constants.ExternalAssetBridge}-withdrawals`
      || path === `/${constants.StratoNativeBridge}-withdrawals`
    ) {
      return { status: 200, data: [] };
    }

    assert.fail(`Unexpected Cirrus path: ${path}`);
  });

  const summary = await getWithdrawalSummary("access-token", user);

  assert.equal(summary.availableToWithdraw, "6000000000000000000");
  assert.equal(summary.pendingWithdrawals, "0");
  assert.equal(summary.totalWithdrawn30d, "0");

  includeHistory = true;
  for (decimals of [0, 6, 8, 18]) {
    balance = String(2n * 10n ** BigInt(decimals));
    const result = await getWithdrawalSummary("access-token", user);
    assert.equal(result.availableToWithdraw, "6000000000000000000");
    assert.equal(result.pendingWithdrawals, "3000000000000000000");
    assert.equal(result.totalWithdrawn30d, "9000000000000000000");
  }

  // The catalog joins the on-chain auto-route flag onto each route.
  const [route] = await getBridgeableTokens("access-token");
  assert.equal(route.autoRouteEnabled, true);
  assert.equal(route.rebaseFactor, undefined, "the Native bridge does not rebase");
  assert.equal((await getBridgeableTokens("access-token", undefined, "legacy")).find(token => token.routeType === "native")?.rebaseFactor, undefined);
});

const encodeAbiString = (value: string): string => {
  const hex = Buffer.from(value, "utf8").toString("hex");
  const length = value.length.toString(16).padStart(64, "0");
  const padded = hex.padEnd(Math.ceil(Math.max(hex.length, 1) / 64) * 64, "0");
  return `0x${"20".padStart(64, "0")}${length}${padded}`;
};

test("getDepositRouterMajor tries the fallback RPC when the primary returns a JSON-RPC error", async (t) => {
  const upstream = "http://primary.invalid";
  const fallback = "http://fallback.invalid";
  t.mock.method(rpcConfig, "getRpcUpstream", () => ({ upstream, fallback }));

  const calls: string[] = [];
  t.mock.method(axios, "post", (async (url: string) => {
    calls.push(url);
    if (url === upstream) {
      return { data: { jsonrpc: "2.0", id: 1, error: { code: -32000, message: "execution reverted" } } };
    }
    return { data: { jsonrpc: "2.0", id: 1, result: encodeAbiString("3.0.1") } };
  }) as typeof axios.post);

  const major = await getDepositRouterMajor("1", "0x1111111111111111111111111111111111111111");
  assert.equal(major, 3);
  assert.deepEqual(calls, [upstream, fallback]);
});

test("keeps pending and completed withdrawal totals separate across bridge types", async () => {
  const bridge = await import("./bridge.service");
  const oracle = await import("../helpers/oracle.helper");
  const { cirrus } = await import("../../utils/appApiHelper");
  const token = "9".repeat(40);
  const wad = constants.DECIMALS;
  let cancellationStatus = 10;
  const originalRoutes = bridge.getBridgeableTokens;
  const originalPrices = oracle.getCompletePriceMap;
  const originalGet = cirrus.get;
  const originalNativeBridge = Object.getOwnPropertyDescriptor(constants, "stratoNativeBridge")!;
  (bridge as any).getBridgeableTokens = async () => [];
  (oracle as any).getCompletePriceMap = async () => new Map([[token, wad.toString()]]);
  Object.defineProperty(constants, "stratoNativeBridge", { configurable: true, get: () => "8".repeat(40) });
  (cirrus as any).get = async (_accessToken: string, path: string, { params }: any) => {
    if (path === `/${constants.Token}`) {
      assert.equal(params.address, `in.(${token})`);
      assert.match(params.select, /customDecimals/);
      return { data: [{ address: token, customDecimals: 6 }] };
    }
    let amount: bigint;
    if (path === `/${constants.ExternalAssetBridge}-withdrawals`) {
      amount = params["value->>status"] === "eq.4" ? 200n : 100n;
    } else if (path === `/${constants.MercataBridge}-withdrawals`) {
      amount = params["value->>bridgeStatus"] === "eq.3" ? 20n : 10n;
    } else {
      assert.equal(path, `/${constants.StratoNativeBridge}-withdrawals`);
      const filter = params["value->>bridgeStatus"];
      if (filter !== "eq.3") {
        assert.equal(filter, "in.(1,2,10)");
        assert.equal(params["value->>stratoSender"], "eq.user");
        assert.equal(params.address, `eq.${"8".repeat(40)}`);
      }
      amount = filter === "eq.3" ? 2n : 1n + (filter.slice(4, -1).split(",").includes(String(cancellationStatus)) ? 4n : 0n);
    }
    const completed = params["value->>status"] === "eq.4" || params["value->>bridgeStatus"] === "eq.3";
    assert.equal(typeof params.block_timestamp === "string", completed);
    return { data: [{ stratoToken: token, stratoTokenAmount: (amount * 10n ** 6n).toString() }] };
  };
  try {
    const summary = await bridge.getWithdrawalSummary("token", "user");
    assert.equal(summary.pendingWithdrawals, (115n * wad).toString());
    assert.equal(summary.totalWithdrawn30d, (222n * wad).toString());
    assert.equal(summary.availableToWithdraw, "0");
    for (cancellationStatus of [3, 4]) {
      const resolved = await bridge.getWithdrawalSummary("token", "user");
      assert.equal(resolved.pendingWithdrawals, (111n * wad).toString(), "completed or refunded escrow is no longer pending");
    }
  } finally {
    (bridge as any).getBridgeableTokens = originalRoutes;
    (oracle as any).getCompletePriceMap = originalPrices;
    cirrus.get = originalGet;
    Object.defineProperty(constants, "stratoNativeBridge", originalNativeBridge);
  }
});

test("withdrawal listing enriches only the requested page", async (t) => {
  const helper = await import("../helpers/bridge.helper");
  const { getBridgeTransactions } = await import("./bridge.service");
  const originalLegacy = config.mercataBridge;
  const originalNative = config.stratoNativeBridge;
  (config as any).mercataBridge = "";
  (config as any).stratoNativeBridge = "";
  t.after(() => { (config as any).mercataBridge = originalLegacy; (config as any).stratoNativeBridge = originalNative; });
  const rows = [1, 2, 3].map(id => ({ id, block_timestamp: `2026-09-0${id}T00:00:00Z` }));
  t.mock.method(helper, "executeParallelQueries", async () => ({ results: rows, totalCount: 3 }));
  t.mock.method(helper, "enrichTransactionData", async (_token: string, selected: any[]) => {
    assert.deepEqual(selected.map((row: any) => row.id), [2]);
    return selected;
  });
  const page = await getBridgeTransactions("token", "withdrawal", undefined, { offset: "1", limit: "1" });
  assert.equal(page.totalCount, 3);
  assert.deepEqual(page.data.map((row: any) => row.id), [2]);
});

test("Fund and Trade network catalogs query their own bridge contracts", async (t) => {
  const calls: any[] = [];
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    calls.push({ table, params });
    return { data: [{ externalChainId: "1", ChainInfo: { enabled: true, chainName: table.includes("Mercata") ? "Ethereum" : "ethereum", depositRouter: "1".repeat(40) } }] };
  });
  const legacy = await getNetworkConfigs("token", "legacy");
  const external = await getNetworkConfigs("token", "external");
  assert.equal(legacy[0].chainInfo.chainName, "Ethereum");
  assert.equal(external[0].chainInfo.chainName, "ethereum");
  assert.equal(calls[0].table, `/${constants.MercataBridge}-chains`);
  assert.equal(calls[0].params.address, `eq.${constants.mercataBridge}`);
  assert.equal(calls[1].table, `/${constants.ExternalAssetBridge}-chains`);
  assert.equal(calls[1].params.address, `eq.${constants.externalAssetBridge}`);
});

test("legacy catalogs restore default route flags without reading EAB mappings", async (t) => {
  const service = await import("./bridge.service");
  const metadata = await import("../helpers/cirrusHelpers");
  const oracle = await import("./oracle.service");
  const token = "1".repeat(40), alternate = "2".repeat(40), externalToken = "3".repeat(40);
  t.mock.method(metadata, "getTokenMetadata", async () => new Map([
    [token, { name: "Wrapped", symbol: "WRAP", status: "2" }],
    [alternate, { name: "Minted", symbol: "MINT", status: "2" }],
  ]) as any);
  t.mock.method(oracle, "getRebaseFactors", async () => new Map());
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    assert.ok(!table.includes("ExternalAssetBridge"), table);
    if (table === "/mapping") {
      assert.equal(params.address, `eq.${constants.mercataBridge}`);
      assert.equal(params["key->>key2"], "eq.1");
      return { data: [
        { collection_name: "assets", externalToken, externalChainId: "1", mappingValue: { stratoToken: token, enabled: true, externalDecimals: "18" } },
        { collection_name: "assetRouteEnabled", externalToken, externalChainId: "1", targetStratoToken: alternate, mappingValue: true },
      ] };
    }
    return { data: [] };
  });
  const routes = await service.getBridgeableTokens("token", "1", "legacy");
  assert.equal(routes.length, 2);
  assert.equal(routes.find(r => r.stratoToken === `0x${token}`)?.isDefaultRoute, true);
  assert.equal(routes.find(r => r.stratoToken === `0x${alternate}`)?.isDefaultRoute, false);
});

test("legacy actions use save/forge flags and ordinals while Trade uses AUTO_ROUTE", () => {
  const usd = constants.USDST;
  const vault = "2".repeat(40), metal = "3".repeat(40);
  const source = route("source", "1", usd);
  const key = [source.externalToken.replace(/^0x/, ""), "1", usd.replace(/^0x/, "")].join(":");
  const common: any = {
    routes: [source], actionChainIds: new Set(["1"]), psmState: null,
    saveState: { vaultAddress: vault, assetAddress: usd, paused: false, shareSymbol: "saveUSDST", projectedExchangeRate: "1000000000000000000" },
    forgeConfigs: { payTokens: [{ address: usd }], metals: [{ address: metal, isEnabled: true, price: "1", totalMinted: "0", mintCap: "100", feeBps: "0" }] },
    bridgeActionConfig: { saveUsdstVault: vault },
    bridgeActionRoutes: new Map([[key, { autoSave: true, autoForge: true, autoRoute: false }]]),
  };
  assert.deepEqual(buildDepositActionCatalog({ ...common, protocol: "legacy" }).map(a => a.action), [3, 2]);
  assert.deepEqual(buildDepositActionCatalog({ ...common, protocol: "external" }), []);
  common.bridgeActionRoutes.set(key, { autoSave: false, autoForge: false, autoRoute: true });
  assert.deepEqual(buildDepositActionCatalog({ ...common, protocol: "legacy" }), []);
  assert.deepEqual(buildDepositActionCatalog({ ...common, protocol: "external" }).map(a => a.action), [4, 4]);
  common.bridgeActionRoutes.set(key, { autoSave: true, autoForge: false });
  assert.deepEqual(buildDepositActionCatalog({ ...common, protocol: "legacy", bridgeActionConfig: {} }), []);
});

test("withdrawal approval and submission stay on the selected bridge", async (t) => {
  const service = await import("./bridge.service");
  const txBuilder = await import("../../utils/txBuilder");
  const txHelper = await import("../../utils/txHelper");
  let calls: any[] = [];
  t.mock.method(txBuilder, "buildFunctionTx", async (functions: any) => { calls = functions; return {} as any; });
  t.mock.method(txHelper, "postAndWaitForTx", async () => ({ status: "Success", hash: "test" }) as any);
  const params = { externalChainId: "1", externalRecipient: "1".repeat(40), externalToken: "2".repeat(40), stratoToken: "3".repeat(40), stratoTokenAmount: "100" };
  for (const protocol of ["legacy", "external"] as const) {
    await service.requestWithdrawal("token", params, "4".repeat(40), protocol);
    const expected = protocol === "legacy" ? constants.mercataBridge : constants.externalAssetBridge;
    assert.equal(calls[0].args.spender, expected);
    assert.equal(calls[1].contractAddress, expected);
    assert.equal(calls[1].contractName, protocol === "legacy" ? "MercataBridge" : "ExternalAssetBridge");
  }
});

test("scoped history excludes the other bridge, including event and token enrichment", async (t) => {
  const service = await import("./bridge.service");
  let source: "legacy" | "external" = "legacy";
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    const excluded = source === "legacy" ? "ExternalAssetBridge" : "MercataBridge";
    assert.ok(!table.includes(excluded), table);
    if (table === `/${constants.Event}`) {
      assert.equal(params.address, `in.(${[source === "legacy" ? constants.mercataBridge : constants.externalAssetBridge, constants.stratoNativeBridge].filter(Boolean).join(",")})`);
    }
    if (table.endsWith("-deposits") && !table.includes("Native")) {
      if (params.select === "count()") return { data: [{ count: 1 }] };
      return { data: [{ externalChainId: "1", externalTxHash: "hash", depositRouter: "router", depositId: "1",
        DepositInfo: { externalToken: "1".repeat(40), stratoToken: "2".repeat(40), bridgeStatus: "3", ...(source === "external" ? { status: "4" } : {}) } }] };
    }
    return { data: [] };
  });
  for (source of ["legacy", "external"] as const) {
    const history = await service.getBridgeTransactions("token", "deposit", "user", { limit: "5" }, source);
    assert.equal(history.totalCount, 1);
    assert.equal(history.data.length, 1);
    assert.equal((history.data[0] as any).bridgeSource, source);
    assert.equal((history.data[0] as any).DepositInfo.bridgeStatus, "4", "both displays retain Completed semantics");
  }
});


test("native deposit history keeps separate routed outcomes for redemptions sharing an external transaction", async (t) => {
  const { enrichTransactionData } = await import("../helpers/bridge.helper");
  const nativeBridge = "9".repeat(40);
  t.mock.getter(constants, "stratoNativeBridge", () => nativeBridge);
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    if (table !== `/${constants.Event}`) return { data: [] };
    assert.ok(params.address.includes(nativeBridge));
    return { data: [
      { address: nativeBridge, event_name: "AutoRouted", attributes: { depositId: "first", externalTxHash: "shared", finalToken: "4".repeat(40), finalAmount: "99" } },
      { address: nativeBridge, event_name: "DepositActionFallback", attributes: { depositId: "second", externalTxHash: "shared", fallbackToken: "2".repeat(40), fallbackAmount: "100" } },
    ] };
  });
  const result = await enrichTransactionData("token", ["first", "second", "plain"].map(depositId => ({
    depositId, bridgeSource: "native", externalTxHash: "shared", externalChainId: "1",
    DepositInfo: { stratoToken: "2".repeat(40), representationToken: "3".repeat(40), bridgeStatus: "4" },
  })), "deposit", "external");
  assert.deepEqual(result.map(row => row.depositOutcome), ["route", "fallback", "bridge"]);
  assert.deepEqual(result.slice(0, 2).map(row => row.finalAmount), ["99", "100"]);
});

test("legacy On Hold filtering does not change EAB or native status semantics", async (t) => {
  const service = await import("./bridge.service");
  let source: "legacy" | "external" | "all" = "legacy";
  t.mock.getter(constants, "stratoNativeBridge", () => "9".repeat(40));
  const queried = new Set<string>();
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    if (table.endsWith("-deposits")) {
      queried.add(table);
      if (table.includes("MercataBridge")) {
        assert.equal(params["value->>bridgeStatus"], source === "legacy" ? "eq.6" : "eq.-1");
      } else if (table.includes("StratoNativeBridge")) {
        assert.equal(params["value->>bridgeStatus"], "eq.8");
      } else if (table.includes("ExternalAssetBridge")) {
        assert.notEqual(source, "legacy");
        assert.equal(params["value->>status"], "eq.6");
      }
      if (params.select === "count()") return { data: [{ count: 0 }] };
    }
    return { data: [] };
  });
  for (source of ["legacy", "external", "all"] as const) {
    await service.getBridgeTransactions("token", "deposit", "user", { "value->>bridgeStatus": "eq.6" }, source);
  }
  assert(queried.has(`/${constants.MercataBridge}-deposits`));
  assert(queried.has(`/${constants.ExternalAssetBridge}-deposits`));
  assert(queried.has(`/${constants.StratoNativeBridge}-deposits`));
});

test("withdrawal status groups map to each bridge's stored statuses", async (t) => {
  t.mock.getter(constants, "stratoNativeBridge", () => "9".repeat(40));
  const filters = new Map<string, Set<string>>();
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    if (table.endsWith("-withdrawals")) {
      const status = params["value->>status"] || params["value->>bridgeStatus"];
      if (!filters.has(table)) filters.set(table, new Set());
      filters.get(table)!.add(status);
      if (params.select === "count()") return { data: [{ count: 0 }] };
    }
    return { data: [] };
  });

  for (const status of ["in.(1,2,3,10)", "in.(4,5,6,7)"]) {
    await getBridgeTransactions("token", "withdrawal", "user", { "value->>bridgeStatus": status }, "all");
  }

  assert.deepEqual(filters.get(`/${constants.ExternalAssetBridge}-withdrawals`), new Set(["in.(1,2,3,10)", "in.(4,5,6,7)"]));
  assert.deepEqual(filters.get(`/${constants.MercataBridge}-withdrawals`), new Set(["in.(1,2)", "in.(3,4)"]));
  assert.deepEqual(filters.get(`/${constants.StratoNativeBridge}-withdrawals`), new Set(["in.(1,2,10)", "in.(3,4)"]), "native cancellation-pending stays in the incomplete group");
});

test("native deposit refunds normalize pending/completed states and expose the confirmed return hash", async t => {
  const service = await import("./bridge.service");
  const helpers = await import("../helpers/bridge.helper");
  t.mock.getter(constants, "stratoNativeBridge", () => "9".repeat(40));
  const id = "a".repeat(64), refundHash = "b".repeat(64);
  let rawStatus = "7";
  t.mock.method(helpers, "enrichTransactionData", async (_token: string, rows: any[]) => rows);
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    if (table.endsWith("StratoNativeBridge-deposits")) {
      if (params.select === "count()") return { data: [{ count: 1 }] };
      return { data: [{ key: id, value: { bridgeStatus: rawStatus, externalChainId: "1", externalTxHash: "c".repeat(64) }, block_timestamp: "2026-09-30T00:00:00Z" }] };
    }
    if (table.endsWith("StratoNativeBridge-depositRefundTransactions")) {
      assert.equal(params.address, `eq.${"9".repeat(40)}`); assert.equal(params.key, `in.(${id})`);
      return { data: [{ key: id, value: refundHash }] };
    }
    return { data: params.select === "count()" ? [{ count: 0 }] : [] };
  });
  const pending = await service.getBridgeTransactions("token", "deposit", "user", {}, "external");
  assert.equal(pending.data[0].DepositInfo?.bridgeStatus, "8");
  assert.equal(pending.data[0].refundTxHash, undefined);
  rawStatus = "8";
  const complete = await service.getBridgeTransactions("token", "deposit", "user", {}, "external");
  assert.equal(complete.data[0].DepositInfo?.bridgeStatus, "6");
  assert.equal(complete.data[0].refundTxHash, `0x${refundHash}`);
});

test("user cancellation reads stored ownership and policy, and fails closed on missing data", async t => {
  const address = "a".repeat(40), user = "b".repeat(40);
  t.mock.getter(constants, "externalAssetBridge", () => address);
  t.mock.getter(constants, "stratoNativeBridge", () => address);
  let state = "1", native = false, missingDelay = false, deadline = "1";
  t.mock.method(cirrus, "get", async (_token: string, table: string, { params }: any) => {
    assert.equal(params.address, `eq.${address}`);
    if (table === "/storage") return { data: [{ data: missingDelay ? {} : { WITHDRAWAL_ABORT_DELAY: "172800" } }] } as any;
    assert.equal(table, "/mapping");
    assert.equal(params["key->>key"], "eq.17");
    return { data: [{ value: params.collection_name === "eq.withdrawalManualReviews" ? { approvalDeadline: deadline }
      : { stratoSender: user, requestedAt: "1", [native ? "bridgeStatus" : "status"]: state } }] } as any;
  });
  assert.equal((await getWithdrawalCancellation("token", "external", "17", user)).eligible, true);
  await assert.rejects(getWithdrawalCancellation("token", "external", "17", address), /not found/);
  await assert.rejects(getWithdrawalCancellation("token", "external", "17 or true", user), /Invalid/);
  missingDelay = true;
  await assert.rejects(getWithdrawalCancellation("token", "external", "17", user), /timing is unavailable/);
  missingDelay = false; state = "2"; deadline = String(Math.floor(Date.now() / 1000) + 3600);
  assert.equal((await getWithdrawalCancellation("token", "external", "17", user)).eligible, false);
  deadline = "1";
  assert.equal((await getWithdrawalCancellation("token", "external", "17", user)).eligible, true);
  for (const status of ["3", "4", "6", "7"]) {
    state = status;
    assert.equal((await getWithdrawalCancellation("token", "external", "17", user)).eligible, false);
    await assert.rejects(cancelUserWithdrawal("token", "external", "17", user), /entered processing/);
  }
  native = true; state = "2";
  const pending = await getWithdrawalCancellation("token", "native", "17", user);
  assert.equal(pending.eligible, true);
  assert.equal(pending.requestOnly, true);
  state = "10";
  assert.equal((await getWithdrawalCancellation("token", "native", "17", user)).eligible, false);
});

 test("recent withdrawals bound and order each source query before merging", async (t) => {
  const previous = Object.getOwnPropertyDescriptor(constants, "stratoNativeBridge")!;
  Object.defineProperty(constants, "stratoNativeBridge", { configurable: true, get: () => "1".repeat(40) });
  t.after(() => Object.defineProperty(constants, "stratoNativeBridge", previous));
  let dataQueries = 0;
  t.mock.method(cirrus, "get", async (_token: string, _table: string, options: any) => {
    const params = options.params;
    if (params.select.includes("count()")) return { data: [{ count: 0 }] };
    dataQueries++;
    assert.equal(params.limit, "5");
    assert.equal(params.order, "block_timestamp.desc");
    assert.equal(params["value->>stratoSender"], `eq.${"2".repeat(40)}`);
    return { data: [] };
  });
  const result = await getBridgeTransactions("test", "withdrawal", "2".repeat(40), { limit: "5", offset: "0", order: "block_timestamp.desc" });
  assert.ok(dataQueries >= 2);
  assert.deepEqual(result, { data: [], totalCount: 0 });
});

test("bridge history forwards only allowlisted filters and keeps its own bridge and user filters", async (t) => {
  const helper = await import("../helpers/bridge.helper");
  const { getBridgeTransactions } = await import("./bridge.service");
  const originalLegacy = config.mercataBridge;
  const originalNative = config.stratoNativeBridge;
  (config as any).mercataBridge = "";
  (config as any).stratoNativeBridge = "";
  t.after(() => { (config as any).mercataBridge = originalLegacy; (config as any).stratoNativeBridge = originalNative; });
  const queries: Array<Record<string, string>> = [];
  t.mock.method(helper, "executeParallelQueries", async (_token: string, _config: unknown, data: Record<string, string>, count: Record<string, string>) => {
    queries.push(data, count);
    return { results: [], totalCount: 0 };
  });
  await getBridgeTransactions("token", "withdrawal", "user", {
    address: "eq.other", "value->>stratoSender": "eq.victim", or: "(id.gt.0)", select: "*", order: "id.desc",
    limit: "abc", offset: "-1", "value->>stratoToken": "neq.abc,id.gt.0", "value->>bridgeStatus": "eq.4", "value->>externalChainId": "eq.1",
  });
  const filters = {
    "value->>externalChainId": "eq.1", "value->>status": "eq.4",
    address: `eq.${config.externalAssetBridge}`, "value->>stratoSender": "eq.user",
  };
  assert.deepEqual(queries[0], { select: queries[0].select, ...filters, order: "block_timestamp.desc", limit: "10000" });
  assert.deepEqual(queries[1], { ...filters, select: "count()" });
  await getBridgeTransactions("token", "deposit", "user", { key: "eq.1", limit: "5", offset: "5", order: "block_timestamp.asc", "value->>bridgeStatus": "in.(1,2)" });
  assert.deepEqual(queries[2], {
    select: queries[2].select, key: "eq.1", "value->>status": "in.(1,2)",
    address: `eq.${config.externalAssetBridge}`, "value->>stratoRecipient": "eq.user", order: "block_timestamp.asc", limit: "10",
  });
  await getBridgeTransactions("token", "deposit", "user", { limit: "999999999", offset: "5" });
  assert.equal(queries[4].limit, "10000", "no source is asked for more than 10,000 rows");
});
