-- Rep brand sales rollup: daily GST-inclusive totals per partner company (read sales only).

CREATE TABLE IF NOT EXISTS public.partner_company_sales_daily (
  partner_company_id integer NOT NULL REFERENCES public.partner_companies(id) ON DELETE CASCADE,
  sale_date          date NOT NULL,
  value_gst_inc      numeric(18, 2) NOT NULL DEFAULT 0,
  value_pre_tax      numeric(18, 2) NOT NULL DEFAULT 0,
  line_count         integer NOT NULL DEFAULT 0,
  refreshed_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (partner_company_id, sale_date)
);

CREATE TABLE IF NOT EXISTS public.partner_company_sales_sync_state (
  id                         smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  window_start               date,
  window_end                 date,
  source_line_count          integer NOT NULL DEFAULT 0,
  refreshed_at               timestamptz,
  consecutive_guard_failures integer NOT NULL DEFAULT 0,
  last_guard_failed_at       timestamptz
);

-- Global sales line counts per IST voucher date (overlap volume guard baseline).
CREATE TABLE IF NOT EXISTS public.partner_sales_source_lines_by_day (
  sale_date    date PRIMARY KEY,
  line_count   integer NOT NULL,
  refreshed_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.partner_company_sales_daily ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_company_sales_sync_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_sales_source_lines_by_day ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_company_sales_daily,
  public.partner_company_sales_sync_state,
  public.partner_sales_source_lines_by_day
  FROM PUBLIC, anon, authenticated, company_rep;

-- Sign from Taxableamt or Qty; magnitude from netAmount (GST-inclusive, positive on return lines in Busy).
CREATE OR REPLACE FUNCTION public.partner_sales_line_sign(
  p_taxable numeric,
  p_qty numeric
)
RETURNS integer
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE
    WHEN coalesce(p_taxable, 0) < 0 THEN -1
    WHEN coalesce(p_taxable, 0) > 0 THEN 1
    WHEN coalesce(p_qty, 0) < 0 THEN -1
    WHEN coalesce(p_qty, 0) > 0 THEN 1
    ELSE 0
  END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_sales_line_value_gst(p_taxable numeric, p_net numeric, p_qty numeric)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT CASE public.partner_sales_line_sign(p_taxable, p_qty)
    WHEN -1 THEN -abs(coalesce(p_net, 0))
    WHEN 1 THEN abs(coalesce(p_net, 0))
    ELSE coalesce(p_net, 0)
  END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_sales_line_value_pre_tax(p_taxable numeric)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT coalesce(p_taxable, 0);
$fn$;

-- ItemmainGrp / ItemGrp vs brand_keys; TAFE excludes TAFE G subgroup.
CREATE OR REPLACE FUNCTION public.partner_sales_line_matches_company(
  p_display_name text,
  p_brand_keys text[],
  p_item_main text,
  p_item_grp text
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  WITH keys AS (
    SELECT upper(btrim(k) COLLATE "C") AS k
    FROM unnest(coalesce(p_brand_keys, '{}')) k
    WHERE btrim(k) <> ''
  ),
  main_u AS (SELECT upper(btrim(coalesce(p_item_main, '')) COLLATE "C") AS v),
  grp_u AS (SELECT upper(btrim(coalesce(p_item_grp, '')) COLLATE "C") AS v)
  SELECT EXISTS (
    SELECT 1 FROM keys
    WHERE keys.k IN ((SELECT v FROM main_u), (SELECT v FROM grp_u))
  )
  AND NOT (
    upper(btrim(p_display_name) COLLATE "C") = 'TAFE'
    AND (
      (SELECT v FROM main_u) = 'TAFE G'
      OR (SELECT v FROM grp_u) = 'TAFE G'
    )
  );
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_sales_line_sign(numeric, numeric),
  public.partner_sales_line_value_gst(numeric, numeric, numeric),
  public.partner_sales_line_value_pre_tax(numeric),
  public.partner_sales_line_matches_company(text, text[], text, text)
FROM PUBLIC, anon, authenticated, company_rep;

-- Pure overlap decision (unit-tested without scanning public.sales).
CREATE OR REPLACE FUNCTION public.partner_company_sales_volume_guard_decision(
  p_overlap_start date,
  p_overlap_end date,
  p_live_overlap integer,
  p_stored_overlap integer,
  p_per_day_low_count integer,
  p_consecutive_failures integer,
  p_last_success_at timestamptz,
  p_as_of timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_force boolean := false;
  v_min_rows integer;
BEGIN
  IF p_last_success_at IS NULL OR coalesce(p_stored_overlap, 0) = 0 THEN
    RETURN jsonb_build_object(
      'allow', true,
      'force', false,
      'reason', 'no_baseline',
      'overlap_start', p_overlap_start,
      'overlap_end', p_overlap_end,
      'live_overlap', coalesce(p_live_overlap, 0),
      'stored_overlap', coalesce(p_stored_overlap, 0)
    );
  END IF;

  IF p_overlap_start IS NULL
     OR p_overlap_end IS NULL
     OR p_overlap_start > p_overlap_end THEN
    RETURN jsonb_build_object(
      'allow', true,
      'force', false,
      'reason', 'no_overlap',
      'overlap_start', p_overlap_start,
      'overlap_end', p_overlap_end,
      'live_overlap', coalesce(p_live_overlap, 0),
      'stored_overlap', coalesce(p_stored_overlap, 0)
    );
  END IF;

  v_force :=
    coalesce(p_consecutive_failures, 0) >= 3
    OR p_last_success_at < p_as_of - interval '26 hours';

  v_min_rows := floor(coalesce(p_stored_overlap, 0) * 0.8)::integer;

  IF NOT v_force
     AND (
       coalesce(p_live_overlap, 0) < v_min_rows
       OR coalesce(p_per_day_low_count, 0) > 0
     ) THEN
    RETURN jsonb_build_object(
      'allow', false,
      'force', false,
      'reason', 'overlap_volume_low',
      'overlap_start', p_overlap_start,
      'overlap_end', p_overlap_end,
      'live_overlap', coalesce(p_live_overlap, 0),
      'stored_overlap', coalesce(p_stored_overlap, 0),
      'expected_min_overlap', v_min_rows,
      'per_day_low_days', coalesce(p_per_day_low_count, 0),
      'consecutive_failures', coalesce(p_consecutive_failures, 0)
    );
  END IF;

  RETURN jsonb_build_object(
    'allow', true,
    'force', v_force,
    'reason', CASE WHEN v_force THEN 'forced_after_failures_or_stale' ELSE 'overlap_ok' END,
    'overlap_start', p_overlap_start,
    'overlap_end', p_overlap_end,
    'live_overlap', coalesce(p_live_overlap, 0),
    'stored_overlap', coalesce(p_stored_overlap, 0),
    'expected_min_overlap', v_min_rows,
    'per_day_low_days', coalesce(p_per_day_low_count, 0),
    'consecutive_failures', coalesce(p_consecutive_failures, 0)
  );
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_company_sales_evaluate_source_volume_guard(
  p_window_start date,
  p_window_end date,
  p_as_of timestamptz DEFAULT now()
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
SET max_parallel_workers_per_gather = 0
AS $fn$
DECLARE
  v_prev_start date;
  v_prev_end date;
  v_failures integer;
  v_last_success timestamptz;
  v_overlap_start date;
  v_overlap_end date;
  v_live_overlap integer;
  v_stored_overlap integer;
  v_per_day_low integer;
BEGIN
  SELECT window_start, window_end, consecutive_guard_failures, refreshed_at
  INTO v_prev_start, v_prev_end, v_failures, v_last_success
  FROM public.partner_company_sales_sync_state
  WHERE id = 1;

  v_overlap_start := greatest(p_window_start, v_prev_start);
  v_overlap_end := least(p_window_end, v_prev_end);

  IF v_overlap_start IS NOT NULL
     AND v_overlap_end IS NOT NULL
     AND v_overlap_start <= v_overlap_end THEN
    SELECT count(*)::integer
    INTO v_live_overlap
    FROM public.sales s
    WHERE public.busy_sales_date(s."VchDate") BETWEEN v_overlap_start AND v_overlap_end;

    SELECT coalesce(sum(d.line_count), 0)::integer
    INTO v_stored_overlap
    FROM public.partner_sales_source_lines_by_day d
    WHERE d.sale_date BETWEEN v_overlap_start AND v_overlap_end;

    SELECT count(*)::integer
    INTO v_per_day_low
    FROM public.partner_sales_source_lines_by_day d
    LEFT JOIN LATERAL (
      SELECT count(*)::integer AS live_count
      FROM public.sales s
      WHERE public.busy_sales_date(s."VchDate") = d.sale_date
    ) live ON true
    WHERE d.sale_date BETWEEN v_overlap_start AND v_overlap_end
      AND d.line_count > 0
      AND coalesce(live.live_count, 0) < floor(d.line_count * 0.8)::integer;
  ELSE
    v_live_overlap := 0;
    v_stored_overlap := 0;
    v_per_day_low := 0;
  END IF;

  RETURN public.partner_company_sales_volume_guard_decision(
    v_overlap_start,
    v_overlap_end,
    v_live_overlap,
    v_stored_overlap,
    v_per_day_low,
    coalesce(v_failures, 0),
    v_last_success,
    p_as_of
  );
END;
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_company_sales_volume_guard_decision(
    date, date, integer, integer, integer, integer, timestamptz, timestamptz
  ),
  public.partner_company_sales_evaluate_source_volume_guard(date, date, timestamptz)
FROM PUBLIC, anon, authenticated, company_rep;

CREATE OR REPLACE FUNCTION public.refresh_partner_company_sales_daily(p_as_of timestamptz DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET max_parallel_workers_per_gather = 0
SET statement_timeout = '180s'
AS $fn$
DECLARE
  v_clock timestamptz := coalesce(p_as_of, now());
  v_today date := ((v_clock AT TIME ZONE 'Asia/Kolkata')::timestamp)::date;
  v_start_date date := (date_trunc('month', v_today::timestamp)::date - interval '1 month')::date;
  v_rows integer;
  v_written integer := 0;
  v_deleted integer := 0;
  v_guard jsonb;
  v_warning text;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('refresh_partner_company_sales_daily')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'already_running');
  END IF;

  SELECT count(*)::integer
  INTO v_rows
  FROM public.sales s
  WHERE public.busy_sales_date(s."VchDate") BETWEEN v_start_date AND v_today;

  v_guard := public.partner_company_sales_evaluate_source_volume_guard(v_start_date, v_today, v_clock);

  IF NOT coalesce((v_guard->>'allow')::boolean, false) THEN
    INSERT INTO public.partner_company_sales_sync_state (id, consecutive_guard_failures, last_guard_failed_at)
    VALUES (1, 1, v_clock)
    ON CONFLICT (id) DO UPDATE SET
      consecutive_guard_failures = public.partner_company_sales_sync_state.consecutive_guard_failures + 1,
      last_guard_failed_at = v_clock;

    RETURN jsonb_build_object(
      'success', false,
      'error', 'source_volume_guard',
      'source_rows', v_rows,
      'range_start', v_start_date,
      'range_end', v_today,
      'guard', v_guard
    );
  END IF;

  IF coalesce((v_guard->>'force')::boolean, false) THEN
    v_warning := v_guard->>'reason';
  END IF;

  DROP TABLE IF EXISTS tmp_partner_company_sales_daily;
  CREATE TEMP TABLE tmp_partner_company_sales_daily ON COMMIT DROP AS
  SELECT
    c.id AS partner_company_id,
    public.busy_sales_date(s."VchDate") AS sale_date,
    sum(public.partner_sales_line_value_gst(
          public.busy_sales_number(s."Taxableamt"),
          public.busy_sales_number(s."netAmount"),
          public.busy_sales_number(s."Qty")
        ))::numeric(18, 2) AS value_gst_inc,
    sum(public.partner_sales_line_value_pre_tax(
          public.busy_sales_number(s."Taxableamt")
        ))::numeric(18, 2) AS value_pre_tax,
    count(*)::integer AS line_count
  FROM public.partner_companies c
  JOIN public.sales s ON public.partner_sales_line_matches_company(
    c.display_name,
    c.brand_keys,
    s."ItemmainGrp",
    s."ItemGrp"
  )
  WHERE c.is_active
    AND public.busy_sales_date(s."VchDate") BETWEEN v_start_date AND v_today
  GROUP BY c.id, public.busy_sales_date(s."VchDate");

  INSERT INTO public.partner_company_sales_daily AS d (
    partner_company_id, sale_date, value_gst_inc, value_pre_tax, line_count, refreshed_at
  )
  SELECT t.partner_company_id, t.sale_date, t.value_gst_inc, t.value_pre_tax, t.line_count, now()
  FROM tmp_partner_company_sales_daily t
  ON CONFLICT (partner_company_id, sale_date) DO UPDATE SET
    value_gst_inc = EXCLUDED.value_gst_inc,
    value_pre_tax = EXCLUDED.value_pre_tax,
    line_count = EXCLUDED.line_count,
    refreshed_at = EXCLUDED.refreshed_at
  WHERE d.value_gst_inc IS DISTINCT FROM EXCLUDED.value_gst_inc
     OR d.value_pre_tax IS DISTINCT FROM EXCLUDED.value_pre_tax
     OR d.line_count IS DISTINCT FROM EXCLUDED.line_count;

  GET DIAGNOSTICS v_written = ROW_COUNT;

  DELETE FROM public.partner_company_sales_daily d
  WHERE d.sale_date BETWEEN v_start_date AND v_today
    AND NOT EXISTS (
      SELECT 1 FROM tmp_partner_company_sales_daily t
      WHERE t.partner_company_id = d.partner_company_id
        AND t.sale_date = d.sale_date
    );
  GET DIAGNOSTICS v_deleted = ROW_COUNT;

  INSERT INTO public.partner_sales_source_lines_by_day (sale_date, line_count, refreshed_at)
  SELECT
    public.busy_sales_date(s."VchDate") AS sale_date,
    count(*)::integer AS line_count,
    v_clock
  FROM public.sales s
  WHERE public.busy_sales_date(s."VchDate") BETWEEN v_start_date AND v_today
  GROUP BY public.busy_sales_date(s."VchDate")
  ON CONFLICT (sale_date) DO UPDATE SET
    line_count = EXCLUDED.line_count,
    refreshed_at = EXCLUDED.refreshed_at;

  DELETE FROM public.partner_sales_source_lines_by_day d
  WHERE d.sale_date < v_start_date;

  INSERT INTO public.partner_company_sales_sync_state (
    id, window_start, window_end, source_line_count, refreshed_at,
    consecutive_guard_failures, last_guard_failed_at
  )
  VALUES (1, v_start_date, v_today, v_rows, v_clock, 0, NULL)
  ON CONFLICT (id) DO UPDATE SET
    window_start = EXCLUDED.window_start,
    window_end = EXCLUDED.window_end,
    source_line_count = EXCLUDED.source_line_count,
    refreshed_at = EXCLUDED.refreshed_at,
    consecutive_guard_failures = 0,
    last_guard_failed_at = NULL;

  RETURN jsonb_build_object(
    'success', true,
    'range_start', v_start_date,
    'range_end', v_today,
    'source_rows', v_rows,
    'rows_written', v_written,
    'rows_deleted', v_deleted,
    'guard', v_guard,
    'warning', v_warning
  );
END;
$fn$;

REVOKE ALL ON FUNCTION public.refresh_partner_company_sales_daily(timestamptz)
  FROM PUBLIC, anon, authenticated, company_rep;

CREATE OR REPLACE FUNCTION public.partner_sales_summary(p_company_id integer DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_month_start date := date_trunc('month', v_today::timestamp)::date;
  v_prev_month_start date := (v_month_start - interval '1 month')::date;
  v_prev_month_last date := (v_month_start - interval '1 day')::date;
  v_dom integer := extract(day FROM v_today)::integer;
  v_prev_compare_end date := least(v_prev_month_start + (v_dom - 1), v_prev_month_last);
  v_today_gst numeric;
  v_mtd_gst numeric;
  v_prev_mtd_gst numeric;
  v_latest_bill date;
  v_refreshed timestamptz;
BEGIN
  SELECT coalesce(sum(value_gst_inc), 0) INTO v_today_gst
  FROM public.partner_company_sales_daily
  WHERE partner_company_id = v_company_id AND sale_date = v_today;

  SELECT coalesce(sum(value_gst_inc), 0) INTO v_mtd_gst
  FROM public.partner_company_sales_daily
  WHERE partner_company_id = v_company_id AND sale_date BETWEEN v_month_start AND v_today;

  SELECT coalesce(sum(value_gst_inc), 0) INTO v_prev_mtd_gst
  FROM public.partner_company_sales_daily
  WHERE partner_company_id = v_company_id AND sale_date BETWEEN v_prev_month_start AND v_prev_compare_end;

  SELECT max(sale_date), max(refreshed_at)
  INTO v_latest_bill, v_refreshed
  FROM public.partner_company_sales_daily
  WHERE partner_company_id = v_company_id
    AND sale_date <= v_today
    AND value_gst_inc <> 0;

  IF v_refreshed IS NULL THEN
    SELECT refreshed_at INTO v_refreshed FROM public.partner_company_sales_sync_state WHERE id = 1;
  END IF;

  RETURN jsonb_build_object(
    'company_id', v_company_id,
    'today_gst', v_today_gst,
    'month_to_date_gst', v_mtd_gst,
    'last_month_to_same_date_gst', v_prev_mtd_gst,
    'month_start', v_month_start,
    'today', v_today,
    'last_month_compare_end', v_prev_compare_end,
    'latest_bill_date', v_latest_bill,
    'refreshed_at', v_refreshed,
    'includes_gst', true
  );
END;
$fn$;

REVOKE ALL ON FUNCTION public.partner_sales_summary(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.partner_sales_summary(integer) TO authenticated, company_rep;

DO $cron$
BEGIN
  PERFORM cron.schedule(
    'partner-company-sales-daily',
    '40 4-16 * * *',
    $job$SELECT public.refresh_partner_company_sales_daily();$job$
  );
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'pg_cron unavailable; schedule partner-company-sales-daily manually';
END
$cron$;