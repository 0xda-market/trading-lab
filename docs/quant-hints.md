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
  person, but it also hides evidence.
- `windows`: `hinted` of `due` windows. `today`: the UTC day. `recent`: the last 20 bets.

**No real money should follow these hints.** The check below found no edge.

## What a check on past trades found

On 2026-12-29 the model was compared with every trade of the last 42 hours in OKX's six
Up/Down series of five and fifteen minutes (BTC, ETH and SOL), 1,512 windows. It knew
only prices from at least one second before each trade. The ranges are two standard errors.

- Where it promised a buyer 5 to 10 cents per contract after the fee, the buyer got
  -0.1 ± 2.7 cents (652 windows). Where it promised 10 to 20, the buyer got 1.8 ± 4.2.
- Buying the first such offer of each window for 1 USDT gave 641 bets and -53 USDT, with
  a luck of ±87. Bought 20 seconds later it gave 379 bets and -6 USDT, with ±108.
- `kalman_twap`, the main model of the BTC paper experiment, moved to OKX's rule, promised
  8.7 cents on the five-minute BTC contracts and gave 0.2 ± 3.2 (432 windows).
- Standing in the book and selling to buyers who overpaid against the model lost too.

The model itself is calibrated: of the windows it gave 0.29, 0.28 ended Up. The price
simply knows the same and knows it sooner. With a price up to one second newer than the
trade, the promised 8.2 cents became 4.0 ± 3.5, which nobody can act on by hand.

In the first ten live windows the rule found no bet. In the four that were undecided (a
chance between 10% and 90%), buying and selling were 33 to 34 cents apart at the moment of
the hint. Past trades do not show this.

The fee rate of 0.045 is from OKX's notice of May 2026; a settlement fee, if any, is not
included.

OKX's demo trading is no rehearsal for these contracts. It lists them, but on
2026-12-29 its book was empty and none of the last 36 windows had a trade, while every
one of them had trades in the live market. Paper purchases at the live book are closer.

<!-- © 2026 aiaiaiai · aiaiaiai.org -->
<!-- SPDX-License-Identifier: MIT -->
