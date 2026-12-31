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
  id                 smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  window_start       date,
  window_end         date,
  source_line_count  integer NOT NULL DEFAULT 0,
  refreshed_at       timestamptz
);

ALTER TABLE public.partner_company_sales_daily ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_company_sales_sync_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_company_sales_daily, public.partner_company_sales_sync_state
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

CREATE OR REPLACE FUNCTION public.refresh_partner_company_sales_daily()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET max_parallel_workers_per_gather = 0
SET statement_timeout = '180s'
AS $fn$
DECLARE
  v_today date := ((now() AT TIME ZONE 'Asia/Kolkata')::timestamp)::date;
  v_start_date date := (date_trunc('month', v_today::timestamp)::date - interval '1 month')::date;
  v_rows integer;
  v_prev_rows integer;
  v_previous_end date;
  v_written integer := 0;
  v_deleted integer := 0;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('refresh_partner_company_sales_daily')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'already_running');
  END IF;

  SELECT count(*)
  INTO v_rows
  FROM public.sales s
  WHERE public.busy_sales_date(s."VchDate") BETWEEN v_start_date AND v_today;

  SELECT source_line_count, window_end
  INTO v_prev_rows, v_previous_end
  FROM public.partner_company_sales_sync_state
  WHERE id = 1;

  IF coalesce(v_prev_rows, 0) > 0 THEN
    IF extract(day FROM v_today) = 1 THEN
      IF v_rows < v_prev_rows * 0.75 THEN
        RETURN jsonb_build_object('success', false, 'error', 'source_volume_guard',
                                   'rows', v_rows, 'previous', v_prev_rows, 'note', 'month_start');
      END IF;
    ELSIF v_previous_end = v_today - 1 AND v_rows < v_prev_rows THEN
      RETURN jsonb_build_object('success', false, 'error', 'source_volume_guard',
                                 'rows', v_rows, 'previous', v_prev_rows, 'note', 'row_count_dropped');
    ELSIF v_rows < v_prev_rows * 0.8 THEN
      RETURN jsonb_build_object('success', false, 'error', 'source_volume_guard',
                                 'rows', v_rows, 'previous', v_prev_rows);
    END IF;
  END IF;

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

  INSERT INTO public.partner_company_sales_sync_state (id, window_start, window_end, source_line_count, refreshed_at)
  VALUES (1, v_start_date, v_today, v_rows, now())
  ON CONFLICT (id) DO UPDATE SET
    window_start = EXCLUDED.window_start,
    window_end = EXCLUDED.window_end,
    source_line_count = EXCLUDED.source_line_count,
    refreshed_at = EXCLUDED.refreshed_at;

  RETURN jsonb_build_object(
    'success', true,
    'range_start', v_start_date,
    'range_end', v_today,
    'source_rows', v_rows,
    'rows_written', v_written,
    'rows_deleted', v_deleted
  );
END;
$fn$;

REVOKE ALL ON FUNCTION public.refresh_partner_company_sales_daily()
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