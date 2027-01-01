# Collect BTC five-minute paper windows

## Keyless capture on the OKX index

    bundle exec ruby bin/trading-lab capture-quant DIRECTORY [WINDOWS]

This needs no account or key. It reads the public OKX `BTC-USD` index over
WebSocket, derives the one-second prices and the 60-second averages, and runs one
`collect-quant` child process per window with the source `okx-proxy`. It starts
80 seconds before the next eligible opening, one window by default.

**The index is an approximation.** Chainlink settles the market. The averages here
come from another source, so near the threshold the proxy and the oracle can point
to different sides. Rows therefore carry `"source":"okx-proxy"` and the official
Polymarket result in `outcome`. `quant-replay` scores against that result, refuses
to mix sources and counts disagreements in `proxy_mismatches`. Do not read proxy
results as evidence for the Chainlink feed.

- The price of a second is the last update stamped at or before it. It is written
  when a newer update arrives, or 200 ms after the second. A later update is never
  used for it. A price older than five seconds rejects the window.
- `DIRECTORY` must exist with mode 0700. Each window gets `DIRECTORY/START` with
  `audit.jsonl`, `stderr.log` and either `row.jsonl` or `rejected`. Concatenate only
  `row.jsonl` files, in numeric order. An existing window directory is never reused.
- Each window prints one status: `accepted`, `rejected: REASON`, `exists`, `missed`
  or `failed: ERROR`. The command exits 5 unless every window was accepted.
- There is no reconnect or backfill. Count rejected and missed windows before scoring.
- Keep the clock synchronized. The last tick must reach the collector within a second.

## A week of capture and its paper result

    mkdir -p -m 700 DIRECTORY
    bundle exec ruby bin/trading-lab capture-quant DIRECTORY 2016
    bundle exec ruby bin/trading-lab quant-report DIRECTORY

2016 windows are seven days. The host must stay awake and keep its clock
synchronized. Audit files take about 0.5 GB a week. A restart continues in the
same directory: recorded windows are kept and the interrupted ones count as lost.

`quant-report` can run at any time. It replays every recorded row in one paper
account per model: 100 to start, at most 5 per trade, fees included. It reports
how many windows were recorded, rejected, unfinished or absent. While nothing is
recorded it prints only the counts and the rejection reasons. `luck_range` is
the net result plus and minus two standard deviations of what the same trades
would return if every price paid were fair. A range that contains zero is not
evidence of profit or loss, and four models are compared at once, so one of
them can look good by chance. Below 30 trades there is no verdict.

The report also asks whether each model knows more than the market:

- `forecast` uses every window with a fresh book on both sides, bet or not. It
  compares the squared error of the model's chance with that of the market's
  chance, halfway between buying "up" and what buying "down" implies. A negative
  `error_gap` means the model was closer. `reach` is two standard errors.
- `bets` splits the filled bets by share price: cheap below 0.3, dear from 0.7.
  `market_expected` sums the same decision midpoints as `forecast`, adjusted
  for the chosen side. It is null if any bet in the band lacks a two-sided
  decision book. The fill price only determines the band.
- `limited` runs a separate account per model over all decision intents,
  including those the baseline can no longer afford. Before execution it
  reserves the worst loss at the limit price including fees. Exceeding the
  UTC day budget closes that day, and exceeding the drawdown budget stops
  the account for the rest of the replay, even if the order would not fill.
  Accepted orders settle at the actual simulated fill price. `stopped_at`
  identifies the first window blocked by the drawdown limit.

The limits were chosen after these windows were recorded, so a better result
with them shows a smaller loss, not an edge. The report is one line, because
infra keeps only the first 4 KiB of a job's answer.

In the production image the directory is `/var/lib/quant`, the mount point of the
capture's volume. The workload is declared in `aiaiaiai-org/infra`. Run the
**Request quant report** workflow to read its report. The answer is public and
holds totals only.

## Collect one window from a relay

Run `bundle exec ruby bin/trading-lab collect-quant START_EPOCH AUDIT_PATH [SOURCE]`
with a live, trusted reference-data pipe on stdin. `SOURCE` is `chainlink` (default) or `okx-proxy`. Start about 15 seconds before the
aligned UTC epoch second. Schedule a separate process per window with its own
pipe and audit file. Settlement polling can overlap the next window. Keep
stdout per start, then concatenate successful rows in start order for
`quant-replay` (PR #90). Never append in completion order.

The program exclusively creates a private audit file, reads Gamma market rules,
CLOB market parameters and two public POST /books snapshots, and checks the
published outcome against the two observed averages when the source is Chainlink. It has no
trading API, wallet, keys or authenticated WebSocket. Logs contain price data.
Keep captures private and check provider retention permissions before use.

## Required relay for Chainlink

PolyBolt reference subscriptions require credentials outside Trading Lab.
An authorized upstream relay must verify the provider, reject snapshots and
dropped updates, and emit one normalized JSON object per line in receipt order.
This interface is not the raw PolyBolt envelope. Forward only BTC/USD updates.
Never include credentials. Example normalized records with illustrative values:

```json
{"provider":"chainlink","symbol":"btcusd","channel":"price.crypto","timestamp":1798386187000,"value":"92000.01"}
{"provider":"chainlink","symbol":"btcusd","channel":"price.crypto.twap","window_seconds":60,"timestamp":1798386300000,"value":"92001.42"}
```

Use source epoch milliseconds, whole seconds, exact decimal strings and a
synchronized local clock. The collector timestamps consumption locally.
The audit retains original oracle strings and exact HTTP response bodies. Replay prices round half up to 12
decimal places. A change to the ordering of the averages rejects the row.
Supply boundary TWAP updates at start and end, and every spot second from
start + 187 through +247. No interpolation or rollover from an earlier window.
Only a matching resolved Gamma result within 235 seconds after close is kept.
Gamma answers are cached for five minutes per URL, so each poll uses a new URL.
A failed or unreadable settlement response is logged and polled again until then.
Settlement time is local confirmation, not exchange execution time.

An absent, slow or stale book produces null, an empty side stays null.
The decision book is requested in the background while ticks are still read.
The decision is made once the last tick and that book are in, at most a second
after start + 247. The cutoff includes complete records already buffered at that
moment. A decision after the cutoff is never backdated: without the book by then,
or with a collector that was suspended, the window is recorded without a decision.
The execution book is requested 500 ms after the decision and also has a second
to arrive.
Only linear fee schedules with positive rate and minimum size at most five
are supported. A gap or duplicate audit path exits 5 without a replay row.
Check audit rejection counts against all scheduled windows before scoring.
Missing data can bias the sample. A window without a decision book is recorded
but never traded. Measure coverage before enabling sustained collection.

## Verification

Run `test/quant_collector_test.rb` and `test/quant_capture_test.rb` with `bundle exec ruby -Itest`. The clock, network
responses and relay are simulated. Validate actual rule text, fee fields,
time synchronization, availability and resolution lag in a supervised capture
before relying on any results.

- https://docs.polymarket.com/migrate/rtds-to-polybolt
- https://docs.polymarket.com/api-reference/markets/get-clob-market-info
- https://data.chain.link/streams/btc-usd-twap-60s-streams

<!-- © 2026–2027 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
