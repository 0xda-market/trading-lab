-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
CREATE TABLE trading_lab.position_focus_markets (
  instrument text PRIMARY KEY,
  fetched_at timestamptz NOT NULL,
  market jsonb NOT NULL
);
