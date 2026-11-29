-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

CREATE TABLE trading_lab.lead_watch_decisions (
  notification_id bigint PRIMARY KEY REFERENCES trading_lab.lead_watch_notifications (id),
  decision text NOT NULL CHECK (decision IN ('observe', 'skip', 'paper_review')),
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 400),
  recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TRIGGER lead_watch_decisions_append_only BEFORE UPDATE OR DELETE ON trading_lab.lead_watch_decisions
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
