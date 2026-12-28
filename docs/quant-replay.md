# BTC five-minute paper experiment

Run `bundle exec ruby bin/trading-lab quant-replay examples/quant-synthetic.jsonl 1798386300`.
The two generated windows exercise code paths only. No historical performance is claimed.
Use a new file of verified observations for research. No exchange or wallet access is needed.

## Input

Supply one JSON object per line in collection order. See the synthetic fixture.
Only use contracts comparing closing and opening Chainlink BTC/USD 60-second TWAP
with equality going to Up. Keep the source captures and their timestamps alongside the file.
The adapter must verify the rule and both official averages. No feed is fetched by this CLI.

- `start` is a UTC epoch second aligned to 300 seconds. Use one row per window.
- `opening_twap` is the published threshold known before the decision. It has no
  receipt time, so the replay cannot check this. The adapter must guarantee it.
- `ticks` contains 61 consecutive one-second observations ending at start + 247.
  Each tuple contains source epoch seconds, receipt epoch milliseconds, and BTC/USD
  as a decimal string. Use underlying spot samples, never rolling averages as spot.
- `source` is `chainlink` when absent. With `okx-proxy` the averages and ticks come
  from the OKX index, so `outcome` (`up` or `down`) must hold the official result and
  decides the window. One file must not mix sources. See `quant-collector.md`.
- `decision` and `execution` are top-of-book snapshots with `ms`, `source_ms` and
  up/down pairs of decimal ask and available shares. `ms` is when the adapter
  captured the book state and `source_ms` is when that state last changed.
  `ms` must fall between start + 247 and the decision, or in the interval
  500–1500 ms after the decision, respectively. The state may be at most two seconds
  old, so a quiet book is valid. That limit is an untuned assumption.
  Record a side without asks as null, and a missing or older snapshot as null.
  A window without a decision snapshot is forecast but not traded.
  Never select a later favorable book.
- `decision_ms` is when the last tick and the decision book were in, at most one
  second after start + 247. No tick may be received later. Rows without it were
  decided at start + 247.250.
- Supply decimal strings for `min_shares` and `fee_rate` from the market metadata.
  The model charges shares × rate × price × (1 − price) as a cash equivalent
  rounded to five decimals. See https://docs.polymarket.com/trading/fees .
  Verify fee denomination and precision for the dataset before interpreting P&L.
- `closing_twap` and `resolved_ms` are the official final average and confirmation time.
  A previous settlement must be known before the next decision. Late settlements,
  unsupported minimums, zero variance or malformed observations fail the replay.

## Frozen protocol

Use an epoch-second cutoff, a multiple of 300, fixed before inspection. Both phases require data.
Each model starts each phase with 100 simulated dollars. One five-share limit
order per window at most, maximum cost 5 including fees. Require an estimated
edge of 0.02 per share after fees. Use the better eligible side, Up on ties.
Fill only with sufficient later depth at or below limit. No partial fills,
queue simulation, rebates or extra infrastructure costs. Drawdown is measured
on settled cash in dollars. Brier score covers all forecasts including skips.

Raw and filtered terminal-price digitals use zero drift in price. The raw model
uses the last tick and the RMS one-second log change over the preceding minute.
The scalar filter estimates its noise from the same changes. Measurement noise R
on a random walk with step variance Q gives changes with variance Q + 2R and
lag-one autocovariance −R. R is limited to 0–45% of the observed variance, so Q
stays positive. The filter starts at the oldest tick with variance R, and the
filtered models use Q as volatility. Without negative autocovariance R is zero
and the filter returns the last tick. The TWAP approximation sums seven known
prices and 53 future one-second samples with correlated Brownian increments.
Monte Carlo uses 16,384 antithetic geometric Brownian paths seeded by start time.
It estimates nearly the same quantity as the TWAP approximation, so agreement
between the two is not independent evidence.
Both use the filtered point estimate and omit state uncertainty. Sampled
averages approximate the oracle, whose published result controls scoring.

For a first study, collect 1,000–3,000 consecutive windows, reserve the last
30% chronologically and freeze parameters before scoring. Report missing
windows, fees, fill count, net P&L, Brier score and drawdown. Require positive
holdout net P&L and lower Brier score than raw before further study. Check
robustness across days and latency assumptions before drawing conclusions.
No model is promoted automatically.

The report counts gaps between supplied windows in `missing_windows`. It cannot
see windows missing before the first row or after the last one. Each model also
reports a count per status: `paper_fill`, `skip`, `unfilled`, `missing_decision`,
`missing_book` and `risk_limit`.

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
