-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- The traders the lab watches on purpose, whether or not anyone subscribed. Market registers them
-- here; the deployment no longer carries the list. The first row is what the watcher's deployment
-- named when this table was introduced.
CREATE TABLE trading_lab.lead_watch_pinned (
  unique_code text PRIMARY KEY CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO trading_lab.lead_watch_pinned (unique_code) VALUES ('757CC8A7D7FAC010');
