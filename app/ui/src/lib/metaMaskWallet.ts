import { ChainNotConfiguredError, createConnector } from "wagmi";
import { type Wallet, type WalletDetailsParams } from "@rainbow-me/rainbowkit";
import { metaMaskWallet as rainbowKitMetaMaskWallet } from "@rainbow-me/rainbowkit/wallets";
import type { EIP1193Provider, MetamaskConnectEVM } from "@metamask/connect-evm";
import {
  type RpcError,
  getAddress,
  numberToHex,
  SwitchChainError,
  UserRejectedRequestError,
  withRetry,
  withTimeout,
} from "viem";

// MetaMask as a separate app, on MetaMask Connect (@metamask/connect-evm), which
// replaces the retired @metamask/sdk that RainbowKit's MetaMask wallet connects
// with. Adapted from the MetaMask connector of @wagmi/connectors 8, which needs
// wagmi 3. The library brings the MetaMask app to the front itself, for the
// connection and for every request that needs an approval.
function metaMaskConnectConnector(walletDetails: WalletDetailsParams, dapp: { name: string; url: string }) {
  let client: Promise<MetamaskConnectEVM> | undefined;

  return createConnector<EIP1193Provider>((config) => {
    // A STRATO network id can exceed the safe integer range, which neither viem
    // nor MetaMask can encode.
    const chains = config.chains.filter((chain) => Number.isSafeInteger(chain.id));

    const getAccounts = async () => (await getClient()).accounts.map((account) => getAddress(account));

    const getClient = () =>
      (client ??= import("@metamask/connect-evm").then(({ createEVMClient }) =>
        createEVMClient({
          dapp,
          api: {
            supportedNetworks: Object.fromEntries(
              chains.map((chain) => [numberToHex(chain.id), chain.rpcUrls.default.http[0]]),
            ),
          },
          analytics: { enabled: false },
          skipAutoAnnounce: true,
          eventHandlers: {
            accountsChanged: (accounts) =>
              config.emitter.emit("change", { accounts: accounts.map((account) => getAddress(account)) }),
            chainChanged: (chainId) => config.emitter.emit("change", { chainId: Number(chainId) }),
            connect: async ({ chainId }) => {
              const accounts = await getAccounts();
              if (accounts.length) config.emitter.emit("connect", { accounts, chainId: Number(chainId) });
            },
            disconnect: () => config.emitter.emit("disconnect"),
          },
        }),
      ));

    return {
      id: "metaMaskSDK",
      name: "MetaMask",
      rdns: ["io.metamask", "io.metamask.mobile"],
      type: "metaMask",
      ...walletDetails,

      async connect({ chainId, isReconnecting, withCapabilities } = {}) {
        const instance = await getClient();
        try {
          let accounts = isReconnecting ? await getAccounts().catch(() => []) : [];
          if (!accounts.length) {
            const result = await instance.connect({ chainIds: chains.map((chain) => numberToHex(chain.id)) });
            accounts = result.accounts.map((account) => getAddress(account));
          }

          let currentChainId = await this.getChainId();
          if (chainId && currentChainId !== chainId) {
            const chain = await this.switchChain!({ chainId }).catch((error: RpcError) => {
              if (error.code === UserRejectedRequestError.code) throw error;
              return { id: currentChainId };
            });
            currentChainId = chain.id;
          }

          return {
            accounts: (withCapabilities
              ? accounts.map((address) => ({ address, capabilities: {} }))
              : accounts) as never,
            chainId: currentChainId,
          };
        } catch (err) {
          const error = err as RpcError;
          if (error.code === UserRejectedRequestError.code) throw new UserRejectedRequestError(error);
          throw error;
        }
      },

      async disconnect() {
        await (await getClient()).disconnect();
      },

      getAccounts,

      async getChainId() {
        const chainId = (await getClient()).getChainId();
        return chainId ? Number(chainId) : chains[0].id;
      },

      async getProvider() {
        return (await getClient()).getProvider();
      },

      async isAuthorized() {
        try {
          // The session MetaMask Connect restores on page load may not hold its
          // accounts yet when wagmi asks.
          const timeout = 10;
          const accounts = await withRetry(
            () =>
              withTimeout(
                async () => {
                  const restored = await getAccounts();
                  if (!restored.length) throw new Error("try again");
                  return restored;
                },
                { timeout },
              ),
            { delay: timeout + 1, retryCount: 3 },
          );
          return accounts.length > 0;
        } catch {
          return false;
        }
      },

      async switchChain({ addEthereumChainParameter, chainId }) {
        const chain = chains.find(({ id }) => id === chainId);
        if (!chain) throw new SwitchChainError(new ChainNotConfiguredError());

        const hexChainId = numberToHex(chainId);
        try {
          await (await getClient()).switchChain({
            chainId: hexChainId,
            chainConfiguration: {
              blockExplorerUrls: addEthereumChainParameter?.blockExplorerUrls
                ? [...addEthereumChainParameter.blockExplorerUrls]
                : chain.blockExplorers?.default.url
                  ? [chain.blockExplorers.default.url]
                  : undefined,
              chainId: hexChainId,
              chainName: addEthereumChainParameter?.chainName ?? chain.name,
              iconUrls: addEthereumChainParameter?.iconUrls,
              nativeCurrency: addEthereumChainParameter?.nativeCurrency ?? chain.nativeCurrency,
              rpcUrls: addEthereumChainParameter?.rpcUrls
                ? [...addEthereumChainParameter.rpcUrls]
                : [...chain.rpcUrls.default.http],
            },
          });
          return chain;
        } catch (err) {
          const error = err as RpcError;
          if (error.code === UserRejectedRequestError.code) throw new UserRejectedRequestError(error);
          throw new SwitchChainError(error);
        }
      },

      onAccountsChanged() {},
      onChainChanged() {},
      onDisconnect() {},
    };
  });
}

// RainbowKit's MetaMask wallet, except in a phone browser that has no MetaMask in
// it, the one place where it connects through the retired @metamask/sdk.
export const metaMaskWallet = (options: Parameters<typeof rainbowKitMetaMaskWallet>[0]): Wallet => {
  const wallet = rainbowKitMetaMaskWallet(options);
  const metaMaskInPage = (window as { ethereum?: { isMetaMask?: boolean } }).ethereum?.isMetaMask;
  if (metaMaskInPage || !/Android|iPhone|iPad|iPod/i.test(navigator.userAgent)) return wallet;

  const dapp = {
    name: options.walletConnectParameters?.metadata?.name ?? window.location.hostname,
    url: window.location.origin,
  };
  return {
    ...wallet,
    mobile: undefined,
    createConnector: (walletDetails) => metaMaskConnectConnector(walletDetails, dapp),
  };
};
