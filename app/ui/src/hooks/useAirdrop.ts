import { keepPreviousData, useQuery } from "@tanstack/react-query";
import type { AirdropView } from "@strato/shared-types";
import { api } from "@/lib/axios";
import { useUser } from "@/context/UserContext";

export const airdropQueryKey = (userAddress: string | null) => ["airdrop", userAddress];

/**
 * The airdrop for the resolved identity (vault address, or the connected wallet for which
 * axios sends X-Wallet-Address); a guest gets the deadline alone.
 */
export function useAirdrop() {
  const { userAddress } = useUser();
  return useQuery({
    queryKey: airdropQueryKey(userAddress),
    queryFn: async ({ signal }) => (await api.get<AirdropView>("/airdrop", { signal })).data,
    staleTime: 30_000,
    retry: 1,
    // The deadline is the same for every account, so the tab stays in place while the identity changes.
    placeholderData: keepPreviousData,
  });
}
