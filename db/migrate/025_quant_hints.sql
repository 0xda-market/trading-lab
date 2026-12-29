-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- The evidence of one five-minute OKX event contract, in the order it became known: the hint with
-- everything it was made from, the book after a person's reaction time, and the settled result.
-- OKX keeps no history of its books, so another rule can only be judged on what is stored here.
CREATE TABLE trading_lab.quant_hints (
  start bigint NOT NULL CHECK (start > 0 AND start % 300 = 0),
  kind text NOT NULL CHECK (kind IN ('hint', 'later', 'result')),
  data jsonb NOT NULL CHECK (jsonb_typeof(data) = 'object'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (start, kind)
);

CREATE TRIGGER quant_hints_append_only BEFORE UPDATE OR DELETE ON trading_lab.quant_hints
  FOR EACH ROW EXECUTE FUNCTION trading_lab.reject_change();
