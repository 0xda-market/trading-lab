-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT
-- The plan a person acted on, as it was when they said yes. Asking again shows the same plan instead of
-- one recomputed from a price that has moved since, so the card they keep pinned never changes its stop.
ALTER TABLE trading_lab.position_watches ADD COLUMN plan jsonb;

-- A cancelled acceptance cannot be recreated by a stale callback or replayed request.
CREATE TABLE trading_lab.cancelled_paper_acceptances (
    owner_ref text NOT NULL,
    unique_code text NOT NULL,
    sub_position_id text NOT NULL,
    PRIMARY KEY (owner_ref, unique_code, sub_position_id),
    FOREIGN KEY (unique_code, sub_position_id)
        REFERENCES trading_lab.lead_position_states (unique_code, sub_position_id) ON DELETE CASCADE
);
