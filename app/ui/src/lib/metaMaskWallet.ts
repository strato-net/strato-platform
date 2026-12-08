import { type Wallet } from "@rainbow-me/rainbowkit";
import { metaMaskWallet as rainbowKitMetaMaskWallet, walletConnectWallet } from "@rainbow-me/rainbowkit/wallets";

// RainbowKit's MetaMask wallet, except in a phone browser that has no MetaMask in
// it. There RainbowKit reaches the MetaMask app through @metamask/sdk, and the
// app's answers to a deposit never arrive back at the page. The same app answers
// over WalletConnect, so there this entry connects through WalletConnect and
// opens the app with MetaMask's own WalletConnect link.
export const metaMaskWallet = (options: Parameters<typeof rainbowKitMetaMaskWallet>[0]): Wallet => {
  const wallet = rainbowKitMetaMaskWallet(options);
  // RainbowKit sets `qrCode` on a desktop without the extension and `installed`
  // where MetaMask is in the page. WalletConnect needs a project id (App.tsx).
  if (wallet.qrCode || wallet.installed || options.projectId === "PROJECT_ID_UNSET") return wallet;
  return {
    ...wallet,
    mobile: { getUri: (uri) => `metamask://wc?uri=${encodeURIComponent(uri)}` },
    // The WalletConnect wallet's own connector, so both entries share RainbowKit's
    // one WalletConnect client. `getWalletConnectConnector` from the package root
    // makes a second one, and WalletConnect then drops the session's subscription
    // as orphaned: requests reach the wallet and its answers never come back.
    createConnector: walletConnectWallet(options).createConnector,
  };
};
