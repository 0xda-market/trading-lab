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
- `opening_twap` is the published threshold known before the decision.
- `ticks` contains 61 consecutive one-second observations ending at start + 247.
  Each tuple contains source epoch seconds, receipt epoch milliseconds, and BTC/USD
  as a decimal string. Use underlying spot samples, never rolling averages as spot.
- `decision` and `execution` are top-of-book snapshots. Each contains source_ms,
  receipt ms (key ms) and up/down pairs of decimal ask and available shares.
  Both clocks must fall in the 250 ms immediately before the decision at start + 247.250
  or in the interval 500–750 ms after that decision, respectively. Record a missing
  execution snapshot as null. Never select a later favorable book.
- Supply decimal strings for `min_shares` and `fee_rate` from the market metadata.
  The model charges shares × rate × price × (1 − price) as a cash equivalent
  rounded to five decimals. See https://docs.polymarket.com/trading/fees .
  Verify fee denomination and precision for the dataset before interpreting P&L.
- `closing_twap` and `resolved_ms` are the official final average and confirmation time.
  A previous settlement must be known before the next decision. Late settlements,
  unsupported minimums, zero variance or malformed observations fail the replay.

## Frozen protocol

Use an epoch-second cutoff fixed before inspection. Both phases require data.
Each model starts each phase with 100 simulated dollars. One five-share limit
order per window at most, maximum cost 5 including fees. Require an estimated
edge of 0.02 per share after fees. Use the better eligible side, Up on ties.
Fill only with sufficient later depth at or below limit. No partial fills,
queue simulation, rebates or extra infrastructure costs. Drawdown is measured
on settled cash in dollars. Brier score covers all forecasts including skips.

Raw and filtered terminal-price digitals use zero drift in price and RMS
one-second log changes over the preceding minute. The scalar filter starts
at the oldest tick with variance 2 bp², measurement variance 6 bp² and
process variance equal to the observed mean squared increment. These are
untuned assumptions. The TWAP approximation sums seven known prices and 53
future one-second samples with correlated Brownian increments. Monte Carlo
uses 1,024 antithetic geometric Brownian paths seeded by start time.
Both use the filtered point estimate and omit state uncertainty. Sampled
averages approximate the oracle, whose published result controls scoring.

For a first study, collect 1,000–3,000 consecutive windows, reserve the last
30% chronologically and freeze parameters before scoring. Report missing
windows, fees, fill count, net P&L, Brier score and drawdown. Require positive
holdout net P&L and lower Brier score than raw before further study. Check
robustness across days and latency assumptions before drawing conclusions.
No model is promoted automatically.

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
