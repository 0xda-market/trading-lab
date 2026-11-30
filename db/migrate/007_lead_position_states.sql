-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- Two more kinds of evidence about a position that is already known:
--   updated   its size differs from the size last recorded for it (previous_size keeps that one)
--   revealed  it had been recorded with hidden details and OKX now shows them
-- Both are new rows; the original observation is never rewritten.
ALTER TABLE trading_lab.lead_position_events DROP CONSTRAINT lead_position_events_kind_check;
ALTER TABLE trading_lab.lead_position_events ADD CONSTRAINT lead_position_events_kind_check
  CHECK (kind IN ('baseline', 'opened', 'seen', 'disappeared', 'updated', 'revealed'));
ALTER TABLE trading_lab.lead_position_events ADD COLUMN previous_size numeric CHECK (previous_size >= 0);
ALTER TABLE trading_lab.lead_position_events ADD CONSTRAINT lead_position_events_previous_size_only_on_update
  CHECK (previous_size IS NULL OR kind = 'updated');

-- The latest confirmed state of every position the watcher knows: what the last read that
-- listed it said, and when that was. Like lead_watch_status it is a status, not evidence, and is
-- updated in place; the events above stay the evidence.
--   open           listed by the latest complete read (or by a read since it was judged gone)
--   close_pending  gone from consecutive complete reads; shown as "close being verified". The
--                  close itself is not confirmed and disappeared_at is the lab's clock.
-- Details OKX hides at one read keep their last visible value; details_seen_at says when the
-- details were last visible, last_seen_at when the position was last listed at all. mark_price
-- and unrealized_pnl are what the last listing said and are NULL when it hid them.
CREATE TABLE trading_lab.lead_position_states (
  unique_code text NOT NULL REFERENCES trading_lab.lead_watch_targets (unique_code),
  sub_position_id text NOT NULL CHECK (sub_position_id ~ '^[0-9]{1,24}$'),
  status text NOT NULL CHECK (status IN ('open', 'close_pending')),
  hidden boolean NOT NULL,
  instrument text,
  side text CHECK (side IN ('long', 'short')),
  leverage numeric CHECK (leverage > 0),
  open_price numeric CHECK (open_price > 0),
  size numeric CHECK (size >= 0),
  margin numeric CHECK (margin >= 0),
  mark_price numeric CHECK (mark_price > 0),
  unrealized_pnl numeric,
  exchange_opened_at timestamptz,
  first_seen_at timestamptz NOT NULL,
  last_seen_at timestamptz NOT NULL,
  details_seen_at timestamptz,
  disappeared_at timestamptz,
  last_event_id bigint NOT NULL REFERENCES trading_lab.lead_position_events (id),
  changed_at timestamptz NOT NULL,
  PRIMARY KEY (unique_code, sub_position_id),
  CHECK ((status = 'close_pending') = (disappeared_at IS NOT NULL))
);

CREATE INDEX lead_position_states_by_status ON trading_lab.lead_position_states (status, unique_code);

-- Positions recorded before this table existed start from their latest event.
INSERT INTO trading_lab.lead_position_states (
  unique_code, sub_position_id, status, hidden, instrument, side, leverage, open_price, size, margin, mark_price,
  unrealized_pnl, exchange_opened_at, first_seen_at, last_seen_at, details_seen_at, disappeared_at, last_event_id, changed_at)
SELECT latest.unique_code, latest.sub_position_id,
       CASE WHEN latest.kind = 'disappeared' THEN 'close_pending' ELSE 'open' END,
       latest.hidden, latest.instrument, latest.side, latest.leverage, latest.open_price, latest.size, latest.margin,
       latest.mark_price, latest.unrealized_pnl, latest.exchange_opened_at, first.observed_at, latest.observed_at,
       CASE WHEN NOT latest.hidden THEN latest.observed_at END,
       CASE WHEN latest.kind = 'disappeared' THEN latest.observed_at END,
       latest.id, latest.observed_at
FROM (SELECT DISTINCT ON (unique_code, sub_position_id) * FROM trading_lab.lead_position_events
      ORDER BY unique_code, sub_position_id, id DESC) latest
JOIN (SELECT unique_code, sub_position_id, min(observed_at) AS observed_at FROM trading_lab.lead_position_events
      GROUP BY unique_code, sub_position_id) first USING (unique_code, sub_position_id);
