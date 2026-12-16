-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- Private discovery preferences, independent of subscriptions and the OKX leaderboard.
CREATE TABLE trading_lab.recommendation_hides (
  owner_ref text NOT NULL CHECK (owner_ref ~ '^[0-9a-f]{64}$'),
  unique_code text NOT NULL CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  label text CHECK (label IS NULL OR char_length(label) BETWEEN 1 AND 64),
  hidden_until timestamptz NOT NULL,
  PRIMARY KEY (owner_ref, unique_code)
);
