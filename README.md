# 0xda-market Trading Lab

Deterministic, **paper-only** trade replay and research service for the existing 0xda-market ecosystem.

**Runtime:** Ruby 3.3.11, BigDecimal money math, Rack service boundary.
**User interface:** the existing `0xda-market/webapp-core` hosted by `0xda-market/telegram-bot`; Trading Lab does not create a second UI.
**Safety:** no live orders, account trading keys, wallet access, payment balance, exchange execution or production deployment.

## Role in the Prism family (target architecture)

Trading Lab is a product-domain consumer and a source of verified **paper**
research results. It is not a provider publication transport or a Prism sibling
router. See the [Prism ecosystem contract](https://github.com/aiaiaiai-org/prism/blob/master/docs/ecosystem.md).

In the target, Prism Hub owns the authenticated listener for external
observations (including public OKX evidence) and explicit client actions. Hub
authenticates the caller, invokes Prism Signal to normalize the input, routes
relevant trading evidence or requests to Trading Lab, and receives versioned
product outcomes back. Family service relays (`hub.v1`) go to Hub directly;
when Trading Lab submits an observation or action for Prism processing, Hub
invokes Signal for it. Trading
Lab owns paper fills, costs, calculation rules, accepted plans and their
provenance; actual execution and verified real-trade outcomes belong to the
Market execution boundary and must never be inferred from watched-trader events,
paper results or historical replay.

Hub remains the only component orchestrator: it obtains account and operation
authorization from AIS, routes presentation through Porter, and delegates
outbound provider delivery to Publish. Trading Lab does not call Porter,
Signal or Publish directly, select provider credentials, or perform social
publication itself. A selected result delivered for publishing is distinct from
execution evidence and remains explicitly labeled according to its source.
Threads uses this target path first; migration of existing Telegram delivery
and direct legacy market/feed paths is separate work. Current documented
watchers, feed endpoints, Market consumers and Telegram UI are transitional,
not proof that this target architecture is deployed. Existing interfaces remain
in place until their replacement contracts and end-to-end tests land.

## Product direction

Trading Lab should guide a person through a repeatable decision in Telegram first, then through the same decision in the Mini App and web. Before a paper entry, show the available price, the condition that invalidates the idea, and the planned loss at that exit in the user's currency, with costs and an allowance for worse execution. Let the person follow on paper, wait, or skip. After the exit, show what the follower could have earned after costs and which assumptions or missing observations affect the result.

Accept uncertainty and take a measured step when the downside fits the experiment budget. Confidence is a reason to run a bounded experiment. Decisions to increase exposure require observed results under the follower's execution conditions.

## Run tests and CLI

```sh
bundle install
bundle exec ruby -Itest test/replay_test.rb
bundle exec ruby bin/trading-lab replay examples/demo.jsonl
```

The JSONL file contains synthetic data. Records are replayed in collection order, and a signal can fill only on a later tick.

## Adaptive Leverage research (opt-in)

The hypothesis is that the size of a bet can be adapted to its expected payoff and
historical adverse movement, even when fewer than half the signals win. Leverage
only amplifies exposure when the margin stays fixed. It does not improve the
probability of a correct signal.

Send `POST /v1/paper/copy-replays` (or the existing async copy replay job endpoint)
with the usual service token and, for example:

```json
{"unique_code":"<OKX lead trader code>","options":{"pricing":"quotes","starting_cash":"100","trade_notional":"10","adaptive_leverage":true}}
```

The usual unlevered result is unchanged. The extra `adaptive_leverage` object
contains independent simulated accounts with fixed 1x, 3x, 5x and 10x leverage
and an adaptive account. All use the same eligible opportunities, reserve at
most 10% of current equity as margin (also capped by trade_notional and
max_exposure), and hold at most one position at a time; even an early exit
does not admit overlapping signals. Entry fees must also fit available cash.
The default paper bank and personal follow plans are unchanged.

**Evidence.** Use the existing delayed follower fills and the complete,
minute-aligned OKX trade-price candle path of USDT perpetual contracts.
MAE and MFE are the adverse and favorable excursions relative to the follower
entry, including the final executable exit. A missing fill, gap, coarser bar,
unsupported contract or overlap is enumerated in coverage. This is retrospective
coverage selection: missing future candles cannot be known at live entry.
Incomplete observations are not evidence for leverage selection.

For each opportunity, the adaptive rule uses only samples of the same trader,
instrument and direction whose follower exit is strictly earlier than the new
entry. All complete observations are used as research evidence regardless of
whether the account traded them. Mean net return uses the original follower
entry/exit after slippage and two notional-based fees, without leverage or stop.
The 90th percentile of MAE is the nearest-rank statistic.

| Rule (in priority order) | Leverage |
| --- | --- |
| Fewer than 20 samples | 1x (warmup) |
| Mean net return <= 0 | skip |
| At least 80 samples and MAE p90 <= 0.5% | 10x |
| At least 40 samples and MAE p90 <= 1% | 5x |
| MAE p90 <= 2% | 3x |
| Otherwise | 1x |

These are predeclared research thresholds; they are not calibrated signals or
statistical guarantees. The response preserves the evidence available at each
decision, leverage, margin, notional, excursions, PnL, fees and exit reason. A trade's
`mae`/`mfe` cover that account's position through its modeled exit; `signal_mae`/`signal_mfe`
cover the whole follower path, the observation the adaptive rule learns from.
Compare equity, net PnL, win rate, profit factor, realized drawdown, skipped
counts and modeled liquidation count. The experimental branches use an
underlying 2% stop stressed at the adverse price of the candle (including
slippage). A maintenance breach takes precedence with a fixed 0.5% maintenance
proxy and full isolated margin loss plus entry fee; the close fee is absorbed
into that loss. Otherwise closing fees are charged on absolute exit notional
for both long and short. There is no margin replenishment.

**Limitations.** This is an offline stress model, not an OKX execution or
liquidation calculator. It uses trade-price candles, not mark prices, and does
not include funding, venue-specific maintenance tiers, gaps between bars,
contract lot rounding, actual Telegram delay or order book fills. A stop is
stress-tested against the entire candle, not guaranteed to execute at its
threshold. Drawdown in these new accounts is realized-only. No profitability
claim should be made from these results alone. Next: store live entry context
and executable quotes; use mark-price and funding data, validate contract tiers
and intrabar stops, collect forward-only outcomes, test matched-risk portfolios
and out-of-sample performance, then expose the experiment in Telegram.

### Optional mark-price and funding replay (v2)

V2 defaults to the latest 10 positions to bound additional reads. Set the copy replay options to
`{"pricing":"quotes","adaptive_leverage":true,"mark_funding":true,"starting_cash":"100","trade_notional":"10","max_positions":10}`.
Only the adaptive experiment and its four fixed accounts use this enrichment.
The top-level unlevered replay and default v1 do not fetch these histories.

- For each eligible USDT swap, require every confirmed one-minute
  [mark candle](https://www.okx.com/docs-v5/en/#public-data-rest-api-get-mark-price-candlesticks-history).
  The adverse mark drives the maintenance proxy. Trade-price candles still
  drive stops, excursions and simulated fills. The exit fill is outside the
  held candles. A mark breach takes priority over a stop in the same minute.
- Read [settled rates](https://www.okx.com/docs-v5/en/#public-data-rest-api-get-funding-rate-history)
  backwards until a record at or before entry establishes coverage. Only
  settlements strictly inside the fill interval count. Model payment at the
  start of that minute using its opening mark as a proxy for settlement price.
  Positive realized rates debit longs and credit shorts. No payment follows
  an earlier stop or liquidation. Training uses full-signal funding on prior
  completed observations. Boundary timing and intraminute order are assumptions.
- Signed `funding_pnl` is reported per trade and bank and already enters net
  results. A full isolated-margin wipeout absorbs the funding balance.
  Maintenance remains a fixed estimate. Results are simulated, not account bills.
- Check `coverage.excluded` for missing or invalid marks, funding or unknown
  instruments. Empty history cannot prove zero funding. Unreported gaps within
  a returned funding series cannot be detected from timestamps alone.
  OKX keeps about three months of settled rates, so older positions are excluded.
  A transient failure is retried once, then aborts the request. A separate
  120-page budget caps history requests per replay. Reduce max_positions if exceeded. Prefer async jobs.

### Forward entry evidence

The long-running `watch-leaders` process now also samples public OKX market context
for new observed USDT perpetual openings. The collector reads the shared
`lead_position_events` table, so direct OKX observations and openings projected
from the Prism feed both qualify. Baselines, updates, hidden instruments and
historical openings do not. It runs in a separate background thread and uses an
independent database connection; it never delays the opening/close notification
path. The existing immediate event quote and bank logic are unchanged.

A pass reads up to 20 uncollected openings from the last 120 seconds, oldest
first, and requests at most four distinct instruments. One refreshed ticker
batch serves those instruments; market context uses the existing cached public
client. It records bid/ask/last, source times, funding, 24-hour move, open
interest and long/short account ratio, including the upstream status and
unavailable sections. The worker sleeps 15 seconds between passes. This is a
bounded best-effort sampler, not guaranteed coverage. Expired, unseen or
uncollected events remain without a row; no later backfill is permitted. The
one-shot watcher does not start the background sampler.

Migration 023 adds append-only `trading_lab.lead_entry_contexts`, keyed by
opening event ID. `collected_at` is when both responses were available to the
collector; `recorded_at` is the database insertion time. The JSON payloads
retain the quote and context fetch/source timestamps, which can differ (and
the context can be cached). A strategy must use evidence only after it becomes
available and validate the age of each feature and the executable quote at its
own decision time. These samples do not prove an executable entry at the
leader's price, original observation time or stale quote. Missing coverage and
partial responses must be reported separately:

```sql
SELECT e.id, e.observed_at, e.instrument, c.collected_at, c.recorded_at,
       c.quote, c.market_context
FROM trading_lab.lead_position_events e
LEFT JOIN trading_lab.lead_entry_contexts c ON c.event_id = e.id
WHERE e.kind = 'opened' AND e.instrument LIKE '%-USDT-SWAP'
ORDER BY e.observed_at, e.id;
```

This evidence is collected independently of the historical Adaptive Leverage
experiment. It does not yet affect its decisions; a later forward replay needs
fresh entry/exit quotes, price paths, funding and exchange-aware risk modeling.

## Private paper replay API

```sh
TRADING_LAB_SERVICE_TOKEN=local-test-only bundle exec rackup -p 9293
curl -X POST http://127.0.0.1:9293/v1/paper/replays \
  -H 'Authorization: Bearer local-test-only' \
  -H 'Content-Type: application/json' \
  -d '{"events":[]}'
```

`POST /v1/paper/replays` expects `{"events":[...],"options":{...}}` and returns `{"status":"ok","data":{...}}`.
Up to 500 events, 64 KiB body, strict ordering, finite positive prices, unique (source, id), no future fills.
Default settings: starting cash 1,000 USDT; notional 100; fee 10 bps; adverse slippage 5 bps; maximum 25% allocation; maximum 30-second delay.
Result includes equity, realized/net PnL, fills, rejections, pending signals and positions; **none is a persisted real balance**.

### Trust boundary

The Telegram bot validates Telegram `initData` and resolves the actor using the existing 0xda-market Core account. Only its trusted server adapter may call Trading Lab with `TRADING_LAB_SERVICE_TOKEN`, never exposed to the browser. The service should bind to a private address; TLS is required if traffic leaves a trusted local network. This service does not authenticate users or place live orders.

The paper engine is isolated from the marketplace checkout, broker liquidity, payments and settlement ledger. Exchange collectors must remain read-only and explicitly user-authorized before running. Former Python Binance collector PR #2 was closed without merge; its read-only collector contract must be ported to Ruby in a separate PR.

## OKX lead trader leaderboard (read-only)

The copytrading research starts from a leaderboard. `OkxLeadTraders` reads the public OKX endpoint
[`GET /api/v5/copytrading/public-lead-traders`](https://www.okx.com/docs-v5/en/#order-book-trading-copy-trading-get-lead-trader-ranks):
no API key, no signature, no order placement.

```sh
bundle exec ruby bin/trading-lab okx-leaders --sort pnl_ratio --min-lead-days 90 --limit 20
```

Options: `sort` (`overview`, `pnl`, `aum`, `win_ratio`, `pnl_ratio`, `current_copy_trader_pnl`), `state` (`all`, `vacancy`),
`min_lead_days` (7, 30, 90, 180), `min_assets`/`max_assets`/`min_aum`/`max_aum` in whole USDT (min ≤ max), `data_version` (14 digits),
`page`, `limit` (1–20). `has_capacity` only compares copy trader counts and does not mean the trader can be copied; eligibility stays unknown. Decimals stay strings; OKX rank order is preserved; the portrait link is dropped.
The client waits at least 0.4 s between requests (documented limit: 5 requests per 2 s per IP) and raises
`RateLimited` on HTTP 429 or OKX code `50011`. PnL and ratios cover the last 90 days, so a leaderboard
rank is survivorship-biased and is not a recommendation to copy anyone.

### Private leaderboard API

```sh
curl 'http://127.0.0.1:9293/v1/leaders/okx?sort=pnl_ratio&min_lead_days=90&limit=20' \
  -H 'Authorization: Bearer local-test-only'
```

`GET /v1/leaders/okx` takes the same options as the CLI as query parameters and returns
`{"status":"ok","data":{...}}` with the normalized page. It uses the same service token as replays.
Invalid or duplicate parameters return 422 before any OKX call; a query over 512 bytes returns 414.
Successful pages are cached in memory for 60 seconds (at most 64 queries) so Mini App traffic stays
under the OKX limit; failures are not cached. OKX rate limiting returns 503 `upstream_rate_limited`,
other upstream failures return 502 `upstream_unavailable`.

© 2026–2027 aiaiaiai · aiaiaiai.org

## Copy a real lead trader (paper)

`POST /v1/paper/copy-replays` with `{"unique_code":"<OKX lead trader code>","options":{...}}` simulates copying that trader's **real** closed positions from the last 3 months. The positions come from the public OKX endpoint [`public-subpositions-history`](https://www.okx.com/docs-v5/en/#order-book-trading-copy-trading-get-lead-trader-lead-position-history), up to 3 pages of 100, cached for 5 minutes per trader.

Model (`CopyReplay`, default `pricing: "quotes"`):
- Every leader position is copied with a fixed, **unlevered** USDT notional (`trade_notional`).
- A signal exists at the leader's open or close time. The follower acts `follower_delay_seconds` later and is filled at the open of the first completed one-minute OKX bar that starts at or after that moment (`CopyQuotes`, public [`history-candles`](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-get-candlesticks-history)). The leader's own fill price is never used, so a fill can lag its signal by the delay plus up to one minute. That quote is then moved against the follower by `slippage_bps`, and `fee_bps` is charged on both sides.
- Open copies are marked to market on every bar between entry and exit. `max_drawdown` is measured on that marked equity, taking each open copy at its worst price of the bar; `max_drawdown_realized` is the old closed-trade figure, kept for comparison. `mark_bar` names the bar size used: one minute when the request budget allows, coarser (up to `4H`) for long holds.
- Opens, closes and marks run in time order. A copy is rejected when free cash or the `max_exposure` share of equity cannot cover it, or when the market has no quote for it (`no_quote`: a delisted instrument, or no bar within 5 minutes). A copy is liquidated when its mark reaches zero, so it loses at most its notional.
- Only the most recent `max_positions` positions are replayed (default 100, at most 300); `positions_available` reports how many OKX returned.
- Defaults: `starting_cash` 1000, `trade_notional` 100, `fee_bps` 10, `slippage_bps` 5, `max_exposure` 1, `follower_delay_seconds` 5 (0–3600).

The result includes:
- equity, net PnL, return, fees and win rate;
- `max_drawdown` (marked) and `max_drawdown_realized`;
- copied, rejected and liquidated counts;
- `baseline_pnl`, the same copies at the leader's prices without costs; `delay_drag`, the part of it lost between the leader's fill and the follower's quote; and `cost_drag`, everything lost to delay, slippage and fees;
- the per-trade list with the leader's prices next to the follower's fills and fill times.
- `history_coverage`, which states how much of the trader's history the result rests on (see below).

`history_coverage` keeps a short replay from being read as the trader's whole record:
- `source` is `okx_public_closed_swap_positions` and `source_window` is `last_3_months`. `retrieved` positions were read (`pages_fetched` of at most `page_limit`, `page_size` 100) and `retrieved_period` is their actual first open to last close.
- `pagination` is `exhausted` when OKX returned a short page and `page_limit_reached` when the page cap stopped the read, so older positions in the window may exist. Exhaustion refers to this public endpoint only: `total_history_known` is always `false`.
- `selected` positions were replayed (`selection` is `latest_by_open_time`) and `excluded_by_selection` were not, so `selected` of `retrieved` is the sample. `simulated_period` is the span of the selected positions, `copied` and `rejected` repeat the outcome, and `missing_fill_quotes` counts positions without a market quote (`null` with `pricing: "leader"`).

`pricing: "leader"` keeps the earlier optimistic model, which fills at the leader's average prices and has no price path. Use it only to see how much that assumption flatters a trader.

Limits of the model:
- The leader's own leverage is not applied, so the leaderboard's levered returns are not comparable one to one.
- One-minute bars are the finest public history: the fill is the next minute's open, not a tick, and order book depth is not modelled beyond `slippage_bps`.
- Within a bar all open copies are taken at their worst price together, and the bars at the edges of a holding interval count in full. Both can only overstate the drawdown.
- A quoted replay reads up to 120 candle pages from OKX (20 requests per 2 s per IP), so the first call for a trader can take tens of seconds; the result is cached for 5 minutes. When the positions need more pages than that, the call returns 422 and asks for a lower `max_positions`.
- It is paper only, with no orders.

### Run a copy replay as a background job

A cold quoted replay can take longer than a caller's read timeout, so a caller can submit it as a bounded background job instead of holding one request open. `POST /v1/paper/copy-replays` stays as it was.

- `POST /v1/paper/copy-replay-jobs` takes the same body as `copy-replays` and answers `202` with `{"status":"ok","data":{"job_id":"<32 hex>","state":"queued"}}`. `GET /v1/paper/copy-replay-jobs/<job_id>` answers `200` with `state` `queued`, `running`, `succeeded` (with the replay under `data`, identical to the synchronous result) or `failed` (with `error`).
- Both calls need the bearer token and an `X-Trading-Replay-Owner` header of 64 hex characters. The caller derives it as an opaque reference (an HMAC of its own user id), never the id itself. A job is visible only to the owner that submitted it: any other owner, an expired job and a job lost by a restart are the same `404 copy_job_not_found`. On submit a missing or malformed owner is `422`; on status it simply finds no job (`404`).
- The same owner submitting the same request while it is queued or running gets the existing job back. Two jobs run at a time with two more queued; beyond that `503 copy_jobs_busy`. A job has 180 s to finish (`replay_deadline_exceeded`), and a finished result is kept for 15 minutes with at most 32 retained jobs.
- Failed jobs name their cause: `upstream_rate_limited`, `upstream_unavailable` (OKX network or 408/5xx failure after the retry), `upstream_data_error` (OKX answered with data that failed validation), `store_unavailable`, `invalid_request`, `replay_deadline_exceeded` or `replay_internal_error`. A failed job never carries a partial or estimated result, and the replay never falls back to the leader's prices.
- Reads of OKX lead positions and candles are retried once after a transient failure: a network error, HTTP 408/500/502/503/504 (after 0.5 s) or rate limiting (after 2 s). Malformed or unexpected data is never retried.

Jobs live in the memory of one process. A restart loses every outstanding job and the caller must submit again. Failures are logged with the job id and a failure kind only, never the owner reference or the request.

## Research store (PostgreSQL, optional)

Set `TRADING_LAB_DATABASE_URL` to a `postgres://` URL and the service keeps a history of its research in schema `trading_lab`. Without the variable it computes exactly as before and keeps nothing.

- **What is stored.** Every paper replay and every computed copy replay becomes one row in `simulation_runs`: kind, options, the SHA-256 of the exact input, equity, net PnL, drawdown, the paper portfolio it ended with (cash, equity, open positions) and the full result. A request may name an `"experiment"` (`^[a-z0-9][a-z0-9._-]{0,62}$`) to group runs.
- **Append-only.** A trigger rejects `UPDATE` and `DELETE` on runs, so a recorded result cannot be edited afterwards.
- **Migrations.** `db/migrate/*.sql` are applied in name order at boot (`config.ru`) and by `bundle exec ruby bin/trading-lab migrate`. They are serialized by an advisory lock, and a file changed after it was applied stops the migration. A configured database that cannot be reached stops the boot.
- **Responses.** With a store, both replay endpoints add a top-level `run_id`. If the write fails the simulation is still returned, with `"run_id": null`; a request that names an experiment fails with 503 `store_unavailable` instead, because it asked to be recorded.
- **Reading back.** `GET /v1/research/runs?kind=&subject=&experiment=&limit=&before=` lists runs newest first without their full result (`limit` 1–100, `before` pages back by id). `GET /v1/research/runs/<id>` returns one run with its portfolio and result. Both need the service token and return 503 `store_unavailable` without a store.

The store holds paper results only: no balance, order or credential. It uses the `pg` gem, whose platform gem ships its own `libpq`, so the image needs no extra package.

**Planned production runtime (not yet activated).** The research store will use 0xda-market's own PostgreSQL: the `trading_lab` schema inside Market's `market` database, reached with Core's credentials (see *Production release via infra*). Development has no database and keeps simulating without history: it ships every `master` commit automatically and migrates at boot, so it must never be pointed at the production database.

## Market data collector (OKX, read-only)

`collect-okx` is a long-running process that records live quotes from the public OKX [`tickers`](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-ws-tickers-channel) WebSocket channel. It logs in nowhere, holds no key and can place no order. It replaces the Python Binance collector of the closed PR #2 and keeps that collector's contract.

```sh
bundle exec ruby bin/trading-lab collect-okx --output data/ticks.jsonl --max-events 10
TRADING_LAB_DATABASE_URL=postgres://... bundle exec ruby bin/trading-lab collect-okx
```

- **Instruments.** Default `BTC-USDT`, `ETH-USDT`, `BTC-USDT-SWAP`, `ETH-USDT-SWAP`; repeat `--instrument` for others (at most 10).
- **Sinks.** `--output` appends JSONL in the paper replay's tick format; with `TRADING_LAB_DATABASE_URL` ticks also go to `trading_lab.market_ticks`. At least one is required.
- **Causal time.** `received_at` is the collector's own clock at receipt. OKX's `ts` is stored separately as `exchange_event_at` and never used as the causal time, because a later simulation could then see a quote before the lab had it. The collector stops if its clock steps backwards.
- **Sampling.** The channel pushes up to ten updates a second. `--min-interval-ms` (default 1000) keeps at most one tick per instrument per interval, always the first one seen. That is about 86,400 rows per instrument per day.
- **Gaps are recorded, not hidden.** Each connection is one row in `market_stream_sessions` with its start, end and end reason. The collector reconnects with backoff (1 s to 30 s) and never backfills, so the time between two sessions is a gap with no observations. A session a crashed process left open is closed at its last tick. `GET /v1/market/sessions?limit=` lists sessions, newest first.
- **Database outage.** Ticks wait in memory (up to 20,000) and are written under their own session once the database is back. Past that the collector exits instead of dropping what it observed.
- **What it is not.** A ticker carries the last trade and the best bid and ask, not every trade and not order book depth. The copy replay still prices from one-minute candles; reading these ticks instead is a separate change.

**Planned production collector (not yet activated).** Infra must first define and validate `market-trading-lab-okx-collector` (the release image with the command `bundle exec ruby bin/trading-lab collect-okx`); its destination is the Market production research database. At the default sample rate the four instruments can produce about 345,600 rows per day. Retention is not implemented; check disk capacity and backup growth before activation.

## Telegram signal collector and channel accuracy (read-only)

`collect-telegram` watches public Telegram trading channels, keeps every version of their posts and rates their calls against the market that followed.

```sh
TRADING_LAB_DATABASE_URL=postgres://... bundle exec ruby bin/trading-lab collect-telegram --channel some_channel --channel another_one
```

**Source and access.** It reads the public web preview `https://t.me/s/<channel>`, the page Telegram serves to anyone without an account. There is no bot token, phone number or session, so the lab holds no Telegram credential. Private channels and channels that disabled the preview cannot be read. Channels come from `--channel` (repeatable, at most 20) and `TRADING_LAB_TELEGRAM_CHANNELS` (comma-separated). It needs the research store.

**Three layers, all append-only.**
1. *Raw posts* (`telegram_messages`, `telegram_message_revisions`). Each observed state of a post is one immutable revision: `original`, `edit` or `deleted`, with the text, Telegram's own "edited" mark and `observed_at`, the lab's clock when it first saw that state.
2. *Signal candidates* (`telegram_signals`). `SignalParser` reads a revision deterministically: one marked ticker (`#BTC`, `$BTC`, `BTCUSDT`, `BTC/USDT`), one direction, and optional entry, stop and targets, in English, Ukrainian or Russian keywords. An opinion, two tickers, both directions or levels that contradict the direction give no signal. The parser version is stored with each signal.
3. *Outcomes* (`telegram_signal_outcomes`). One final row per rated call.

**How a call is rated** (`SignalRating`).
- A post is judged by the **first** revision that carried a signal. Later edits and deletions are counted (`edited_after`, `deleted_after`) but cannot change the record.
- The entry is the open of the first completed one-minute OKX bar after `observed_at` plus `--delay-seconds` (default 5), the same causal rule as the copy replay.
- The bars are walked for `--horizon-hours` (default 24). The stop or the nearest target, whichever comes first, decides the call; a bar that touches both counts as the stop. With neither, the call `expired` at the horizon's last close.
- `missed`: the price had already passed the stop or the target before the call could be read. `no_quote`: OKX lists no such swap, has no bar for the entry, or its bars stop short of the horizon's end before either level was hit, so the call cannot honestly be called expired.
- A call is rated only once its whole horizon is history, so an outcome never depends on when the rating ran.
- A post first seen more than 5 minutes after it was published (a collector that was down), and every post first found by a backfill, is `late` and never rated.
- `return` is the raw price move in the call's direction, without fees or slippage. It measures whether the channel was right, not what a follower would have earned.

**Reading it.** `GET /v1/signals/telegram/ratings` returns one row per channel: `messages`, `calls`, the outcome counts, `rated`, `pending`, `late`, `edited_after`, `deleted_after`, `average_return` and `accuracy` (targets hit over targets plus stops hit; null until a call resolved either way). `GET /v1/signals/telegram/messages?channel=&limit=` returns a channel's newest posts with every revision, its signal and outcome.

**Limits.**
- An edit is seen at the next poll (`--interval-seconds`, default 60, minimum 15), not when it happened, and only while the post is on the newest page of about 20 posts. Several edits between two polls collapse into one. A deletion is recorded when a known post vanishes from between its neighbours.
- `--backfill-pages N` stores the newest N pages once at start. Posts first found this way are marked `backfilled`: kept as evidence, never rated.
- The parser reads text. A call posted as an image is not seen, and a format it does not know gives no signal rather than a guess.
- All calls are priced on `<BASE>-USDT-SWAP` at OKX, whatever venue the channel meant.
- A small `rated` count says little; the table reports it so the accuracy is never read without it.
- The page markup is Telegram's and can change. A post without a timestamp fails loudly instead of being stored half-read.

**Not deployed.** A Telegram collector is a future, separately reviewed production workload. After a channel list is chosen, infra may define `market-trading-lab-telegram-collector` with `TRADING_LAB_TELEGRAM_CHANNELS`, taking the database URL from Core's envelope like the market collector. Its host must be allowed to reach `t.me`.

## Lead position watcher (read-only)

`watch-leaders` follows the open positions of public OKX lead traders and records every opening and every disappearance of a position, so that a person can be told and then decide for themselves whether to act. It reads the public OKX endpoint [`public-current-subpositions`](https://www.okx.com/docs-v5/en/#order-book-trading-copy-trading-get-lead-trader-current-lead-positions) with no key, copies nothing and places no order.

```sh
TRADING_LAB_DATABASE_URL=postgres://... bundle exec ruby bin/trading-lab watch-leaders --leader 9A8534AB09862774 --leader 811846999954962957
```

Leaders come from the `trading_lab.lead_watch_pinned` table (Market registers them there; the deployment names none), plus `--leader` (repeatable, at most 50) and the optional `TRADING_LAB_WATCH_LEADERS` (comma-separated unique codes), which are kept for a one-off run. `GET /v1/watch/prism-targets` returns the same set: pinned, subscribed, the latest screening's best, then those with an open position the paper bank took, at most 200. `--interval-seconds` (default 60, minimum 15) is the pause between cycles; `--once` runs one cycle. The shared throttle keeps OKX's documented 5 requests per 2 seconds per IP, so a cycle over 50 traders takes about 20 seconds before the pause.

**What is recorded** (`lead_position_events`, append-only, migration 004). One row per change, stamped with the lab's own clock as `observed_at`, OKX's open time as `exchange_opened_at` and the trader's previous complete read as `previous_read_at`:
- `baseline`: open at the first read of the trader. The first read is never an alert, so restarting the watcher or adding a trader cannot raise a flood of false openings; a trader with nothing open at that moment is still baselined.
- `opened`: a sub-position id never seen for this trader after its baseline.
- `disappeared`: an id missing from two consecutive complete reads. This is an **inference**, not a confirmed close: no close time or price is known, `observed_at` is the lab's clock and never the exchange's close time, and closed history has the last word. One failed or odd read records nothing, so an outage is never taken for a disappearance.
- `seen`: an id judged gone that reappeared. It is kept as evidence and never alerted.
- `updated` (migration 007): a known open position whose size differs from the size last recorded for it; `previous_size` keeps the old one. A size OKX hides is unknown and never a change. Mark price and unrealized PnL move every read and are state, not events.
- `revealed` (migration 007): a position recorded with hidden details that OKX now shows. Neither kind rewrites the original observation, and neither is alerted.
- `closed` (migration 008): a `disappeared` position whose sub-position id OKX's public closed history ([`public-subpositions-history`](https://www.okx.com/docs-v5/en/#order-book-trading-copy-trading-get-lead-trader-lead-position-history)) now lists with a close time. It repeats the last confirmed state and adds `exchange_closed_at` (OKX's close time, never the lab's) and `close_price` (OKX's average close price, `null` when OKX did not report one). `observed_at` is when the lab confirmed it.

**Latest confirmed state** (`lead_position_states`, migration 007). One row per known position, updated in place by every read that lists it, as a status and not as evidence:
- `status` is `open` while reads list it and `close_pending` once it is `disappeared` (shown to people as *«Закриття перевіряється»*, close being verified): the close is not confirmed yet and `disappeared_at` is the lab's clock. It becomes `closed` once the closed history lists it, with `exchange_closed_at`, `close_price` (if OKX gave one) and `close_confirmed_at`, or `close_unconfirmed` when the history has not listed it 30 minutes after the disappearance: then nothing about the close is claimed. A position that returns is `open` again, without close fields.
- Instrument, side, leverage, entry, size, margin and open time are the last values OKX showed: a read that hides them keeps them, `hidden` says whether the latest listing hid them and `details_seen_at` when they were last visible. `mark_price` and `unrealized_pnl` are the latest listing's own and `null` when it hid them.
- `first_seen_at`, `last_seen_at` (last listing; for `close_pending` the last time it was seen open), `changed_at` and `last_event_id` (the event that last changed it). Positions recorded before migration 007 start from their latest event.

**What it cannot tell you.**
- Detection is late by at least one cycle: the time to read every trader (about 0.4 s each under the shared throttle, so roughly 20 s for 50) plus `--interval-seconds`, plus whatever delay OKX adds before it publishes a position, which the lab does not know. Every `opened` row therefore carries `detection_lag_seconds` (observation minus OKX's open time) and `GET /v1/watch/leaders/lag` summarises it, overall and per trader. An open time ahead of the lab's clock is counted as a `clock_anomalies` entry and kept out of the statistics. Measure the lag on the traders you intend to follow before relying on any alert.
- OKX serves some positions with their details hidden: a blank instrument, price and open time. Such a row is recorded with `hidden: true` and no details, because its id still tells a new position from a known one. Some traders show every position hidden, which makes an alert useless for deciding anything. A net-mode position of blank or zero size has no side; a side is never guessed.
- A trader with 100 or more open positions fills OKX's page: the rest cannot be read and the page may reorder, so such a trader is skipped (status `full_page`) with a log line rather than risk false openings.
- Leverage is shown as the leader's own and is never applied to a simulation.

**Reading it** (private, bearer token, like every other route):
- `GET /v1/watch/leaders/events?after=<id>&limit=<1..200>&unique_code=&kind=` returns events oldest first, with `detection_lag_seconds` for openings and `discovery_gap_seconds` (how long the trader had gone unread before the event). A consumer keeps the last `id` it handled and passes it as `after`.
- `GET /v1/watch/leaders/positions?unique_code=&status=open|close_pending|closed|close_unconfirmed&limit=<1..200>` returns the latest confirmed state of each position, per trader in the order first seen, with `last_seen_age_seconds`: a state not confirmed for a while reads as such.
- Each listed position whose contract is known carries `quote`, the contract's current quote from OKX (see *Current quote*); a position whose instrument OKX hides has `quote: null`.
- `GET /v1/watch/leaders/lag` returns `measured`, `unmeasured` and `clock_anomalies` openings with `min`, `median`, `p90` and `max` lag in seconds.
- `GET /v1/watch/leaders/status` returns, per trader, the latest attempt and its outcome (`ok`, `error` or `full_page`), the last error, the number of open positions at the last complete read and `complete_read_age_seconds`. A running process is not a healthy observation: this is what tells a stale or failing trader from a quiet one.

**Position event ordering.** Watcher observations, confirmed closes and Prism pages acquire
the same transaction advisory lock before any trader lock. A reader paging by `id > after`
can see gaps from rolled-back transactions, but cannot skip a still-uncommitted lower ID
from these producers. Keep one polling watcher because consecutive missing observations
are counted in process memory. During rollout, stop old writers before mixing producers.
The database-backed Trading Lab API and watcher coordinate public lead-trader requests using a PostgreSQL advisory lock. Standalone clients outside these two processes have their own limiters.

### Follow plan (paper, from your own budget)

`GET /v1/watch/paper-activity` uses the same owner header. Returns up to 20 recent unaccepted openings, 20 active accepted plans and 20 latest confirmed closes for accepted plans. Cancelled plans are omitted. The net USDT estimate holds the frozen size to the observed exit bid (long) or ask (short), subtracting the frozen fee and slippage rates on both notionals. It does not model funding, stop fills, liquidation or resizing. Missing fresh executable quotes leave the result unknown. Opening IDs are strings and every detail or action rechecks ownership.

`PUT /v1/watch/budget` with `{"budget":"300"}` (10 to 1,000,000 USDT, up to two decimals) sets the sum a person is willing to put at risk; `GET` reads it and returns `active_positions`, the explicitly accepted paper positions still open or pending close. Each entry has `instrument`, `side`, `margin` and `planned_loss` (the amounts are decimal strings). `[]` means none; `null` means an accepted position has an unconfirmed terminal close and free margin is unknown. The focus answer for a delivered opening (`PUT /v1/watch/openings/{id}/focus`) then carries a `plan`: margin, notional, quantity, a stop (where the idea is wrong), and the worst-case loss there with a taker fee and an allowance for worse execution on both sides. The verdict is `go`, `reduced`, `late` (price already ran past the trader's entry), `blocked`, `no_budget` or `no_price`; nothing is guessed. A trader is refused before the budget is asked about (`blocked`, with a `reason`): `leverage_too_high` when the trader's leverage is above 20× (a move of a few percent liquidates such a trader, the lab's signal arrives minutes late, and the follower's stop is not the trader's), and `thin_record` when the lab has measured fewer than 20 of the trader's trades (`trades_measured` in the trader's record), since a hit rate on so few is as often luck as skill. Both limits are fixed and apply to every trader and instrument alike; below them the follower's own leverage is still capped at 5×.

Limits are shares of the budget and the same for every trader: leverage at most 5×, a stake risks at most 2% of the budget at its stop, 10% of it as margin, all open stakes 50%, and the same contract in the same direction 30%, because several traders long one coin are one bet. Focus previews the plan and does not reserve margin. `PUT /v1/watch/openings/{id}/accept` with the same owner header explicitly accepts a paper plan: `accepted: true` freezes the actionable plan and reserves its margin; `accepted: false` carries a non-actionable verdict. An unavailable or different owner's opening is not found. This does not place an order.

### A living card per position

`GET /v1/watch/openings/{id}` (owner-scoped, read only) says how a delivered opening stands now, for the card a person keeps pinned: the trader's position (`open`, `close_pending`, `closed` with its `close_price` and `exchange_closed_at`), its latest mark and unrealized result, the latest market reading, whether the person follows it, and the plan they acted on. While the position is open, `quote` is the contract's public OKX ticker now (`okx.market.tickers`: `last`, `bid`, `ask`, `status`, cached a few seconds), not the trader's mark; a closed position has `quote: null`. `timeline` lists what happened to the position, oldest first: `opened` (with `signal_price`, the ask for a long or bid for a short the lab kept right after it saw the opening, or `null`), `updated` (`size`, `previous_size`), `revealed`, `disappeared` and `closed` (`close_price`), each with `at` (the exchange's time for `opened` and `closed`, otherwise when the lab saw it) and `observed_at`. It follows nothing and plans nothing; another owner's opening is `404 opening_not_found`.

An explicitly accepted plan is frozen (`position_watches.plan`): asking for the focus again returns it unchanged, so the stop on the pinned card never moves with the price. A confirmed close is queued only for owners who followed the trader before OKX opened that position and were told of its opening (an opening refused as undeliverable does not count), and for owners watching the position; a subscriber who joined mid-trade or never heard of the opening gets no close. A close in the Prism feed carries `opening_notification_id`, the opening that same owner was told about, beside the artifact, so the card about that position can be changed instead of a new message sent. An owner can `DELETE /v1/watch/openings/{id}/accept` to cancel paper tracking and release margin without touching the trader subscription or any exchange order. Repeated cancellation and cancellation after confirmed close are safe no-ops. A cancelled position cannot be reaccepted via a stale request.

### Subscriptions and notifications

A person (through a consumer such as the Telegram bot) can subscribe to a lead trader and be told when that trader opens a position. Trading Lab decides **whether** an opening is worth telling and keeps what was told; the consumer decides how and to whom. Trading Lab still never calls Telegram.

- **Who.** Every call names an opaque owner in `X-Trading-Watch-Owner` (64 hex characters the consumer derives from its own user id, e.g. an HMAC); the lab never learns who it is. `GET /v1/watch/subscriptions` lists the owner's subscriptions with the trader's observation status, `PUT /v1/watch/subscriptions/<unique_code>` with `{"label": "..."}` subscribes or renames, and `DELETE` removes. Subscribing reads the trader once from OKX: a trader OKX answers `59269` for is refused (`422 trader_unobservable`), and the answer reports how many of its open positions OKX hides. An owner may hold 20 subscriptions and at most 50 distinct traders may be subscribed in all (`409 subscription_limit` or `watch_capacity`).
- **Hidden from recommendations.** A discovery client may hide a trader from its recommendations for the same owner, for seven days: `PUT /v1/watch/recommendation-hides/<unique_code>` with an optional `{"label": "..."}` hides it, and repeating it during the seven days neither extends the expiry nor changes the label. `GET /v1/watch/recommendation-hides` lists active hides as `data.hidden_traders` (`unique_code`, `label` or null, `hidden_until` in ISO 8601 UTC), and `DELETE /v1/watch/recommendation-hides/<unique_code>` restores the trader without subscribing. A hide is keyed by the opaque owner only, so it is shared by every client that derives the owner the same way. An owner may hold 200 active hides (`409 recommendation_hide_limit`). Hiding changes no subscription, notification or the OKX leaderboard.
- **Watched.** The watcher reads its configured list and then every subscribed trader, earliest subscription first. Each list holds up to 50 codes and overlaps are read once, for at most 100 reads per cycle. The first recorded read for a trader establishes its baseline. Subscribing again does not reset that baseline. A position discovered after a gap must still pass the freshness checks.
- **Freshness policy.** An opening is queued only if it names its instrument and side, carries OKX's open time, was seen at most 600 seconds after that time and at most 600 seconds after the trader's previous complete read. A hidden position, one first seen after an outage or a clock anomaly is recorded as an event but never announced.
- **Outbox, not a cursor.** A notification has a `kind`: `opened` (a fresh opening, written for each current subscriber in the same transaction as the opening), `loss_streak` (news about a followed trader) or `suggestion` (a trader the owner does not follow yet); the last two carry their facts in `payload`, and a `dedupe_key` queues the same thing once per owner. `GET /v1/watch/notifications?limit=<1..100>` returns undelivered suggestions and loss streaks, oldest first, for 900 seconds after they were queued: telling someone later would be the stale alert the policy prevents. News about a trader is handed out only while the owner still follows it; `subscribed` tells the consumer which button to offer.
- **Trader summary.** `GET /v1/watch/traders/<unique_code>/summary` returns the 90-day record from OKX's public pnl and stats endpoints: cumulative PnL and return as of the latest day, the change of that return over the last day, win ratio and profitable and losing days. A trader OKX does not serve is `422 trader_unobservable`. The consumer acknowledges each with `POST /v1/watch/notifications/acks` `{"acks": [{"id": 1, "outcome": "sent" | "undeliverable"}]}`; a repeated acknowledgement keeps the first outcome. Delivery is at least once.

**Current quote.** `GET /v1/market/quote?instrument=BTC-USDT-SWAP` (bearer token) returns the current quote of an OKX contract from the same exchange, via the public [`market/tickers`](https://www.okx.com/docs-v5/en/#order-book-trading-market-data-get-tickers) endpoint: `last`, `bid`, `ask` (`null` for an empty side of the book), `exchange_updated_at` (OKX's own update time), `fetched_at` (the lab's clock when it read OKX) and `age_seconds` (the lab's clock now minus OKX's update time).

**Market context.** `GET /v1/market/context?instrument=BTC-USDT-SWAP` (bearer token) returns what the OKX market looks like around one contract, from public OKX endpoints only (no key, nothing signed): `change_24h` (last, 24 hour open, high and low, and the move), and, for perpetual swaps, `funding` (current rate, next funding time, interval), `open_interest` (the contract's open interest in USD and the 24 hour change of the whole coin's open interest) and `account_ratio` (OKX's long/short account ratio for the coin, with the value 24 hours earlier). These are facts, not signals: nothing in the screener or the paper bank reads them. A section OKX cannot give is `null` and named in `unavailable` with its reason (`not_applicable` for a spot pair, `not_listed`, `upstream_unavailable`, `upstream_rate_limited`, `upstream_data_error`), and the response is then `status: "partial"`; no section is ever filled in from another source. Contract data is cached for 60 seconds, the per-coin statistics for 5 minutes (OKX allows these 5 requests per 2 seconds per IP).

**Trader activity.** `GET /v1/watch/traders/<code>/activity` (bearer token) returns what a person is shown about a trader: the PnL (USDT) and the return over 7, 30 and 90 days (`windows`, OKX's own `public-pnl` windows), and his latest position, the one opened last, with its instrument, side, open and close time and result in USDT (`last_position`; a position without a close time is `open` and its result is not final), and the share of his newest closed positions (up to 100, OKX's page) that ended in profit (`recent_results`: `closed`, `wins`, `win_rate`). `?windows=0` reads only the history (latest position and share won), one OKX request, for traders who are only suggested. A part OKX cannot give is `null` and named in `unavailable`. Public OKX endpoints, no key; cached for ten minutes per trader and view, because every read spends the per-IP allowance the watcher shares.
- `status` is `fresh`, `stale` (OKX has not updated it for more than `stale_after_seconds`, 60; `reason` `not_updated`) or `unavailable` with no price and a `reason`: `not_listed` (OKX does not list the instrument), `invalid_ticker`, `upstream_rate_limited`, `upstream_unavailable` or `upstream_data_error`. A missing quote is never guessed or filled from another source, and never fails the positions view.
- One request reads every instrument of a type (`SWAP` or `SPOT`), cached for 5 seconds; freshness is judged when the quote is served, so a cached quote can turn stale. Requests keep OKX's documented 20 per 2 seconds per IP. A quote is market data only: it is not a fill, and the copy replay still prices from one-minute candles.

**Is a trader worth following?** `GET /v1/watch/traders/<unique_code>/scorecard` (bearer token) answers with what following the trader would have returned to the *follower*, not the trader's own record, and a `verdict`:
- **Trades.** Only positions the watcher saw open live (`opened`, never a `baseline`) and OKX confirmed closed. Right after an opening or a disappearance the watcher keeps the contract's OKX quote (`lead_event_quotes`, migration 009). The follower buys at the ask (sells at the bid for a short) of the opening's quote, leaves at the other side of the disappearance's quote and pays 5 bps taker fee per side. Returns are per trade, unlevered and on equal stakes, so leverage never inflates them. A trade without a fresh quote at either end, or without a side, is unmeasured and counted by reason (`no_entry_quote`, `no_exit_quote`, `unknown_side`); so is a trade the lab saw more than 10 minutes after OKX's own open (`late_entry`) or close (`late_exit`) time, or without it, because its quote is then no price a follower could have had; a position whose instrument OKX hid at its opening is never measured.
- **Follower.** Wins and losses, `hit_rate` and its 95% Wilson `hit_rate_lower_bound`, `average_return`, `total_return` (sum over equal stakes), `worst_losing_streak` and `max_drawdown` of the running sum. **Leader**: average return and hit rate on the same trades, from his own entry and close prices. `capture` is the share of the leader's average return the follower keeps (only while the leader makes money).
- **Verdict.** `insufficient_data` under 20 measured trades; `not_copyable` when the follower's average return is not positive, however often the trader wins; `rarely_misses` when the hit rate's lower bound is at least 0.6; otherwise `mixed`. 14 wins in 20 is `mixed`, 70 in 100 is `rarely_misses`.
- `recent_trades` lists the last 10 trades with the stake (leverage, margin, size), both quotes and both returns; `open_positions` the stakes open now.
- Limits: a size change during a trade is flagged (`resized`) but the trade is scored whole; the exit is when the lab saw the position gone, so the poll interval is part of the cost; this is a paper record from the moment the trader was watched, not a promise.

**Choosing whom to follow (screener).** `screen-leaders` asks of each trader on the leaderboard what a *follower* would have got, not how the trader did for himself:

```sh
TRADING_LAB_DATABASE_URL=postgres://... bundle exec ruby bin/trading-lab screen-leaders --candidates 50 --every-hours 24
```

- It takes the first `--candidates` (1–100, default 50) traders of the OKX leaderboard (sorted by `pnl_ratio`, at least 30 days of leading) and replays each one's latest 100 closed positions with `CopyReplay` at OKX's own one-minute quotes, with the watcher's real delay (75 s), fees and slippage. A trader whose earlier part (below) is too active to quote within the candle budget is replayed on his latest 50.
- **Entry and exit of a copy.** The follower enters at the open of the first completed one-minute OKX bar that starts at or after the trader's open time plus 75 s, and leaves the same way after the trader's close time. Each fill is moved 5 bps against him and pays a 10 bps fee. The stake is a fixed, unlevered 100 USDT out of 1000. The trader's own prices are never a fill and his leverage is never applied. A position is left uncopied, with its reason, when the market has no quote for it (`no_quote`) or the cash or the exposure cap cannot cover it (`insufficient_cash`, `exposure_cap`).
- **The later part is held out.** A choice judged on the trades that made it proves nothing, so the window is divided in time. The cut is the open time of the first of the latest 30% of the positions. The *later part* is every position opened at or after the cut. The *earlier part* is every position the follower was certainly out of at the cut: the trader's close, the 75 s delay and the five minutes a fill may wait all end by then. A position he might still hold at the cut is in neither (`split.open_at_cut`), as the watcher never copies what was open before it began to look. Each part is replayed on its own from 1000 USDT.
- **Nothing after the cut reaches the earlier part.** The window is divided by the positions' own times before any quote is read, and the earlier part is quoted on its own, within its own candle budget. Which bars mark it, and whether the window shrinks to 50, is settled by the earlier part alone, and a mark from a bar still forming at the cut is dropped. The instruments, holding times, prices and candle cost of later positions therefore cannot change the earlier part's figures, a trader's eligibility on it or his rank. When the rest of the window does not fit its own candle budget the trader is `too_active_to_quote` and not judged on another window.
- A trader **passes** when the earlier part passes and the later part does not veto. On the earlier part his follower would have earned (`follower_loses` otherwise) on at least 20 copied positions (`too_few_trades`), at most 30% of the positions could not be copied with the fixed stake (`not_replicable`: too many at once), the copies span at least 7 days (`too_short`) and the drawdown stayed under 20% (`drawdown_too_deep`). The later part, which that decision never saw, may only remove him, and keeps the earlier part's limits of risk: at least 10 copied positions (`holdout_too_few`), at most 30% of them not copied (`holdout_not_replicable`) and a drawdown of at most 20% (`holdout_drawdown_too_deep`), even when the part is in plus. A loss removes him (`holdout_loses`) only when it is clearly more than noise: the mean result of the later copies is below zero by more than 1.28 standard errors of that mean (`metrics.holdout.mean_t` is the mean over its standard error; `null` when every copy returned the same, where any loss removes him). Traders differ several times in how much one copy moves the result, so a loss is measured against his own spread, not against a fixed amount. A trader with no edge at all is removed by chance about one time in ten this way; a plain "must be in plus" removed about one in two. The later part is three tenths of the window by count, rounded down, so a window needs at least 34 positions for a trader to pass: 10 later ones, all copied, and at least 20 of the other 24 copied and closed by the cut. Fewer are enough only when several positions open in the very millisecond of the cut. On the 50 fallback the parts are at most 35 and 15. A trader OKX does not serve, or whose data cannot be replayed, is `unavailable`; one failure never stops the others. Passed traders are ranked by the earlier part's return over drawdown (drawdown counted as at least 2%), so a good later part never lifts a rank.
- Each screening is kept, with every trader's result and his leaderboard figures, in `lead_screenings` and `lead_screening_results` (migration 011, append-only). `GET /v1/screen/leaders?limit=<1..100>` returns the latest one, passed traders first by rank. A trader's `metrics` keep the figures of the undivided window where they always were and add `selection` (the earlier part), `holdout` (the later part) and `split` (the cut and the number of positions in each part); `options.holdout` records the rule the screening used.
- **What it measures.** `holdout` in the answer is the screening's check of its own choice. `selected` counts the traders the earlier part chose, how many of them had enough later copies to measure, on how many the follower earned later, and `average_return`, the mean of his later-part returns: paper USDT earned on the later part over the 1000 USDT it started with, after the delay, slippage and fees above. `not_selected` gives the same for the traders the earlier part turned down, and `confirmed` is how many passed. If the selected do no better later than the not selected, the earlier part is not choosing anything.
- **What it does not promise.** The candidates come from a leaderboard that lists traders whose last 90 days went well, so every part of their history is flattered by that, the later part included: it is a cleaner number than the earlier part's, not a clean one. The replay leaves 75 s after the trader's close, while the watcher records a disappearance only after two missed reads and the paper bank leaves only once OKX's history confirms the close, so a real exit is later. OKX serves no candles for an instrument it has delisted since, so earlier copies on it count as `no_quote` whenever the delisting happened. The later part is a few dozen trades. It is a paper result on past trades; only the forward record (`scorecard`, the paper bank) of trades seen live after a screening says whether a choice holds, and nothing here is a promise of earnings.
- **The watcher follows the choice.** `watch-leaders` adds the 10 best of the latest screening to its configured and subscribed traders, so their forward record (`scorecard`) builds up on trades seen live. A screening chooses on history; only the forward record says whether the choice holds.
- A screening of 50 traders makes a few thousand candle requests and takes about 15–20 minutes under OKX's limits: the earlier part and the rest of a window are quoted separately, each within its own budget of 120 requests. It is paper only and places no order.

**Paper bank.** `GET /v1/paper/bank` (bearer token) answers what "the lab takes 1000 USDT and puts it to work" would have done, on paper, from the bank's start: virtual money that follows the screener's choice live and never places an order.
- The bank `screened` (migration 012) starts when its migration runs: 1000 USDT, 10% of equity per opening, at most 30% on one trader, OKX's 5 bps taker fee per side. Its rules are immutable; other rules are another bank with its own start.
- It copies an opening when its trader was among the 10 best of the latest screening finished before the watcher saw it. The copy enters at the quote the watcher kept at the opening (the ask for a long, the bid for a short), leaves at the observed bid/ask on confirmation of the close (cash stays committed when that quote is missing) and is unlevered, so it loses at most its stake. An opening without a fresh quote or a side, or one the cash or the trader cap cannot cover, is counted in `skipped` by reason.
- The answer: `equity`, `cash`, `return`, `realized_pnl`, `unrealized_pnl` (open copies at the trader's latest mark), wins and losses, `max_drawdown_realized`, open copies, the last 20 closes and the result per trader.
- Nothing about the bank is stored but its rules: its state is computed from the watcher's events and quotes each time, so it cannot drift from the evidence.

**Levered paper bank.** `paper_bank_3x` in the watcher report (not served over HTTP yet) is the bank `screened-3x` (migration 025): 1000 USDT that copies the same chosen traders from its start, as the strategy the `leverage` section measures would with a limited bank.
- Each opening gets 2% of equity as isolated margin at 3x, one position per coin. Traders above 20x are not copied. Entries, exits, liquidation and funding are those of `copies` and `leverage`, with fills no earlier than their quotes. A missing exit quote uses the first minute open at or after disappearance. Simultaneous closes settle together before new entries. When only a minute it was held in part could have liquidated it, the stake counts as lost.
- It brakes by itself on the fall of its equity from the peak, open copies at OKX's hourly mark: stakes are halved from 7% and quartered from 12%; from 18% nothing opens for a week; from 25% it stops for good. `without_brakes` is the same bank without them, to show what they cost or save.
- Its rules are fixed until it has a verdict's worth of record. Changing one means another bank with its own start. Only the rules are stored, so a contract OKX stops serving drops out of the replay and is counted as `no_history`.

**BTC paper experiment.** `GET /v1/paper/quant` (bearer token) answers what the four models of `quant-replay` would have won or lost on the five-minute BTC windows that `capture-quant` recorded. It is paper only.
- The service scores each finished window of `/var/lib/quant` once, in the background, and stores the result (migration 024). It only reads that directory, so the capture's volume can be mounted read-only. A window that was scored is not scored again after a release changes a model.
- Everything counts from the first recorded window. `models` holds the running account of each model; `luck` is the reach of luck, two standard deviations at the prices paid. `main` was chosen before the first window was recorded.
- `weeks` holds one verdict per finished week of 2016 windows, for the main model. There is no verdict in between, because a result that is watched all the time leaves the reach of luck by chance.
- `windows.lost_in_a_row` counts the latest windows without a record and `gaps` lists the lost windows of the current week. A `null` reason means the window was never finished. While `complete` is false the service is still catching up, and neither says anything yet.

**Entry filter experiment.** The same bank response adds `entry_filter`: an independent paper account replaying the same events and fees, skipping entries worse than the original trader price by more than 25 bps (ask for longs, bid for shorts). Missing opening prices count as `no_leader_entry`, separately from `adverse_entry`. Its `equity_delta` is filtered minus original equity in USDT including open marks, not realized profit. Compare closed counts, skips and realized drawdown too. This fixed experimental threshold is not optimized; historical results do not predict future gains. Neither branch includes funding or Telegram reaction time. The original bank, subscriptions and personal plans do not change.

**A trader's trades.** `GET /v1/watch/traders/<unique_code>/trades` (bearer token) lists the closed trades `scorecard` scores whose instrument and side OKX showed, 20 at a time, newest OKX close first (ties: the higher position id first), as `trading-lab.trader-trades.v1`: each with its stake, `close_price`, OKX's open and close times, `held_seconds`, `trader_return`, `trader_return_levered`, `follower_return` and `follower_unmeasured_reason` exactly as in `trading.lead-close`, plus `summary`, the same follower and trader figures over every trade the filter admits (not only the page). Filters: `instrument` (an OKX instrument such as `MU-USDT-SWAP`, or its base `MU`), `side` (`long` or `short`), `since` (`7d`, `30d` or `90d` by close time). `next_before` is `null` on the last page; passing it as `before` continues with strictly older closes, so a trade closed meanwhile is neither repeated nor slipped into the middle: it appears on top of the next first page. It only reads the lab's database.

**Prism feed, schema 2.** `GET /v1/watch/prism-notifications?schema=2` (the default, schema 1, is the original openings-only feed and does not change) carries three kinds, each with `trader_record`, the compact verdict of `scorecard` (`verdict`, `trades_measured`, `min_trades`, `hit_rate`, `hit_rate_lower_bound`, `average_return`) as of the moment it is handed out:

Every item carries `trader`, the lab's trader entity (migration 021), and `owner_label`, the name the owner gave the trader (`null` when none, or when the label is only the code). The entity is tied to no venue: `{id, name, avatar, identities: [{venue, code}]}`. A trader is created the first time any source names it; each venue that knows the trader adds an identity (OKX: `venue` `okx`, `code` the unique code), and each source keeps the newest thing it said (`trader_facts`; the OKX leaderboard is source `okx`, recorded with every screening). `name` and `avatar` are the newest a source gave, else `null`. The paper bank's `by_trader` items and `GET /v1/watch/subscriptions` carry the same `trader`; the bank keeps `nickname` (the entity's name) for older readers. Positions and subscriptions still refer to the OKX code; moving them to the trader's id is the next step.

- `trading.lead-opening` (`trading-lab.lead-opening.v2`): the v1 fields plus `stake` (the trader's `leverage`, `margin` in USDT, `size`, `open_price`, each `null` when OKX hid it) and `quote`, the contract's OKX quote the watcher kept right after the opening: `status` (`fresh`, `stale`, `unavailable` or `missing`), `last`, `bid`, `ask`, `exchange_updated_at`, `fetched_at`, `entry_price` (the ask for a long, the bid for a short) and `entry_slippage_bps`, how much worse than the trader's own entry a follower's entry would have been (negative: better). Only a fresh quote gets an entry price. An opening is held back up to 20 seconds for its quote, then handed out with `quote.status` `missing`.
- `trading.lead-close` (`trading-lab.lead-close.v2`, migrations 010 and 020): queued for every follower when OKX's history confirms the close of a position, if it names its instrument and side and the close is at most 30 minutes old. It carries the stake, `close_price`, OKX's open and close times, `held_seconds`, `trader_return` (unlevered, from the trader's own prices), `trader_return_levered` (that times his leverage, an approximation that ignores funding), `follower_return` (as `scorecard` scores it) and, when it is `null`, `follower_unmeasured_reason` (`no_entry_quote`, `no_exit_quote`, `late_entry`, `late_exit`, `unknown_side` or `not_seen_opening` for a position that was already open when the lab began watching). Clients opt in with `X-Trading-Watch-Close-Version: 2`; otherwise the feed keeps close v1. v2 adds `at_delivery`, the price when the opening reached that owner: `{mark_price, observed_at}`, the position's mark at the latest read before the consumer acknowledged the opening as `sent` (`lead_watch_deliveries.mark_price`), or `null` when the owner was never told of the opening or OKX hid the mark. With the stake's `open_price` and `close_price` it shows how the price went: the trader's entry, the price when the owner heard of it, the trader's exit.
- `trading.lead-loss-streak` (`trading-lab.lead-loss-streak.v1`): `losses`, `last_closed_at` and `pnl_ratios`, newest first. The streak's internal identity stays in the lab.
Artifact ids are `trading-lab-lead-opening-<id>`, `trading-lab-lead-close-<id>` and `trading-lab-lead-loss-streak-<id>`. `POST /v1/watch/prism-notifications/acks` accepts all three kinds; a loss streak acknowledged there no longer appears in the plain feed (`GET /v1/watch/notifications`, suggestions and streaks), which refuses acknowledgements for openings and closes.

**Confirming closes.** Every cycle, a watched trader with `close_pending` positions costs one request for the latest page (100) of its closed history; each pending id it lists with a close time is confirmed. A history row without a close time confirms nothing. Waiting lives in the database, so a restart keeps waiting. A history that cannot be read keeps the positions pending and never marks the trader as failing. The history also reports rows with a close time but no average price: they confirm a close without a price and are kept out of the priced positions a copy replay uses (`history_coverage.excluded_without_close_price`).

**Losing streaks.** When a close of a *followed* trader is confirmed, the watcher weighs the trader's latest closes (one page of 100). Two or more consecutive closes with a negative return (`pnlRatio`) are a losing streak; a close at exactly zero or a win ends it. Each follower gets one `loss_streak` notification per streak, with payload `losses`, `after` (the close that ended the previous streak, `null` when the whole public history is losses), `last_closed_at` and `pnl_ratios` (newest first, up to 5). The streak is identified by `after`, so growing from two losses to three is the same streak and is not announced again, while two losses after a win are a new one. When a streak's start lies beyond the page read, nothing is claimed. A trader nobody follows has its closes confirmed but weighs no streak. Delivery of `loss_streak` is the consumer's job (`GET /v1/watch/notifications`); no consumer sends it yet.

**Still not done (trading-lab#28).** Size changes, reveals and confirmed closes are recorded but not announced: only openings and losing streaks are. The watcher must still run as a single instance. Live notifications remain gated by issue #28.

The events table grows only when a position changes, a few rows per trader per day, so it needs no retention yet. **Not deployed.** A production watcher is a separate, reviewed workload (`market-trading-lab-lead-watcher`) with the same contract as the OKX collector; nothing here sends a notification.

### Prism delivery and the paper journal (current transitional path)

The existing lead-watch outbox also has a versioned Prism view. The trusted Market consumer can fetch
`GET /v1/watch/prism-notifications?limit=1..100` with the Trading Lab bearer token. Only pending fresh
openings are exported. Each row has `notification_id`, `owner_ref`, `expires_at` and an `artifact`
with kind `trading.lead-opening` and payload schema `trading-lab.lead-opening.v1`. The artifact contains
the public OKX trader code, instrument, side, venue, both source timestamps in UTC, and detection lag
in seconds as a decimal string. Its ID stays stable across retries and subscription renames.
Keep `owner_ref` at the Market boundary. Resolve the recipient using the existing account binding;
provide Prism with the artifact and a verified logical destination only.

The Prism feed exclusively exposes openings. Acknowledge them with
`POST /v1/watch/prism-notifications/acks` using the same acknowledgement body as the regular feed.
The regular feed and its acknowledgement route handle suggestions and loss streaks. Acknowledgements
for the other feed are rejected. The Market consumer acknowledges after successful delivery or a
verified terminal recipient failure, leaves transient failures unacknowledged and respects `expires_at`.
Artifact IDs are local to one database. Route each database to its own transport deduplication
scope. Production Market must use the production Trading Lab database.
Prism Hub needs an authorized private dispatch route for this artifact, with retry deduplication
at the delivery boundary. Prism Porter renders it; the existing Telegram UI can collect the decision.
The geographic assessment profile in Prism Signal is independent of OKX opening evidence.

The trusted Market adapter can write an owner-bound decision with
`PUT /v1/watch/journal/<notification_id>`, bearer token and `X-Trading-Watch-Owner`, with a JSON body
containing `decision` (`observe`, `skip`, or `paper_review`) and `reason` (1–400 printable characters).
This records one decision per opening, including after the delivery window. Identical retries return
the original record; changing the decision or its reason for the same opening returns 409. Unknown IDs and IDs
belonging to other owners return 404. `GET /v1/watch/journal?limit=1..100` uses the same owner header
and returns newest decisions with their opening evidence. It is paper research data.

## Deployment targets

Trading Lab never calls Telegram and holds no bot token. A bot calls it, and two values on the bot's side decide which Trading Lab that is: `TRADING_LAB_ORIGIN`, the address of one target, and `TRADING_LAB_TOKEN`, equal to that target's `TRADING_LAB_SERVICE_TOKEN`. Each target has its own address and its own token, so a bot can only reach the Trading Lab it was given.

| Target | `DEPLOY_ENV` | Bot | Origin the bot uses | How it is deployed |
| --- | --- | --- | --- | --- |
| Development on Render | `development` | TEST bot on Render | the service's `https://….onrender.com` URL | `render.yaml`, by hand in Render |
| Development on infra | not set | `market-bot-test` | `http://market-trading-lab-development:1703` | `publish-development` in `ci.yml`, then infra |
| Production on infra | not set | `market-bot-production` | `http://market-trading-lab:1927` | `deploy-production.yml`, then infra, both by hand |

`DEPLOY_ENV` names the target a service process was started for: `development` or `production`, the same variable Core and the bot use. It is optional. With it, `GET /health` returns `{"status":"ok","environment":"development"}`, so an origin can be checked before a bot is given its token; without it the answer stays `{"status":"ok"}`. Any other value stops the boot. `RACK_ENV` is not the target: the image always runs Rack and Puma in production mode.

The infra contracts for both infra targets place them on `edge-prod-1`, which `aiaiaiai-org/infra` marked `state: retired` on 2026-11-26. Until those contracts move to a live server infra neither delivers nor deploys them, and its reconciler reports `placed on retired server edge-prod-1; not delivered`. That leaves Render as the development target that can run.

## Development on Render (TEST bot)

`render.yaml` is a Render Blueprint for one Docker web service, `0xda-market-test-trading-lab`: the Trading Lab of the 0xda-market development environment, called by the TEST Telegram bot that also runs on Render. It is the only target with a public address, because a bot on Render cannot reach a private Docker alias on infra. This repository cannot create or deploy it; an operator does, in the Render Dashboard:

1. In the Render account of the test environment, create a Blueprint from `0xda-market/trading-lab`, branch `master`. Render builds the repository `Dockerfile` and starts the service once. After that nothing deploys on a push or a merge (`autoDeployTrigger: "off"`): to update, start a manual deploy of a `master` commit whose Full CI passed.
2. Render generates `TRADING_LAB_SERVICE_TOKEN` when it creates the service. The token is never in Git, in a GitHub secret or in a workflow.
3. Check the service: `GET https://<service>.onrender.com/health` must return `{"status":"ok","environment":"development"}`.
4. On the TEST bot's Render service, set `TRADING_LAB_ORIGIN` to that `https://` URL and `TRADING_LAB_TOKEN` to the generated token, copied inside the Render Dashboard, then redeploy the bot. The bot refuses to start with only one of the two. It accepts any `https://` origin, so it needs no code change.

Limits of this target:
- **Public, token only.** Every API route needs the bearer token and only `/health` answers without it. The service is paper-only and holds no other credential. Keep the generated 256-bit token; a short hand-made one would be the only barrier in front of the API.
- **Development values only.** Never give this origin or token to the production bot, and never give the TEST bot production's.
- **No database.** The Blueprint declares no `TRADING_LAB_DATABASE_URL`. Do not add one in the Dashboard: the service migrates whatever database it is given at boot.
- **Idle spin-down.** The `free` plan stops an idle service. The first call after that waits for a cold start that is longer than the bot's read timeout (8 seconds, 12 for a copy replay), so the Mini App can show `trading_lab_unavailable` once and work on the next try.

## Production release via infra

The canonical repository is [`0xda-market/trading-lab`](https://github.com/0xda-market/trading-lab), with default branch `master`. Production is **manual-only** and takes two separate steps. This repository holds no infra token.

1. **Publish.** Run *Publish Trading Lab production release* (`deploy-production.yml`, `workflow_dispatch` on `master`) in Environment `production`. It requires a successful push Full CI for the exact SHA, then pushes and attests `ghcr.io/0xda-market/trading-lab:production-<sha>` and prints one activation row per workload. It publishes no secrets.
2. **Activate only after prerequisites are proven.** Check that `market-postgres-production` is healthy, a verified encrypted off-host backup and isolated restore exist, Core has successfully delivered its production envelope, and `infra/master` contains both workload contracts with `runtime.secretsFrom: market-api-production`. Then an infra operator runs `aiaiaiai-org/infra` **Deploy workload** with that immutable image for `market-trading-lab`, verifies `/health` and migration state, and separately deploys `market-trading-lab-okx-collector` after reviewing disk retention exposure. Leave `secrets_image` empty **only after** Core's delivery record is verified; infra resolves and decrypts its envelope inside the `edge-prod-1` job.

- **No production secret here.** Trading Lab is part of production Market. Its contracts use `runtime.secretsFrom: market-api-production`: the service receives `TRADING_LAB_SERVICE_TOKEN` and Market's `MARKET_DATABASE_URL` as `TRADING_LAB_DATABASE_URL`, the collector only the URL. The token lives in `0xda-market/core`'s production Environment. No product SSH secrets: `edge-prod-1` owns `SSH_*`. The package is public, so infra pulls it without registry credentials.
- **Database.** Market's own PostgreSQL (`market-postgres-production`), the `market` database, with Market's role. Trading Lab keeps its tables in the `trading_lab` schema and Core keeps its own in `market`, so the two migration histories never meet. Schema separation is not an access boundary: Trading Lab runs with Market's database rights.
- **Release gate.** Publishing the image is not deployment. Until production Core delivery and the database are verified and `infra/master` declares `runtime.secretsFrom` for the service and collector, neither workload can be activated safely. The service migrates its schema at boot and refuses to start without its database.
- Workload: `market-trading-lab`, private Docker alias `market-trading-lab` on `nilx-edge`, port `1927`, no public route. Health check: `GET /health`. Replay and leaderboard require the bearer token.
- A production Telegram bot would hold `TRADING_LAB_TOKEN` (equal to the service token) and `TRADING_LAB_ORIGIN=http://market-trading-lab:1927`. That bot wiring is a separate, reviewed change.

No public DNS, new Telegram credentials, trading API keys or live trading are required.

## Development delivery (automatic)

Infra deploys `market-trading-lab-development` (private `http://market-trading-lab-development:1703`, `edge-prod-1`) on its own; this repository holds no infra token.

- After push Full CI passes on `master`, the `publish-development` job in `ci.yml` (Environment `development`) pushes `ghcr.io/0xda-market/trading-lab:<sha>` and the envelope `:<sha>.secrets`, and attests both.
- The envelope holds only `TRADING_LAB_SERVICE_TOKEN`, encrypted with `age` to `encryptionRecipient` in `aiaiaiai-org/infra` `contracts/servers/edge-prod-1.yaml`.
- One-time setup: in the package settings, under *Manage Actions access*, give `aiaiaiai-org/infra` **Read**.
- To rotate the token, change it in the `development` Environment and re-run Full CI for the `master` head.

## Weekly trading digest preview

Run once from Trading Lab without a database or Telegram credentials:

```sh
bundle exec ruby bin/trading-lab weekly-digest [--until 2026-12-14T00:00:00Z] [--news path/to/reviewed-news.json] [OKX_CODE...]
```

The CLI emits a `prism.trading-weekly-digest.v2` JSON artifact. Without codes, the cohort is the top 20 of OKX's
`pnl_ratio`, `pnl` and `overview` leaderboards, at most 50 traders; with codes, it is those traders.
It ranks at most three traders by **OKX's own seven-day return** (`public-pnl`, not the result of copying), which does
not depend on how much position history can be paged, and at most three by **positions closed** in the preceding seven
days. A count from a history that was not read to its end (three pages of 100) is marked incomplete and shown as a lower
bound. Some traders publish a return but hide their positions; they can still rank by return. A trader counts as
unavailable only when OKX gives neither. This is not a global OKX ranking. A rate-limit failure aborts rather than
manufacturing a successful preview.

Optional `--news` is a reviewed JSON array of up to three objects with `title`, HTTPS `url`, and `published_at` (ISO 8601 with an offset, inside the same week).
Omit the file to emit no news. This command never sends Telegram messages and does not enable scheduling.

### Why did (or didn't) an alert happen

`bundle exec ruby bin/trading-lab watch-report [--hours N]` prints counts and averages only (no trader code, owner,
instrument or price): the events the watcher recorded; every `opened` event run through the same freshness policy that decides
whether it is announced, with its reasons (`fresh`, `late`, `first_read`, `blind_gap`, …) and the lag and gap in
seconds; notifications queued per kind and what the consumer did with them; and how confirmed closes relate to
announced openings (a close can be told about a position whose opening never was).

`copies` answers whether copying pays at all: every opening the watcher saw live, of every trader, as percent per trade,
unlevered, on equal stakes and after a taker fee on both sides. `leader` is his own result, `before_fees` what the lab's
delay leaves of it and `after_fees` what the follower keeps.

- **Left out.** `not_copyable` counts openings a follower could not have entered, all known at the opening: hidden or
  without a quote, seen late, without a side.
- **Ends.** Every other opening has to end, because closed trades alone flatter a trader who keeps his losers open.
  `quoted` copies left at the bid or ask the lab kept when it saw the position gone, however late, because a follower
  who acts on the lab's news had no other price. `marked` ones are still open and valued at a mark at most 10 minutes
  old: a valuation, not an exit. The watcher stops reading a trader nobody follows, so the report asks OKX about each
  position left behind, by its id (`late_ends` counts the answers). An open recovery is `marked` at the opening mark of the report's UTC minute.
  A closed recovery is `estimated` at the first minute open at least 330 seconds after the trader closed, without the spread. `unknown` copies have no end
  even so.
- **Reach.** Traders move together when the market does, for as long as they hold. So the record is cut into periods of
  `period_days`, longer than nine holdings in ten, and one period of openings counts as one observation. `reach` adds two
  standard errors by trader and two by period. The longest holdings still tie neighbouring periods together.
- **Verdict.** It covers quoted and marked copies `together` and needs 20 trades, 10 periods and five traders' worth of
  trades. `indicative gain` and `indicative loss` are signs to test further, not proof. With unknown copies the sign is
  `conditional`, and `undone_if_unknown_average` is the average return that would bring it back to the edge of luck.
  Nothing is assumed about what they really returned. Inside the reach it is `within luck`.

`window` holds the positions opened in the last N hours, so it rarely has the days for a verdict; `all` is the whole
record. Funding is not counted, and the traders are those people chose to follow, not a random sample.

`leverage` asks whether the trader's leverage saves such a follower or finishes him. It takes the same copies, each as one
stake of isolated margin, at 1x, 3x and the leverage the trader opened with, as percent of the stake.

- **Liquidation.** The stake is gone once OKX's mark price leaves less than the contract's maintenance margin and the closing
  fee. Hours are read first, and minutes where the follower was in for part of an hour. He adds no margin, and no position
  costs more than its stake and entry fee. Funding coverage is checked per copy. Gaps longer than eight hours invalidate coverage.
  Missing payments on shorter schedules can be indistinguishable from a schedule change.
- **Reading it.** `without_liquidation` is the average if stakes could go below zero and come back: `after_fees` above it
  means the limit of the stake saved money, below it that liquidations threw away trades that recovered.
  `liquidated_but_ended_in_plus` counts those.
- **Left out.** Copies of a trader above 20x, or with unknown leverage. `no_end` and `no_history` (missing data or an
  ambiguous liquidation in a partially held minute) have no result and make a verdict conditional, as above. A levered stake cannot lose more than about 100%, so a
  sign that only a worse average would undo holds whatever those copies did.
- **Limits.** It assumes the smallest margin tier, the trader's leverage at the opening, and one stake per position, however
  often he added to his. It says nothing about a bank that runs out of stakes.

The **Request watcher report**
workflow runs it in the watcher's container through infra's Relay jobs and prints the answer.

### Sending it (manual)

**Send weekly digest** (`.github/workflows/send-weekly-digest.yml`, dispatch only, default branch) builds the digest
here, renders it with Prism Hub and the Porter that Hub's Dockerfile pins (`PRISM_HUB_REV`), and files the rendered
delivery intent as a job request for Market Bot (`scripts/request-job.sh`). It holds no Telegram or server credential:
infra runs the `weekly-digest` job that Market Bot's workload contract declares, and Market Bot sends it to
`admins` (a test) or `brokers` (brokers and admins), skipping anyone it already sent that digest to. The run prints the
rendered text and Market Bot's counts. Infra's relay runs on a best-effort schedule (often hours apart) and honours a
request for 12 hours; if it has not answered within `wait_minutes`, the run ends with a warning and the request stays
filed. Dispatching infra's **Relay jobs** runs it at once. See infra `docs/producer-jobs.md`.

### Optional OKX failure reporting

Set `TRADING_LAB_ERRORS_URL` to the verified HTTPS collector endpoint ending in
`/v1/events`. Generate a dedicated random 32-byte hex secret for
`TRADING_LAB_ERRORS_TOKEN` in the deployment secret store. Register only its
SHA-256 hex digest under `0xda-market/trading-lab` in the collector's
`INGEST_TOKEN_DIGESTS` project map. Never reuse the bot or service token.
With neither variable set the sender stays off. If either is set but the pair is
rejected, the service logs once at boot that reporting is disabled, naming the
variables but not their values. A single worker sends through `https_proxy`
when one is set and drops failed deliveries (including any non-2xx answer) and
events above 64 queued items, with no retries. Failures and drops are logged
with only the exception class or HTTP status, at the 1st, 10th, 100th...
occurrence. `context.status` is the status a synchronous request answers with;
a queued copy job reports the same value although its caller received 202.
