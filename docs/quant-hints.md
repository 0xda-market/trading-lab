# Paper hints for OKX five-minute BTC contracts

`GET /v1/paper/quant/hint` (bearer token) answers what a person could buy in the
open window of OKX's "BTC Up or Down 5min" event contract, up to which price and
how much, and how the earlier hints ended. Nothing is ordered: every result is paper.

The contract pays 1 USDT per contract. It settles on the average of the last 30
one-second closes of the OKX BTC-USDT index: Up at or above the opening price,
Down below it. All data is public and needs no key.

## One window

1. **120 seconds before the end**, a background thread of the service reads the
   opening price, the index, 61 finished one-minute closes and the book. The chance
   of Up is a zero-drift normal distribution with the volatility of the last hour.
2. A hint asks to buy when the book sells the whole amount with an edge of at least
   0.05 per contract after the fee. `limit` is the highest price that leaves this
   edge. `contracts` cost at most 1 USDT at that price, fee included.
3. **20 seconds later** the book is read again. The paper purchase is made at that
   price, or not at all if it is above `limit`. This stands for a person's reaction.
4. After the end OKX's own result settles the hint.

A hint or a second look that is more than five seconds late is dropped, never
backdated. A UTC day that has lost 5 USDT gets no more bets. The parameters were
fixed before the first hint. Every step is stored once and never changed (migration 025).

## Answer

- `rules`: the fixed parameters.
- `hint`: the open window, or `null`. `status` is `bet`, `skip` (no edge) or
  `paused` (daily loss limit). A bet has `side`, `limit`, `contracts`, the `price`
  seen and `edge`. `p_up` is the chance of Up. Check `decided_at` and `ends_at`: an old hint is worthless.
- `account`: settled bets. `luck` is two standard deviations of the same bets at
  fair prices; a result within it is no evidence of an edge. `unfilled` counts
  hints whose price was gone, `unobserved` those nobody looked at, for example
  during a restart. Neither is a bet.
- `windows`: `hinted` of `due` windows. `today`: the UTC day. `recent`: the last 20 bets.

## What is known before the first hint

A check on 1,094 past windows (2026-12-25 to 2026-12-29) found the chances
reasonably calibrated: Brier score 0.146 for this model. On the 407 windows with a
trade in the 30 seconds before the hint, the model scored 0.142 and that last trade
0.147. The difference is within its error (±0.007), so **no edge over the market is
shown**. Simulated purchases at later trades ended within luck at every threshold tried.
The volatility of an hour was picked among four variants on the same data.

The market is thin, and the wide spread costs more than the fee. The fee rate of
0.045 is from OKX's notice of May 2026; a settlement fee, if any, is not included.

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
