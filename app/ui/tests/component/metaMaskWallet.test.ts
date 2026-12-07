// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import { sepolia } from "viem/chains";
import { metaMaskWallet } from "@/lib/metaMaskWallet";

/**
 * The MetaMask wallet entry of src/lib/metaMaskWallet: which connection each
 * environment gets, and what the MetaMask Connect one asks the wallet for.
 * Only the MetaMask Connect library is replaced.
 */

const PHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/131.0 Mobile/15E148 Safari/604.1";
const ACCOUNT = "0xdbdb07a156d20e8b463dcd381461f8564f3bb6cd";
const STRATO = { ...sepolia, id: 2 ** 60, name: "STRATO" };

const client = vi.hoisted(() => ({
  accounts: [] as string[],
  connect: vi.fn(),
  getChainId: vi.fn(),
}));
const createEVMClient = vi.hoisted(() => vi.fn(async () => client));
vi.mock("@metamask/connect-evm", () => ({ createEVMClient }));

const onPhone = () => vi.spyOn(navigator, "userAgent", "get").mockReturnValue(PHONE);
const connectorOf = (wallet: ReturnType<typeof metaMaskWallet>) =>
  wallet.createConnector({ rkDetails: {} } as never)({ chains: [sepolia, STRATO], emitter: { emit: vi.fn() } } as never);

afterEach(() => {
  vi.restoreAllMocks();
  vi.clearAllMocks();
  delete (window as { ethereum?: unknown }).ethereum;
});

describe("MetaMask wallet entry", () => {
  it("connects through MetaMask Connect in a phone browser with no MetaMask in it", async () => {
    onPhone();
    client.connect.mockResolvedValue({ accounts: [ACCOUNT], chainId: "0xaa36a7" });
    client.getChainId.mockReturnValue("0xaa36a7");

    const wallet = metaMaskWallet({ projectId: "test" });
    const connector = connectorOf(wallet);
    const connected = await connector.connect();

    expect(wallet.mobile).toBeUndefined();
    expect(connector.type).toBe("metaMask");
    expect(connected).toEqual({ accounts: ["0xDbdB07A156D20E8B463Dcd381461F8564f3bB6cD"], chainId: sepolia.id });
  });

  it("asks MetaMask for every network it can encode, at connect", async () => {
    onPhone();
    client.connect.mockResolvedValue({ accounts: [ACCOUNT], chainId: "0xaa36a7" });
    client.getChainId.mockReturnValue("0xaa36a7");

    await connectorOf(metaMaskWallet({ projectId: "test" })).connect();

    expect(Object.keys(createEVMClient.mock.calls[0][0].api.supportedNetworks)).toEqual(["0xaa36a7"]);
    expect(client.connect).toHaveBeenCalledWith({ chainIds: ["0xaa36a7"] });
  });

  it("keeps RainbowKit's connection when MetaMask is in the page", () => {
    onPhone();
    (window as { ethereum?: unknown }).ethereum = { isMetaMask: true };

    expect(metaMaskWallet({ projectId: "test" }).mobile?.getUri).toBeTypeOf("function");
  });

  it("keeps RainbowKit's connection on a desktop", () => {
    expect(metaMaskWallet({ projectId: "test" }).qrCode?.getUri).toBeTypeOf("function");
  });
});
