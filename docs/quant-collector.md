# Collect one BTC five-minute paper window

Run `bundle exec ruby bin/trading-lab collect-quant START_EPOCH AUDIT_PATH` with a
live, trusted reference-data pipe on stdin. Start about 15 seconds before the
aligned UTC epoch second. Schedule a separate process per window with its own
pipe and audit file. Settlement polling can overlap the next window. Keep
stdout per start, then concatenate successful rows in start order for
`quant-replay` (PR #90). Never append in completion order.

The program exclusively creates a private audit file, reads Gamma market rules,
CLOB market parameters and two public POST /books snapshots, and checks the
published outcome against the two observed Chainlink averages. It has no
trading API, wallet, keys or authenticated WebSocket. Logs contain price data.
Keep captures private and check provider retention permissions before use.

## Required relay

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
A failed or unreadable settlement response is logged and polled again until then.
Settlement time is local confirmation, not exchange execution time.

An absent, slow or stale book produces null, an empty side stays null.
The decision book is requested in the background while ticks are still read.
Only linear fee schedules with positive rate and minimum size at most five
are supported. A gap or duplicate audit path exits 5 without a replay row.
Check audit rejection counts against all scheduled windows before scoring.
Missing data can bias the sample. The strict final tick and book deadlines
may reject most windows. Measure coverage before enabling sustained collection.

## Verification

Run `bundle exec ruby -Itest test/quant_collector_test.rb`. The clock, network
responses and relay are simulated. Validate actual rule text, fee fields,
time synchronization, availability and resolution lag in a supervised capture
before relying on any results.

- https://docs.polymarket.com/migrate/rtds-to-polybolt
- https://docs.polymarket.com/api-reference/markets/get-clob-market-info
- https://data.chain.link/streams/btc-usd-twap-60s-streams

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
