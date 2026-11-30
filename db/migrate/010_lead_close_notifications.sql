-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- `closed`: a followed trader's position whose close OKX's closed history confirmed. Like an
-- opening it is written for every current subscriber in the transaction that confirms the close,
-- and points at the `closed` event it is about. Its facts (the trader's result, the follower's
-- result and the trader's record at that moment) are kept in `payload`.
ALTER TABLE trading_lab.lead_watch_notifications DROP CONSTRAINT lead_watch_notifications_kind_check;
ALTER TABLE trading_lab.lead_watch_notifications ADD CONSTRAINT lead_watch_notifications_kind_check
  CHECK (kind IN ('opened', 'closed', 'loss_streak', 'suggestion'));
ALTER TABLE trading_lab.lead_watch_notifications DROP CONSTRAINT lead_watch_notifications_check;
ALTER TABLE trading_lab.lead_watch_notifications ADD CONSTRAINT lead_watch_notifications_event_only_on_positions
  CHECK ((kind IN ('opened', 'closed')) = (event_id IS NOT NULL));
