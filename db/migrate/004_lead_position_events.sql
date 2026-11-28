-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- A lead trader the watcher has read at least once. The first read of a trader is its
-- baseline: positions already open then are known, not "opened", so a restart or a newly
-- watched trader never raises a flood of false alerts. It also marks a trader that had
-- nothing open at its first read, which a position table alone could not.
CREATE TABLE trading_lab.lead_watch_targets (
  unique_code text PRIMARY KEY CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  baselined_at timestamptz NOT NULL
);

-- One immutable row per change the watcher observed in a lead trader's open positions.
--   baseline     open at the first read of the trader; not an action by the trader
--   opened       a sub-position id never seen before for this trader
--   seen         an id that had been judged gone reappeared; kept, never alerted
--   disappeared  an id absent from consecutive complete reads. This is an inference, not a
--                confirmed close: no close time or price is known, and observed_at is the lab's
--                clock, never the exchange's close time. Closed history decides what happened.
-- observed_at is the lab's clock: the earliest moment anyone following the lab could have
-- acted. exchange_opened_at is OKX's own open time, so observed_at - exchange_opened_at is
-- how late the lab learned of an opening. previous_read_at is the trader's last complete read
-- before this one (NULL at the first read): observed_at - previous_read_at is how long the lab
-- was blind, so a position discovered after an outage can be told from a fresh one.
-- Hidden rows carry no instrument, price or open time; a net position of unknown size has no side.
CREATE TABLE trading_lab.lead_position_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  unique_code text NOT NULL REFERENCES trading_lab.lead_watch_targets (unique_code),
  sub_position_id text NOT NULL CHECK (sub_position_id ~ '^[0-9]{1,24}$'),
  kind text NOT NULL CHECK (kind IN ('baseline', 'opened', 'seen', 'disappeared')),
  observed_at timestamptz NOT NULL,
  previous_read_at timestamptz,
  exchange_opened_at timestamptz,
  hidden boolean NOT NULL,
  instrument text,
  side text CHECK (side IN ('long', 'short')),
  leverage numeric CHECK (leverage > 0),
  open_price numeric CHECK (open_price > 0),
  size numeric CHECK (size >= 0),
  margin numeric CHECK (margin >= 0),
  mark_price numeric CHECK (mark_price > 0),
  unrealized_pnl numeric
);

CREATE INDEX lead_position_events_by_position ON trading_lab.lead_position_events (unique_code, sub_position_id, id DESC);
CREATE INDEX lead_position_events_by_kind ON trading_lab.lead_position_events (kind, id);

CREATE TRIGGER lead_position_events_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_position_events
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();

-- Observation health per trader: when the lab last read it completely, what the latest attempt
-- was, and why it failed. A running process is not a healthy observation; this table is what
-- tells a stale trader from a quiet one. It is the one mutable table here: a status, not evidence.
CREATE TABLE trading_lab.lead_watch_status (
  unique_code text PRIMARY KEY CHECK (unique_code ~ '^([0-9A-Za-z]{16}|[0-9]{18})$'),
  last_attempt_at timestamptz NOT NULL,
  last_outcome text NOT NULL CHECK (last_outcome IN ('ok', 'error', 'full_page')),
  last_complete_read_at timestamptz,
  open_positions integer CHECK (open_positions >= 0),
  last_error text
);
