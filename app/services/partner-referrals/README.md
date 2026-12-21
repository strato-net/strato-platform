# Partner referrals service

Server-to-server referral integration for partner platforms (CreatorWire
campaigns). A partner asks for a user's referral code when the user joins a
campaign, the user shares the link, and the partner reads referrals, traders,
USD volume and STRATO staking per code for a date range.

## API

All under `/partner-api`. Partner calls carry `Authorization: Bearer <key>`;
each key reads only the codes issued through it. Keys are 32 or more random
characters (`openssl rand -hex 32`); the service does not start with a
shorter one. Paths are exact: case-sensitive, no trailing slash. JSON,
timestamps in ISO 8601 UTC, USD amounts as decimal strings. Errors are
`{"error": {"code": "...", "message": "..."}}` with `400 BAD_REQUEST` or
`401 UNAUTHORIZED`.

- `POST /referrals/codes` `{external_user_id, x_user_id?, email?, wallet?}`
  returns `{code, ref_link?, created}`. One code per `external_user_id`, used
  for every campaign; calling again returns the same code with
  `created: false`. The owner is the partner's user and needs no STRATO
  account, so `404 OWNER_NOT_FOUND` is never returned.
- `GET /referrals/metrics?from=&to=&limit=&cursor=` returns
  `{data_as_of, codes: [{code, external_user_id, referrals, traders, volume_usd, stakers, staked_strato, unstaked_strato, staked_strato_days}], next_cursor}`
  for every code of the calling key. `from` is inclusive, `to` exclusive;
  `limit` is 1 to 1000 (default 100).
- `POST /referrals/signups` `{code, account, email?, since?, signed_up_at?}` and
  `GET /referrals/signups?code=&account=` (`{claimable}`: whether that
  signup would be recorded): internal, called by the app backend with
  `PARTNER_INTERNAL_KEY`. The app nginx answers 404 for the path. Where the
  service has a load balancer of its own, the path is reachable there and
  the key is what guards it.
- `GET /health`
- `GET /status` returns `{status, data_as_of, lag_seconds}`, for a monitor
  outside; no key. `status` is `ok`, `behind` (the indexed data is older
  than `PARTNER_STALE_AFTER_SECONDS`, or nothing is indexed yet) or
  `unavailable` (the database cannot be read). Always `200`: the state is in
  the body, so a monitor matches the text `"status":"ok"`.

| Field | Meaning |
|---|---|
| `referrals` | Accounts that signed up with the code inside the window, and external wallets that confirmed it inside the window and have had counted activity since |
| `traders` | Unique accounts referred by the code at any time, with counted activity inside the window |
| `volume_usd` | USD value of that activity at the oracle price when it happened, each event counted once |
| `stakers` | Unique accounts referred by the code at any time that staked STRATO inside the window |
| `staked_strato` | STRATO those accounts staked inside the window, as a decimal string with six decimals |
| `unstaked_strato` | STRATO the code's referred accounts unstaked inside the window, in the same form |
| `staked_strato_days` | STRATO the code's referred accounts held staked, times the days inside the window they held it, in the same form |

The window applies to the signup for `referrals` and to the activity for
the other fields. A code whose referrals all signed up before the
window therefore reports `referrals: 0` next to their `traders` and
`volume_usd` inside it.

A wallet's activity counts from the moment it confirmed, not before. A
wallet that confirmed and has done nothing since is recorded but is not yet
a referral: confirming costs nothing, so counting it would let a script
inflate the number. A wallet that becomes active later is then counted in
the period in which it confirmed, so a past period's `referrals` can grow.

## How a referral is recorded

The ref link is the app's URL with `?ref=<code>`. The UI keeps the code in a
`ref` cookie (first touch wins); when the backend's `/user/me` creates the
account, it forwards the code here with the account's email (the login
token's `email` claim, or the username where the realm issues none). An
account is referred once, by the first code, and an owner's own account
(matched on the wallet or email they shared) is left out.

The backend's call is not part of the signup. While this service cannot be
reached it is tried again, for up to a day, from the backend's memory (a
backend restart ends the retries). The first failure and a final one are
logged with the code, account and signup time (`Partner referral not
recorded`), which is what it takes to replay the signup against
`/referrals/signups`. The backend sends the signup time as `signed_up_at`,
so a signup that arrives late still counts in the period it happened in.

A guest who connects an external wallet (MetaMask and the like) without
logging in has no signup. Their wallet confirms the referral instead: right
after it connects, the app has it sign a short message naming the code
(`personal_sign`: free, no transaction), and the backend records the wallet
only when the signature is that wallet's. The signature is the proof of
ownership; the wallet address a guest's requests carry is not. The wallet is
asked once: not again in the same browser session after a decline, and not
at all when there is nothing to confirm (the `ref` is no partner's code, the
wallet is the code owner's, or it is referred already). Any wallet can
confirm, including one that has traded before. The `ref` cookie is kept, so
an account the same visitor creates later by logging in is recorded as well.
A contract wallet cannot confirm: its signature is not one the backend can
check, and it cannot sign STRATO transactions either.

## What counts as volume

A Cirrus poller pages the node's global `event` table by id. Event names
collide across contracts, so every event is taken from a trusted contract
only:

| Event | From | Account | Valued by |
|---|---|---|---|
| `Swap` (Pool, StablePool, PoolV3) | pools created by `PARTNER_POOL_FACTORIES` | transaction sender | input token |
| `MetalMinted` | `METAL_FORGE` | `buyer` | `payToken` |
| `DepositCompleted` (bridge in) | `MERCATA_BRIDGE` | `stratoRecipient` | `stratoToken` |
| `Deposited`, `SuppliedCollateral` | `LENDING_POOL` | `user` | `asset` |
| `Deposited` | `CDP_ENGINE` | `owner` | `asset` |

Prices come from `PriceUpdated` / `BatchPricesUpdated` of `PRICE_ORACLE`;
rows arrive in chain order, so an event is valued at the price in force when
it executed. Amounts are in the token's own decimals, read from the token's
Cirrus record (`customDecimals`). Events on unpriced tokens, and on priced
assets that have no token record or no decimals on it, are not counted.

Activity is kept for good for referred accounts, and for seven days for
everyone else, so a signup that is recorded late (a retry, a replay) still
counts the account's first events.

Volume is gross and unscreened: a deposit that is withdrawn and deposited
again counts twice, and wash trading between referred accounts is not
detected.

## What counts as staking

Staking is counted in STRATO and apart from volume: a stake makes no trader
and adds nothing to `volume_usd`. Both events are taken from `STRATO_STAKING`
(StratoStaking) only.

| Event | Account | Counts as |
|---|---|---|
| `Staked` | `user` | `staked_strato`, and the account as one of `stakers` |
| `UnbondingStarted` | `user` | `unstaked_strato`, when the unstake is made, not when the STRATO is withdrawn |

Amounts are the STRATO token's, which has 18 decimals. `staked_strato` is
gross, so STRATO that is unstaked and, once unbonded, staked again counts
twice; `staked_strato` less `unstaked_strato` is the net change inside the
window, and is negative for a code whose referrals unstaked more than they
staked in it. Moving stake from one validator to another (`StakeMoved`) is
neither, and a validator operator's self-bond is not counted.

`staked_strato_days` is the number for a contest: it weighs stake by the
time it stays staked, so unstaking and staking again gains nothing. An
account's balance is the net of its counted stakes and unstakes, at any
time, and never below zero; 100 STRATO held for half of a 30-day window is
1500. The balance a window opens with counts from the window's start,
whenever it was staked. STRATO is out of the balance from the moment its
unstake is made, and time past `data_as_of` is not counted, so a window that
has not ended yet grows as it is read again. For a wallet that confirmed a
code, the balance starts at zero when it confirms: what it had staked before
is not counted, and unstaking that comes off what it stakes afterwards.

For a wallet that confirmed a code, a stake after confirming is activity like
any other and makes it a referral; an unstake does not. Staking rewards that
are claimed and staked again are stakes.

## Configuration

| Variable | Default | |
|---|---|---|
| `PARTNER_API_KEYS` | | `partner:key,partner:key`, each key 32+ characters; a staging and a production key are two entries. Also read from `/run/secrets/partner_api_keys` |
| `PARTNER_INTERNAL_KEY` | | Shared with the app backend; 32+ characters and not a partner key. Also read from `/run/secrets/partner_internal_key` |
| `PARTNER_REF_LINK_BASE` | | The app's public URL, e.g. `https://app.example/`. Unset, no `ref_link` is returned |
| `NODE_URL` | | The node whose Cirrus is indexed. Unset, nothing is indexed |
| `PARTNER_POOL_FACTORIES` | `…100a` | PoolFactory and the network's PoolV3Factory, comma separated |
| `METAL_FORGE` | | Network specific; unset, metal purchases are not counted |
| `STRATO_STAKING` | | Network specific (`f30a022ce83bed7adeafc286c719388dcc3b3988` on mainnet, `d6726e06c3c71a3bad80b5eb6925707a31729b81` on testnet); unset, staking is not counted |
| `PRICE_ORACLE`, `LENDING_POOL`, `MERCATA_BRIDGE`, `CDP_ENGINE` | system addresses | |
| `PARTNER_REFERRALS_DB_NAME` | `partner_referrals` | Created on first start unless `PARTNER_REFERRALS_DB_CREATE=false` |
| `postgres_host`, `postgres_port`, `postgres_user`, `postgres_password` | | As in the history service |
| `postgres_ssl`, `postgres_ssl_ca` | | `require` encrypts without checking the server; `verify-full` checks it against the CA bundle at `postgres_ssl_ca`. For AWS RDS the image carries that bundle at `/app/rds-global-bundle.pem` |
| `PARTNER_STALE_AFTER_SECONDS` | `120` | How old the indexed data may be before `/status` reports `behind` |
| `PORT` | `3040` | |

The app backend needs `PARTNER_REFERRALS_URL` and `PARTNER_INTERNAL_KEY`; the
app nginx needs `PARTNER_REFERRALS_HOST` to serve `/partner-api/`.

One instance is enough. A second one polling at the same time (a deployment
replacing the first) is safe: a page is only committed from the position it
was read at, so the slower of the two is refused and starts over.

`NODE_URL` can be a load balancer in front of several nodes. Each node
numbers its Cirrus event rows itself, so the poller also remembers what its
last event is on the chain (block hash and event index) and finds it on
whichever node answers: after a switch to another node, or a rebuild of the
node, it carries on where it was. A node that is behind is waited for. If
the chain was rolled back past the poller's position, everything read from
the chain is read again from the start (minutes); codes and referrals are
not touched.

## Tests

`npm test`. The Postgres suite runs when `postgres_host` is set.
