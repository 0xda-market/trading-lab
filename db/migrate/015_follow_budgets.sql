-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- What a person is willing to put at risk while trying to follow traders, and the margin their
-- confirmed follow plan asked for, so one idea is never counted three times across three traders.
CREATE TABLE trading_lab.follow_budgets (
  owner_ref text PRIMARY KEY CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  budget numeric NOT NULL CHECK (budget > 0 AND budget <= 1000000000),
  updated_at timestamptz NOT NULL
);
ALTER TABLE trading_lab.position_watches ADD COLUMN plan_margin numeric CHECK (plan_margin > 0);
