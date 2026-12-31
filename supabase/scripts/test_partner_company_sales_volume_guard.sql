-- Local Postgres tests for partner company sales overlap volume guard.
-- Usage: createdb paspl_partner_sales_guard_test  # once
--        psql -v ON_ERROR_STOP=1 -d paspl_partner_sales_guard_test -f supabase/scripts/test_partner_company_sales_volume_guard.sql

\set ON_ERROR_STOP on

CREATE OR REPLACE FUNCTION public.busy_sales_date(p_value text)
RETURNS date
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE
    WHEN p_value IS NULL OR btrim(p_value) = '' THEN NULL::date
    ELSE to_date(btrim(p_value), 'DD-MM-YYYY')
  END;
$$;

CREATE OR REPLACE FUNCTION public.busy_sales_number(p_value text)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT coalesce(nullif(regexp_replace(btrim(coalesce(p_value, '')), '[^0-9.\-]', '', 'g'), '')::numeric, 0);
$$;

CREATE TABLE IF NOT EXISTS public.partner_companies (
  id serial PRIMARY KEY,
  display_name text NOT NULL,
  brand_keys text[] NOT NULL DEFAULT '{}',
  is_active boolean NOT NULL DEFAULT true
);

TRUNCATE public.partner_company_sales_daily, public.partner_companies RESTART IDENTITY CASCADE;
INSERT INTO public.partner_companies (display_name, brand_keys, is_active)
VALUES ('TAFE', ARRAY['TAFE'], true);

CREATE TABLE IF NOT EXISTS public.sales (
  "VchDate" text,
  "Taxableamt" text,
  "netAmount" text,
  "Qty" text,
  "ItemmainGrp" text,
  "ItemGrp" text
);

\ir test_partner_company_sales_volume_guard_defs.sql

-- Pure decision tests (no public.sales scan)
DO $t$
DECLARE
  g jsonb;
  v_as_of timestamptz := '2026-01-01 08:45:00+05:30';
BEGIN
  -- first ever / no baseline
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-31'::date, 16551, 0, 0, 0, NULL, v_as_of);
  ASSERT (g->>'allow')::boolean AND g->>'reason' = 'no_baseline', 'first run';

  -- month boundary: overlap Dec only (not full-window 31k vs 16k)
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-31'::date, 16551, 16551, 0, 0,
    '2025-12-31 08:00:00+05:30'::timestamptz, v_as_of);
  ASSERT (g->>'allow')::boolean AND NOT coalesce((g->>'force')::boolean, false), 'jan 1 month rollover';

  -- normal day: overlap grows by one day with stable line counts
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-30'::date, 16000, 16000, 0, 0,
    '2025-12-30 08:00:00+05:30'::timestamptz, '2025-12-31 08:00:00+05:30');
  ASSERT (g->>'allow')::boolean, 'normal day';

  -- 2 Jan after a failed 1 Jan (streak 2, overlap still healthy)
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2026-01-01'::date, 16600, 16551, 0, 2,
    '2026-01-01 08:00:00+05:30'::timestamptz, '2026-01-02 08:00:00+05:30');
  ASSERT (g->>'allow')::boolean AND NOT coalesce((g->>'force')::boolean, false), 'jan 2 after blocked jan 1';

  -- 1 Mar after February overlap
  g := public.partner_company_sales_volume_guard_decision(
    '2026-02-01'::date, '2026-02-28'::date, 12000, 12000, 0, 0,
    '2026-02-28 08:00:00+05:30'::timestamptz, '2026-03-01 08:00:00+05:30');
  ASSERT (g->>'allow')::boolean, 'mar 1 after february';

  -- mid-reload on overlapping dates
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-31'::date, 8000, 16551, 5, 0,
    '2025-12-31 08:00:00+05:30'::timestamptz, v_as_of);
  ASSERT NOT (g->>'allow')::boolean, 'mid reload blocks';

  -- forced rebuild after 3 failures
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-31'::date, 8000, 16551, 5, 3,
    '2025-12-31 08:00:00+05:30'::timestamptz, v_as_of);
  ASSERT (g->>'allow')::boolean AND (g->>'force')::boolean, 'force after 3 failures';

  -- stale success (>26h) forces through mid-reload
  g := public.partner_company_sales_volume_guard_decision(
    '2025-12-01'::date, '2025-12-31'::date, 8000, 16551, 5, 0,
    '2025-12-29 08:00:00+05:30'::timestamptz, v_as_of);
  ASSERT (g->>'allow')::boolean AND (g->>'force')::boolean, 'stale state forces';
END
$t$;

-- Integration: refresh_partner_company_sales_daily with fixture sales
DO $integration$
DECLARE
  r jsonb;
  v_failures integer;
BEGIN
  TRUNCATE public.sales;
  TRUNCATE public.partner_company_sales_daily;
  TRUNCATE public.partner_sales_source_lines_by_day;
  DELETE FROM public.partner_company_sales_sync_state WHERE id = 1;

  INSERT INTO public.sales ("VchDate", "Taxableamt", "netAmount", "Qty", "ItemmainGrp", "ItemGrp")
  SELECT to_char(d, 'DD-MM-YYYY'), '100', '118', '1', 'TAFE', 'TAFE'
  FROM generate_series('2025-12-01'::date, '2025-12-31'::date, '1 day') d
  CROSS JOIN generate_series(1, 50);

  r := public.refresh_partner_company_sales_daily('2025-12-31 09:00:00+05:30');
  ASSERT (r->>'success')::boolean, 'integration first refresh';

  INSERT INTO public.partner_sales_source_lines_by_day (sale_date, line_count, refreshed_at)
  SELECT d::date, 50, '2025-12-31 09:00:00+05:30'
  FROM generate_series('2025-11-01'::date, '2025-11-30'::date, '1 day') d
  ON CONFLICT (sale_date) DO NOTHING;

  UPDATE public.partner_company_sales_sync_state
  SET window_start = '2025-11-01',
      window_end = '2025-12-31',
      source_line_count = 31439,
      refreshed_at = '2025-12-31 09:00:00+05:30',
      consecutive_guard_failures = 0
  WHERE id = 1;

  r := public.refresh_partner_company_sales_daily('2026-01-01 08:45:00+05:30');
  ASSERT (r->>'success')::boolean, 'integration jan 1 must not fail on window shrink';

  DELETE FROM public.sales WHERE public.busy_sales_date("VchDate") = '2026-01-01';

  r := public.refresh_partner_company_sales_daily('2026-01-02 09:00:00+05:30');
  ASSERT (r->>'success')::boolean, 'integration jan 2 after jan 1 success';

  TRUNCATE public.sales;
  INSERT INTO public.sales ("VchDate", "Taxableamt", "netAmount", "Qty", "ItemmainGrp", "ItemGrp")
  SELECT '31-12-2025', '100', '118', '1', 'TAFE', 'TAFE'
  FROM generate_series(1, 20);

  r := public.refresh_partner_company_sales_daily('2026-01-02 10:00:00+05:30');
  ASSERT NOT (r->>'success')::boolean AND r->>'error' = 'source_volume_guard', 'integration mid-reload';

  SELECT consecutive_guard_failures INTO v_failures FROM public.partner_company_sales_sync_state WHERE id = 1;
  ASSERT v_failures = 1, 'failure increments streak';

  r := public.refresh_partner_company_sales_daily('2026-01-02 10:15:00+05:30');
  ASSERT NOT (r->>'success')::boolean, 'still mid reload';

  UPDATE public.partner_company_sales_sync_state SET consecutive_guard_failures = 2 WHERE id = 1;
  r := public.refresh_partner_company_sales_daily('2026-01-02 10:30:00+05:30');
  ASSERT NOT (r->>'success')::boolean, 'third strike not yet';

  UPDATE public.partner_company_sales_sync_state SET consecutive_guard_failures = 3 WHERE id = 1;
  r := public.refresh_partner_company_sales_daily('2026-01-02 10:45:00+05:30');
  ASSERT (r->>'success')::boolean AND r->>'warning' IS NOT NULL, 'fourth run forces with warning';
END
$integration$;

SELECT 'test_partner_company_sales_volume_guard: all checks passed' AS result;