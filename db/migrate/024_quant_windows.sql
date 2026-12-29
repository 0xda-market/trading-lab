-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- One row per finished BTC paper window. A recorded window keeps what each model did with it,
-- judged on its own; a rejected one keeps the reason. The evidence stays in the capture's volume.
CREATE TABLE trading_lab.quant_windows (
  start bigint PRIMARY KEY CHECK (start > 0 AND start % 300 = 0),
  result jsonb CHECK (jsonb_typeof(result) = 'object'),
  reason text CHECK (reason <> ''),
  scored_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK ((result IS NULL) <> (reason IS NULL))
);

CREATE TRIGGER quant_windows_append_only BEFORE UPDATE OR DELETE ON trading_lab.quant_windows
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
