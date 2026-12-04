## Learned User Preferences

- Prefer the simplest possible approach; keep code lean and minimal; never touch files outside the task scope; prefer stepwise implementation for multi-step work
- Do not over-explain or repeat analysis already provided; answer the actual question directly; "clean lean clinical" means no redundancy, no dead code, no unnecessary abstractions; extract large presentational blocks into separate components when files grow big
- Self-review every diff line before presenting; never modify existing comments, formatting, or unrelated code; preserve step-flow comments and section headers during refactors
- When asked to "figure it out yourself," read env files and configs autonomously; verify contract addresses, oracle addresses, and data shapes from code or Cirrus (never fabricate); test endpoints with real auth tokens from `.env`; call Cirrus/backend endpoints with `curl` to verify data before claiming things work
- Put interfaces, types, and constants in canonical locations (types file, config index) not inline in service files; helper functions should only build params and parse results with all Cirrus/API calls in the service layer; avoid creating new files when an existing one is the right home
- Ask for approval before making design-level decisions (e.g., sum vs max for bonus percentages); when asked to push, push only the specific files requested
- ALWAYS stage and commit `BUILD_METADATA` — it must be included in every commit, no exceptions
- Remove debug logs immediately after confirming a fix; reuse existing shared functions and constants (e.g. WAD, `truncateDecimals` from `numberUtils`) instead of redefining locally; trace actual backend/service and contract code before assuming fees, data shapes, or tx costs from frontend constants alone
- Do not nest `<Link>` or `<a>` inside a parent `<button>`; use click + `stopPropagation` + router `navigate` for nested actions (e.g. yield line on a selectable card)
- PR descriptions should be short summaries (2-3 bullets), not long write-ups; never mention Cursor or AI tools in PRs/issues; follow mockups closely and match layout, styling, and behavior exactly; when the user says "like the mockup" they mean pixel-level fidelity
- Tab switches use true crossfades (both panels rendered, opacity toggle); network/data switches should NOT animate -- just swap data in place; skeleton loaders only for genuinely async first-loads, never for cached data; data must be ready before animation starts; hide scrollbars with CSS when users want no visible track, not by forcing `overflow-hidden` if the area must still scroll
- When adding derived/weighted APY sources or new computations, fold them into existing loops and widen existing Cirrus selects rather than adding extra passes or extra API calls; avoid unnecessary `useEffect` and prefer derived state, event handlers, or `useMemo`; user explicitly dislikes effect-heavy code

## Consensus and language compatibility exceptions (STRICT)

- Never add or broaden an exception to SolidVM or native compiler language rules merely to make historical chain replay or sync succeed without first discussing it with the user and obtaining explicit approval.
- This includes accepting incorrect return types, bypassing validation, and preserving buggy historical behavior through special execution paths. Authorization to implement a feature, fix a bug, or run sync tests does not authorize these exceptions.
- Before proposing an exception, explain the intended rule, the concrete historical behavior that conflicts with it, and the compatibility impact. Present contract fixes and coordinated hard fork activation as alternatives where applicable, and explain how any proposed exception could later be removed.
- If an existing undisclosed exception is discovered, report it to the user before extending or relying on it as the solution.

## Node lifecycle & test runs (STRICT — no exceptions)

- Stop the node ONLY with `strato-down`; start it ONLY with `strato-up`. Never stop/start/kill/manage individual components (no `convoke`, no `strato-p2p`, no manual process management).
- ALWAYS fully clear `mynode` between runs (rename to `mynode.backup*` or `rm`). Never restart on top of an existing `mynode`.
- The only valid restart sequence is: `strato-down` → remove/rename `mynode` → `strato-up`. Confirm the prior node is down before starting a new one.
- Rationale: partial restarts / reused `mynode` leave half-broken state (e.g. a stray second `strato-p2p`) and make test results untrustworthy; a full teardown is the only way to guarantee a clean, reproducible run.

## Building (STRICT)

- Build ONLY with `make` from the repo root. No per-package `stack build`/`stack install`/`stack test` as the build step, and never `--force-dirty` (it unregisters every dependent package and leaves the next `make` re-registering/rebuilding dozens of packages). `stack test <pkg>` leaves the package configured with tests, which forces `make` to reconfigure and recompile it and its dependents.
- Watch what rebuilds. A warm `make` is well under a minute; ~4 min or more means something is wrong unless the reason is known (fresh clone, deliberate compiler-flag experiment). If packages or docker images rebuild that have no changed inputs, tell the user — do not just wait it out.
- Known Makefile behaviour: docker image tags embed the commit SHA (`VERSION-HASH`), so every new HEAD rebuilds every image even when its content hash is unchanged.

## Infrastructure topology

- `infra/ha-node/TOPOLOGY.md` holds the diagram (Mermaid) and the reachability tables of one HA deployment. A change under `infra/ha-node/` that adds or removes a stack, a service, a container, a port, a CloudFront path or a security-group rule updates that file in the same change.

## Pending: turn TLS 1.3 back on in nginx

- TLS 1.3 is off in all six nginx templates (`ssl_protocols TLSv1.2;`) as a workaround for CVE-2026-118899: on nginx 1.13.0–1.31.8 a TLS 1.3 client can hang a worker for good while it reads a request body. The images run OpenResty 1.31.8.1 (nginx 1.31.8).
- When a change moves these images to an OpenResty release built on nginx 1.31.9 or later, restore TLS 1.3 in the same change: `git grep CVE-2026-118899` lists every place (the six `nginx.tpl.conf` files and `techdocs/node/configuration.md`). Put back `ssl_protocols TLSv1.2 TLSv1.3;` (hoogle-nginx had no such line before; an explicit `TLSv1.2 TLSv1.3` line is fine there), remove the two comment lines above it, restore the docs sentence, and delete this section.
- Do not restore it while any of the six images is still on nginx 1.31.8 or older. Check the nginx core version with `openresty -V` in the built image, not the OpenResty version string alone.

## Cirrus row limit: stay at 10,000 or below

- Cirrus (PostgREST) returns at most `POSTGREST_MAX_ROWS` rows per response and drops the rest without an error. The limit is 50,000 today (`postgrest-packager/Dockerfile`) and will be lowered to 10,000.
- New code must not send a Cirrus `limit` above 10,000, and must not rely on a request without a `limit` returning more than 10,000 rows. Read a larger set in pages with a stable `order`, or ask Cirrus for `count()` / `sum()` instead of the rows.
- The change that lowers the limit to 10,000 updates the default in `postgrest-packager/Dockerfile`, its README and this section.

## Learned Workspace Facts

- STRATO network IDs exceed JS `Number.MAX_SAFE_INTEGER`; must guard with `Number.isSafeInteger()` before passing to viem/wagmi; MetaMask crashes on oversized chain IDs (`initProvider` → `numberToHex`)
- Backend config is fetched from STRATO node metadata at startup (`/eth/v1.2/metadata`); `NODE_URL` determines which network (upquark mainnet vs helium testnet). STRATO tx fee is 0.01 USDST per contract call; parallel batches cost 0.01 × N; use `computeMaxTransferable` to deduct fees from max amount
- Bridge token routes: `externalToken` + `stratoToken` + `isDefaultRoute`; default = VIA WRAP, non-default = VIA MINT; `MercataBridge.confirmDeposit` dispatches on `DepositAction` enum (`NONE`, `AUTO_SAVE`, `AUTO_FORGE`); bridge status: 1=Initiated, 2=Pending Review, 3=Completed, 4=Aborted. Bridge-out: `bridgeService.confirmWithdrawalBatch` → `safeService.createSafeTransactions` → `safeHelper.createWithdrawalProposals` → `safeHelper.proposeTransactions` (Safe via `apiKit.proposeTransaction`)
- Cirrus query optimization: `or=()` to batch filters; phased parallel `Promise.all`; `attributes->>` for selective field extraction in enrichment queries (smaller payload), but full `attributes` blob for data queries (nested JSON is more compact than repeated column names); `history@mapping` for historical data; `authorizeRequest(true)` for public endpoints; multiple `or=` params are ANDed — use `and=(or(...),or(...))` to combine; `count()` with extra select fields implies implicit `GROUP BY`; `max()` and `DISTINCT ON` are not supported
- Cirrus event table: canonical events (`DepositInitiated`, `WithdrawalRequested`, `MetalMinted`) provide one row per transaction with native `limit`/`offset` pagination; status derived from follow-up events (`DepositCompleted`, `WithdrawalCompleted`, etc.) via batch enrichment; outcome (`AutoForged`, `AutoSaved`) included in same enrichment call; mixed-contract filter: `or=(and(address.eq.{bridge}, event_name.in.(...)), and(address.eq.{forge}, event_name.eq.MetalMinted, attributes->>buyer.neq.{bridge}))`; auto-forge `MetalMinted` events (buyer=bridge) must be excluded from direct metal purchases
- Fund page IS BridgeIn; Buy Metals lives in `BridgeIn.tsx`; Step 3 cards use `ScrollRow` with responsive columns: 5 desktop (≥700px), 4 tablet (≥480px), 3 mobile; pass cards as a flat array—fragment wrapping breaks `React.Children.count`; `tokenCacheRef` caches bridgeable tokens per chainId; `RecentTransactions` shows last five deposits/withdrawals or metal purchases; reserve fixed vertical space for all optional card rows (price/unit, APY, spot+fee) so every card stays equal height; green APY links to earn pages via `ApySource` (swap uses `?pool=poolAddress`); metal effective price = `spot × 10000 / (10000 − feeBps)`; `DepositAction.feeBps` from MetalForge `metalConfigs` Cirrus mapping; rewards `getActivityLink` routes direct-mint and bridge names to `/dashboard/deposits` (Fund)
- Rewards poller: `app/services/rewards-poller/src/config/attributeMapping.json` uses lowercase hex; map Solidity events to `amount`/`user` (e.g. `SaveUSDSTVault` `Deposit`/`Withdraw` use `shares` and `owner`); `attributeMapping.ts` holds `PRICE_CONVERSION_MAP` and USDST-only filters where needed; poller resolves activities from on-chain Rewards config via Cirrus, not hardcoded activity IDs. `Rewards.sol`: `activityType` is fixed at creation—OneTime→Position needs a new Position activity, zero old emission, `setSourceContract` on the old activity to free `(sourceContract, eventName)`, then register the new activity; numeric activity IDs can differ by network. Position withdraw: if withdraw amount exceeds tracked stake, stake floors to zero (no revert)
- `UserTokensContext` provides user token balances (auto-fetches from `/tokens/balance` on login); `TokenContext.activeTokens` is admin-only and always `[]` for regular users; refetch `earningAssets` after bridge-in and metals purchases; MercataBridge requires both `asset.enabled` and `Token.status == ACTIVE` for deposits/withdrawals; Token.sol `burn()` is `onlyOwner` (TokenFactory); MetalForge `mintMetal` mints to `msg.sender`
- Earn APY formulas: base yield = 30d ratio growth `((1+periodReturn)^(365/30)−1)×100` for yield-bearing tokens (`yieldBenchmarks`: wstETH/ETH, rETH/ETH, sUSDS/USDST, syrupUSDC/USDC); swap = fee-only `(volume24h × feeRate × lpShare / TVL) × 365`; vault APY uses cash-flow formula from develop (not NAV/share TWR); weighted base yield (`weighted_swap`) = USD-weighted blend of constituent base yields, applies only to swap pools with yield-bearing tokens; `weighted_vault` removed from scope; `ApySource` union uses `"base"` (renamed from `"yield"`)
- Default priceOracle is system contract `0000…1002` (same for vaults and system default — no separate query)
- Sidebar nav uses category groupings (TRADE, SPEND, EARN, PRO) defined in `DashboardSidebar.tsx`, `MobileSidebar.tsx`, and `MobileBottomNav.tsx`; all three must stay in sync; Card is under SPEND. SolidVM contract tests: `solid-vm-cli test <file>` from test dir; pattern is `Describe_*` contract with `beforeAll`/`beforeEach`/`it_*` functions; `fetchMinDepositAmount` depends on both `selectedToken` AND `currentNetwork`/`chainId`
- CDP collateral on prod is listed via CDPRegistry (`…1012`) and CDPEngine (`…1011`) in Cirrus; many assets are configured with USDST often paused as collateral; the depositable set follows `getVaultCandidates` (excludes USDST and paused assets — typically on the order of a dozen depositable)

## Cursor Cloud specific instructions

### Services overview

The primary dev loop involves three services — see `app/README.md` for canonical commands:

| Service | Dir | Command | Port |
|---|---|---|---|
| Backend | `app/backend/` | `npm run dev` | 3001 |
| UI | `app/ui/` | `npm run dev` | 8080 |
| Nginx | `app/nginx/` | `docker compose -f docker-compose.nginx-standalone.yml up -d --build` | 80 |

**Shared types** (`app/packages/shared-types/`) are built automatically via `postinstall` hooks in both backend and UI.

### Required environment variables

Backend requires four OAuth and node env vars (see `app/README.md` DEV MODE section for names). These are injected as secrets in the Cloud Agent environment.

### Key caveats

- **Access the app on port 80** (through nginx) — not port 8080. The OAuth/login flow only works through the nginx proxy; the Vite dev server on 8080 does not handle authentication.
- **Docker is required** for nginx. In the Cloud Agent VM (nested container), Docker needs `fuse-overlayfs` storage driver and `iptables-legacy`. The daemon must be started manually: `sudo dockerd &>/tmp/dockerd.log &` then `sudo chmod 666 /var/run/docker.sock`.
- **Nginx uses `host.docker.internal`** to reach backend (3001) and UI (8080) on the host. The `extra_hosts: host.docker.internal:host-gateway` directive in the compose file handles this.
- Backend emits non-fatal YAML warnings from Swagger JSDoc annotations at startup — these can be ignored.
- **Lint**: `cd app/ui && npx eslint .` — the existing codebase has pre-existing lint errors; this is normal.
- **Type-check backend**: `cd app/backend && npx tsc --noEmit`
