-- © 2027 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- A bank may put its stake up as isolated margin: `leverage` times the stake is the position, and an
-- opening of a trader who uses more than `max_trader_leverage` is not copied (NULL: not asked).
ALTER TABLE trading_lab.paper_banks
  ADD COLUMN leverage numeric NOT NULL DEFAULT 1 CHECK (leverage BETWEEN 1 AND 20),
  ADD COLUMN max_trader_leverage numeric CHECK (max_trader_leverage >= 1);

-- The same traders as `screened`, 2% of equity at 3x per opening and no cap per trader: one position
-- per coin is the limit. It starts when this migration runs.
INSERT INTO trading_lab.paper_banks (name, starting_cash, stake_share, max_trader_share, fee_bps, chosen, leverage, max_trader_leverage)
VALUES ('screened-3x', 1000, 0.02, 1, 5, 10, 3, 20);
