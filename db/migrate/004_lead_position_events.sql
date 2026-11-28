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
--   baseline  open at the first read of the trader; not an action by the trader
--   opened    a sub-position id never seen before for this trader
--   seen      an id that had been judged closed reappeared; kept, never alerted
--   closed    an id absent from consecutive complete reads
-- observed_at is the lab's clock: the earliest moment anyone following the lab could have
-- acted. exchange_opened_at is OKX's own open time, so observed_at - exchange_opened_at is
-- how late the lab learned of an opening. Hidden rows carry no instrument, price or open time.
CREATE TABLE trading_lab.lead_position_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  unique_code text NOT NULL REFERENCES trading_lab.lead_watch_targets (unique_code),
  sub_position_id text NOT NULL CHECK (sub_position_id ~ '^[0-9]{1,24}$'),
  kind text NOT NULL CHECK (kind IN ('baseline', 'opened', 'seen', 'closed')),
  observed_at timestamptz NOT NULL,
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
