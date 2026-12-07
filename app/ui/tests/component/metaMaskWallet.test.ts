// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import { metaMaskWallet } from "@/lib/metaMaskWallet";

/**
 * The MetaMask wallet entry of src/lib/metaMaskWallet: which connection each
 * environment gets. Only RainbowKit's WalletConnect wallet is replaced.
 */

const PHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/131.0 Mobile/15E148 Safari/604.1";
const PAIRING = "wc:7f6e504b@2?relay-protocol=irn&symKey=587d5484";

const walletConnect = vi.hoisted(() => ({ connector: () => () => ({}), wallet: vi.fn() }));
vi.mock("@rainbow-me/rainbowkit/wallets", async (original) => ({
  ...(await original<typeof import("@rainbow-me/rainbowkit/wallets")>()),
  walletConnectWallet: walletConnect.wallet.mockReturnValue({ createConnector: walletConnect.connector }),
}));

const onPhone = () => vi.spyOn(navigator, "userAgent", "get").mockReturnValue(PHONE);

afterEach(() => {
  vi.restoreAllMocks();
  walletConnect.wallet.mockClear();
  delete (window as { ethereum?: unknown }).ethereum;
});

describe("MetaMask wallet entry", () => {
  it("connects with the WalletConnect wallet's connector in a phone browser with no MetaMask in it", () => {
    onPhone();
    const options = { projectId: "test" };

    const wallet = metaMaskWallet(options);

    expect(wallet.createConnector).toBe(walletConnect.connector);
    expect(walletConnect.wallet).toHaveBeenCalledWith(options);
    expect(wallet.mobile?.getUri?.(PAIRING)).toBe(
      "metamask://wc?uri=wc%3A7f6e504b%402%3Frelay-protocol%3Dirn%26symKey%3D587d5484",
    );
  });

  it("keeps RainbowKit's connection where WalletConnect has no project id", () => {
    onPhone();

    const wallet = metaMaskWallet({ projectId: "PROJECT_ID_UNSET" });

    expect(wallet.createConnector).not.toBe(walletConnect.connector);
    expect(wallet.mobile?.getUri?.(PAIRING)).toBe(PAIRING);
  });

  it("keeps RainbowKit's connection when MetaMask is in the page", () => {
    onPhone();
    (window as { ethereum?: unknown }).ethereum = { isMetaMask: true };

    const wallet = metaMaskWallet({ projectId: "test" });

    expect(wallet.createConnector).not.toBe(walletConnect.connector);
    expect(wallet.mobile?.getUri?.(PAIRING)).toBe(PAIRING);
  });

  it("keeps RainbowKit's connection on a desktop", () => {
    const wallet = metaMaskWallet({ projectId: "test" });

    expect(wallet.qrCode?.getUri(PAIRING)).toBe(`https://metamask.app.link/wc?uri=${encodeURIComponent(PAIRING)}`);
    expect(wallet.mobile?.getUri).toBeUndefined();
  });
});
