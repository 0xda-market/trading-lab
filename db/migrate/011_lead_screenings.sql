-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- A screening replays the recent closed positions of many OKX lead traders as a follower would
-- have copied them (CopyReplay with quotes, the watcher's delay, fees and slippage) and keeps the
-- ones whose follower would have earned. One row per screening, written with all its results in
-- one transaction; both tables are evidence and append-only.
CREATE TABLE trading_lab.lead_screenings (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  started_at timestamptz NOT NULL,
  finished_at timestamptz NOT NULL CHECK (finished_at >= started_at),
  options jsonb NOT NULL CHECK (jsonb_typeof(options) = 'object'),
  candidates integer NOT NULL CHECK (candidates >= 0),
  passed integer NOT NULL CHECK (passed >= 0 AND passed <= candidates)
);

-- One trader in one screening. `rank` orders the traders that passed by score (best first) and
-- is NULL for those that did not; `reason` says why a trader did not pass. `metrics` holds the
-- follower's replayed result (return, drawdown, copied and rejected positions, period) and the
-- trader's own leaderboard figures at the time.
CREATE TABLE trading_lab.lead_screening_results (
  screening_id bigint NOT NULL REFERENCES trading_lab.lead_screenings (id),
  unique_code text NOT NULL CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  nickname text NOT NULL CHECK (char_length(nickname) <= 64),
  passed boolean NOT NULL,
  rank integer CHECK (rank >= 1),
  reason text CHECK (char_length(reason) BETWEEN 1 AND 40),
  score numeric,
  metrics jsonb NOT NULL CHECK (jsonb_typeof(metrics) = 'object'),
  PRIMARY KEY (screening_id, unique_code),
  CHECK (passed = (rank IS NOT NULL)),
  CHECK (passed = (reason IS NULL))
);

CREATE INDEX lead_screening_results_passed ON trading_lab.lead_screening_results (screening_id, rank) WHERE passed;

CREATE TRIGGER lead_screenings_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_screenings
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
CREATE TRIGGER lead_screening_results_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_screening_results
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
