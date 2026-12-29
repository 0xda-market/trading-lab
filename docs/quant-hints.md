# Paper hints for OKX five-minute BTC contracts

`GET /v1/paper/quant/hint` (bearer token) answers what a person could buy in the
open window of OKX's "BTC Up or Down 5min" event contract, up to which price and
how much, and how the earlier hints ended. Nothing is ordered: every result is paper.

The contract pays 1 USDT per contract. It settles on the average of the last 30
one-second closes of the OKX BTC-USDT index: Up at or above the opening price,
Down below it. Up and Down share one book, so a bid for Up at 0.30 is an offer of
Down at 0.70. All data is public and needs no key.

## One window

1. **120 seconds before the end**, a background thread of the service reads the
   opening price, the index, 61 finished one-minute closes and the book. The chance
   of Up is a zero-drift normal distribution with the volatility of the last hour.
2. There is something to buy when the book sells the whole amount with an edge of at
   least 0.05 per contract after the fee. `limit` is the highest whole cent that
   leaves this edge. `contracts` cost at most 1 USDT at that price, fee included.
3. **20 seconds later** the book is read again. The paper purchase is made at that
   price, or not at all if it is above `limit`. This stands for a person's reaction.
4. After the end OKX's own result settles the window.

A hint or a second look that is more than five seconds late is dropped, never
backdated. A UTC day that has lost 5 USDT gets no more bets. The parameters were
fixed before the first hint.

Every window is recorded in these steps, also without a bet: the closes, both books
and the result (migration 025). A row is stored once and never changed. OKX keeps no
history of its books, so another rule can only be judged on what is stored here.

## Answer

- `rules`: the fixed parameters.
- `hint`: the open window, or `null`. `status` is `bet`, `skip` (no edge) or
  `paused` (daily loss limit). `side`, `limit`, `contracts`, the contract `price` seen
  and `edge` say what to buy. `p_up` is the chance of Up, `index` the BTC price. Check
  `decided_at` and `ends_at`: an old hint is worthless.
- `account`: settled bets. `luck` is two standard deviations of the same bets at
  fair prices; a result within it is no evidence of an edge. `unfilled` counts
  hints whose price was gone, `unobserved` those nobody looked at, for example
  during a restart. Neither is a bet.
- `account_without_limit`: the same with the paused bets. The daily limit protects a
  person, but it hides evidence: a simulation without any edge at the prices of the
  check below stopped on 86% of the days, after a median of 15 bets.
- `windows`: `hinted` of `due` windows. `today`: the UTC day. `recent`: the last 20 bets.

**No real money should follow these hints** before `account_without_limit` has a
`net_pnl` above its `luck`. Look at whole weeks only: a result that is watched all the
time leaves the reach of luck by chance.

At the rate of the check below, a week has about 900 bets and a luck of about ±170 USDT,
or 19% of the stake per bet.
The model claims far more than that for itself (56% for its median bet), so a week can
show whether a good part of the claim is true. An edge of 5% would take three months.

## What is known before the first hint

A check on 1,094 past windows (2026-12-25 to 2026-12-29) found the chances
reasonably calibrated, with a mean squared error of 0.146. On the 407 windows with a
trade in the 30 seconds before the hint, the error was 0.142 for the model and 0.147
for that last trade. The difference is within its uncertainty (±0.007), so **no edge over the market is
shown**. Simulated purchases at later trades ended within luck at every threshold tried.
The volatility of an hour was picked among four variants on the same data.

The market is thin: in windows with any trade, a median of about 5 USDT changed hands
between 10 and 40 seconds after the moment of a hint. The fee rate of 0.045 is from
OKX's notice of May 2026; a settlement fee, if any, is not included.

OKX's demo trading is no rehearsal for these contracts. It lists them, but on
2026-12-29 its book was empty and none of the last 36 windows had a trade, while every
one of them had trades in the live market. Paper purchases at the live book are closer.

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
