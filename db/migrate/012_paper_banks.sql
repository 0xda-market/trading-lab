-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- A paper bank: virtual money that follows, from `started_at` on, every opening the watcher sees of
-- the traders the latest screening ranked in its first `chosen`, with fixed rules. Its state is never
-- stored: it is computed from the watcher's events and quotes, so it cannot drift from the evidence.
-- The rules are immutable; changing them means a new bank with its own start.
CREATE TABLE trading_lab.paper_banks (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name text NOT NULL UNIQUE CHECK (name ~ '^[a-z0-9][a-z0-9._-]{0,62}$'),
  started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  starting_cash numeric NOT NULL CHECK (starting_cash > 0),
  -- The share of the bank's equity put on one opening, and the most one trader may hold at once.
  stake_share numeric NOT NULL CHECK (stake_share > 0 AND stake_share <= 1),
  max_trader_share numeric NOT NULL CHECK (max_trader_share >= stake_share AND max_trader_share <= 1),
  fee_bps integer NOT NULL CHECK (fee_bps BETWEEN 0 AND 100),
  chosen integer NOT NULL CHECK (chosen BETWEEN 1 AND 50)
);

CREATE TRIGGER paper_banks_append_only BEFORE UPDATE OR DELETE ON trading_lab.paper_banks
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();

-- The bank the screener feeds: 1000 USDT, 10% of equity per opening, at most 30% on one trader,
-- OKX's 5 bps taker fee per side, the screening's best 10. It starts when this migration runs.
INSERT INTO trading_lab.paper_banks (name, starting_cash, stake_share, max_trader_share, fee_bps, chosen)
VALUES ('screened', 1000, 0.1, 0.3, 5, 10);
