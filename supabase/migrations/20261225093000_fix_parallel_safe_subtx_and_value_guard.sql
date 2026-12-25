-- Fix parallel-worker subtransaction corruption of sales_achievement_daily.
--
-- Root cause (run 34320, 2026-12-25 20:35 UTC):
--   busy_sales_number / busy_sales_date were marked PARALLEL SAFE but used
--   EXCEPTION WHEN OTHERS (opens a subtransaction). CREATE TEMP TABLE ... AS
--   SELECT on the full FY allowed parallel workers; each call threw
--   "cannot start subtransactions during a parallel operation", caught its
--   own error, and silently returned 0 / NULL — writing 0.00 across ~10.9k
--   rows and dropping half the dates.
--
-- Fix (Lidl-grade defense in depth):
--   1) Rewrite busy_sales_number as pure SQL (no EXCEPTION) — genuinely
--      PARALLEL SAFE.
--   2) Mark busy_sales_date PARALLEL UNSAFE via catalog-only ALTER FUNCTION
--      (keeps IMMUTABLE; ZERO index rebuild / ZERO lock on public.sales).
--   3) Pin refresh to max_parallel_workers_per_gather=0 (SET LOCAL).
--   4) Post-stage monetary value sanity guard before any DELETE/INSERT.
--
-- STRICT: does not touch Busy live tables (sales, ledger, customersos,
-- stock_*, items) and does not alter any index on public.sales.
-- Preserves PR #8 behavior: FY completeness gate, same-range volume guard,
-- diff-only date writes, advisory lock, cron schedules.

-- ---------------------------------------------------------------------------
-- 1) busy_sales_number: eliminate subtransactions completely
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.busy_sales_number(p_value text)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'pg_catalog'
AS $num$
  SELECT CASE
    WHEN cleaned ~ '^-?([0-9]+(\.[0-9]*)?|\.[0-9]+)$'
      THEN cleaned::numeric
    ELSE 0::numeric
  END
  FROM (
    SELECT regexp_replace(coalesce(p_value, ''), '[^0-9.-]', '', 'g') AS cleaned
  ) AS t;
$num$;

REVOKE ALL ON FUNCTION public.busy_sales_number(text)
  FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 2) busy_sales_date: catalog-only PARALLEL UNSAFE (no body change → no
--    index rebuild on idx_sales_busy_sales_date / no lock on public.sales)
-- ---------------------------------------------------------------------------
ALTER FUNCTION public.busy_sales_date(text) PARALLEL UNSAFE;

-- normalize_sales_dimension is already pure LANGUAGE sql IMMUTABLE PARALLEL
-- SAFE with no EXCEPTION block (see 20260711143428). Left untouched.

-- ---------------------------------------------------------------------------
-- 3 + 4) refresh: pin single-threaded + post-stage value sanity guard
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.refresh_sales_achievement_daily(
  p_start_date DATE,
  p_end_date DATE,
  p_refresh_kind TEXT DEFAULT 'recent'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_run_id BIGINT;
  v_source_rows INTEGER := 0;
  v_aggregate_rows INTEGER := 0;
  v_dates_changed INTEGER := 0;
  v_source_max DATE;
  v_unmatched_salesperson_rows INTEGER := 0;
  v_unmatched_salesperson_value NUMERIC := 0;
  v_unmatched_category_rows INTEGER := 0;
  v_unmatched_category_value NUMERIC := 0;
  v_unmapped_segment_id BIGINT;
  v_previous_source_rows INTEGER := 0;
  v_guard_fy RECORD;
  v_fy_source_rows INTEGER := 0;
  v_fy_baseline_rows INTEGER := 0;
  v_staged_rows INTEGER := 0;
  v_staged_nonzero_rows INTEGER := 0;
  v_staged_abs_net NUMERIC := 0;
  v_staged_taxable NUMERIC := 0;
  v_existing_taxable NUMERIC := 0;
BEGIN
  IF p_start_date IS NULL OR p_end_date IS NULL OR p_start_date > p_end_date THEN
    RAISE EXCEPTION 'invalid_refresh_range';
  END IF;

  IF p_refresh_kind NOT IN ('recent', 'financial_year', 'mapping', 'backfill') THEN
    RAISE EXCEPTION 'invalid_refresh_kind';
  END IF;

  IF NOT pg_try_advisory_xact_lock(hashtext('refresh_sales_achievement_daily')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'refresh_already_running');
  END IF;

  -- Defense-in-depth: never spawn parallel workers during refresh (avoids
  -- subtransaction traps + caps peak work_mem on Micro).
  PERFORM set_config('max_parallel_workers_per_gather', '0', true);

  SELECT id INTO v_unmapped_segment_id
  FROM public.sales_segments WHERE is_unmapped = true LIMIT 1;

  INSERT INTO public.sales_achievement_refresh_runs(refresh_kind, range_start, range_end, status)
  VALUES (p_refresh_kind, p_start_date, p_end_date, 'running')
  RETURNING id INTO v_run_id;

  -- Whole-FY completeness gate. Same-range volume guard is blind when midnight
  -- shifts (range_start, range_end). Compare each intersecting FY's live sales
  -- row count (indexable via busy_sales_date) to the last completed
  -- financial_year run for that FY. Baseline 0 = bootstrap / new FY: allow.
  -- Applies to recent/financial_year/mapping/backfill once a baseline exists so
  -- a partial Busy upload cannot wipe or corrupt the rollup.
  FOR v_guard_fy IN
    SELECT fy.id, fy.starts_on, fy.ends_on, fy.history_fyear_key, fy.label
    FROM public.financial_years fy
    WHERE fy.starts_on <= p_end_date
      AND fy.ends_on >= p_start_date
    ORDER BY fy.starts_on
  LOOP
    v_fy_source_rows := 0;
    v_fy_baseline_rows := 0;

    SELECT count(*)
    INTO v_fy_source_rows
    FROM public.sales s
    WHERE public.busy_sales_date(s."VchDate") BETWEEN v_guard_fy.starts_on AND v_guard_fy.ends_on
      AND trim(s."FYear") = v_guard_fy.history_fyear_key;

    SELECT source_rows
    INTO v_fy_baseline_rows
    FROM public.sales_achievement_refresh_runs
    WHERE status = 'completed'
      AND refresh_kind = 'financial_year'
      AND range_start = v_guard_fy.starts_on
      AND range_end = v_guard_fy.ends_on
      AND id <> v_run_id
    ORDER BY completed_at DESC NULLS LAST, id DESC
    LIMIT 1;

    IF NOT FOUND THEN
      v_fy_baseline_rows := 0;
    END IF;

    IF v_fy_baseline_rows > 0 AND v_fy_source_rows < v_fy_baseline_rows * 0.95 THEN
      UPDATE public.sales_achievement_refresh_runs
      SET status = 'failed',
          source_rows = v_fy_source_rows,
          error_message = 'fy_completeness_guard',
          completed_at = now()
      WHERE id = v_run_id;

      RETURN jsonb_build_object(
        'success', false,
        'error', 'fy_completeness_guard',
        'financial_year', v_guard_fy.label,
        'source_rows', v_fy_source_rows,
        'expected_minimum_rows', floor(v_fy_baseline_rows * 0.95),
        'baseline_source_rows', v_fy_baseline_rows
      );
    END IF;
  END LOOP;

  SELECT
    count(*),
    max(public.busy_sales_date(s."VchDate")),
    count(*) FILTER (WHERE a.salesperson_user_id IS NULL),
    coalesce(sum(abs(public.busy_sales_number(s."Taxableamt")))
      FILTER (WHERE a.salesperson_user_id IS NULL), 0),
    count(*) FILTER (
      WHERE a.salesperson_user_id IS NOT NULL
        AND tm.sales_segment_id IS NULL
        AND gm.sales_segment_id IS NULL
    ),
    coalesce(sum(abs(public.busy_sales_number(s."Taxableamt"))) FILTER (
      WHERE a.salesperson_user_id IS NOT NULL
        AND tm.sales_segment_id IS NULL
        AND gm.sales_segment_id IS NULL
    ), 0)
  INTO
    v_source_rows,
    v_source_max,
    v_unmatched_salesperson_rows,
    v_unmatched_salesperson_value,
    v_unmatched_category_rows,
    v_unmatched_category_value
  FROM public.sales s
  JOIN public.financial_years fy ON fy.history_fyear_key = trim(s."FYear")
  LEFT JOIN public.salesperson_source_aliases a
    ON a.normalized_source_name = coalesce(
      nullif(public.normalize_sales_dimension(s."Salesman"), ''),
      'direct'
    )
  LEFT JOIN public.sales_target_segment_members tm
    ON tm.financial_year_id = fy.id
   AND tm.salesperson_user_id = a.salesperson_user_id
   AND tm.normalized_source_group = public.normalize_sales_dimension(s."ItemmainGrp")
  LEFT JOIN public.sales_segment_members gm
    ON gm.financial_year_id = fy.id
   AND gm.normalized_source_group = public.normalize_sales_dimension(s."ItemmainGrp")
  WHERE public.busy_sales_date(s."VchDate") BETWEEN p_start_date AND p_end_date;

  -- Same-range volume guard (unchanged semantics). Blind at midnight when the
  -- recent window shifts; FY completeness gate above covers that case.
  SELECT coalesce(max(source_rows), 0)
  INTO v_previous_source_rows
  FROM public.sales_achievement_refresh_runs
  WHERE status = 'completed'
    AND range_start = p_start_date
    AND range_end = p_end_date
    AND id <> v_run_id;

  IF v_previous_source_rows > 0 AND v_source_rows < v_previous_source_rows * 0.8 THEN
    UPDATE public.sales_achievement_refresh_runs
    SET status = 'failed',
        source_rows = v_source_rows,
        source_max_voucher_date = v_source_max,
        error_message = 'source_volume_guard',
        completed_at = now()
    WHERE id = v_run_id;

    RETURN jsonb_build_object(
      'success', false,
      'error', 'source_volume_guard',
      'source_rows', v_source_rows,
      'expected_minimum_rows', floor(v_previous_source_rows * 0.8)
    );
  END IF;

  -- Stage the new aggregates for the requested range, then write only dates
  -- whose salesperson/segment distribution or metrics actually changed.
  DROP TABLE IF EXISTS tmp_sales_achievement_stage;
  CREATE TEMP TABLE tmp_sales_achievement_stage ON COMMIT DROP AS
  SELECT
    public.busy_sales_date(s."VchDate") AS sales_date,
    fy.id AS financial_year_id,
    a.salesperson_user_id,
    coalesce(tm.sales_segment_id, gm.sales_segment_id, v_unmapped_segment_id) AS sales_segment_id,
    sum(greatest(public.busy_sales_number(s."Taxableamt"), 0))::numeric(18,2) AS taxable_sales,
    sum(abs(least(public.busy_sales_number(s."Taxableamt"), 0)))::numeric(18,2) AS return_value,
    sum(public.busy_sales_number(s."Taxableamt"))::numeric(18,2) AS net_achievement,
    count(DISTINCT concat_ws('|', s."FYear", s."VchCode"))::integer AS invoice_count,
    count(*)::integer AS sales_line_count
  FROM public.sales s
  JOIN public.financial_years fy ON fy.history_fyear_key = trim(s."FYear")
  JOIN public.salesperson_source_aliases a
    ON a.normalized_source_name = coalesce(
      nullif(public.normalize_sales_dimension(s."Salesman"), ''),
      'direct'
    )
  LEFT JOIN public.sales_target_segment_members tm
    ON tm.financial_year_id = fy.id
   AND tm.salesperson_user_id = a.salesperson_user_id
   AND tm.normalized_source_group = public.normalize_sales_dimension(s."ItemmainGrp")
  LEFT JOIN public.sales_segment_members gm
    ON gm.financial_year_id = fy.id
   AND gm.normalized_source_group = public.normalize_sales_dimension(s."ItemmainGrp")
  WHERE public.busy_sales_date(s."VchDate") BETWEEN p_start_date AND p_end_date
  GROUP BY
    public.busy_sales_date(s."VchDate"),
    fy.id,
    a.salesperson_user_id,
    coalesce(tm.sales_segment_id, gm.sales_segment_id, v_unmapped_segment_id);

  -- Post-stage monetary value sanity guard (circuit breaker). Runs BEFORE any
  -- DELETE/INSERT on sales_achievement_daily so a corrupted stage leaves the
  -- rollup completely untouched.
  SELECT
    count(*)::integer,
    count(*) FILTER (
      WHERE taxable_sales <> 0 OR return_value <> 0 OR net_achievement <> 0
    )::integer,
    coalesce(sum(abs(net_achievement)), 0),
    coalesce(sum(taxable_sales), 0)
  INTO
    v_staged_rows,
    v_staged_nonzero_rows,
    v_staged_abs_net,
    v_staged_taxable
  FROM tmp_sales_achievement_stage;

  SELECT coalesce(sum(taxable_sales), 0)
  INTO v_existing_taxable
  FROM public.sales_achievement_daily
  WHERE sales_date BETWEEN p_start_date AND p_end_date;

  -- Guard A: zero-value corruption (parallel-subtx silent 0s, empty stage, etc.)
  IF v_source_rows >= 100
     AND (
       v_staged_rows = 0
       OR v_staged_nonzero_rows = 0
       OR v_staged_abs_net = 0
     )
  THEN
    UPDATE public.sales_achievement_refresh_runs
    SET status = 'failed',
        source_rows = v_source_rows,
        source_max_voucher_date = v_source_max,
        error_message = 'staged_value_sanity_guard',
        completed_at = now()
    WHERE id = v_run_id;

    RETURN jsonb_build_object(
      'success', false,
      'error', 'staged_value_sanity_guard',
      'guard', 'zero_value',
      'source_rows', v_source_rows,
      'staged_rows', v_staged_rows,
      'staged_nonzero_rows', v_staged_nonzero_rows,
      'staged_abs_net', v_staged_abs_net,
      'staged_taxable', v_staged_taxable,
      'existing_taxable', v_existing_taxable
    );
  END IF;

  -- Guard B: FY value-collapse (>20% taxable drop vs existing rollup).
  -- Recovery from a corrupted low state (staged >> existing) passes immediately.
  IF p_refresh_kind = 'financial_year'
     AND v_existing_taxable > 0
     AND v_staged_taxable < v_existing_taxable * 0.80
  THEN
    UPDATE public.sales_achievement_refresh_runs
    SET status = 'failed',
        source_rows = v_source_rows,
        source_max_voucher_date = v_source_max,
        error_message = 'staged_value_sanity_guard',
        completed_at = now()
    WHERE id = v_run_id;

    RETURN jsonb_build_object(
      'success', false,
      'error', 'staged_value_sanity_guard',
      'guard', 'fy_value_collapse',
      'source_rows', v_source_rows,
      'staged_rows', v_staged_rows,
      'staged_nonzero_rows', v_staged_nonzero_rows,
      'staged_abs_net', v_staged_abs_net,
      'staged_taxable', v_staged_taxable,
      'existing_taxable', v_existing_taxable,
      'expected_minimum_taxable', v_existing_taxable * 0.80
    );
  END IF;

  DROP TABLE IF EXISTS tmp_sales_achievement_changed_dates;
  CREATE TEMP TABLE tmp_sales_achievement_changed_dates ON COMMIT DROP AS
  WITH existing AS (
    SELECT
      sales_date,
      financial_year_id,
      salesperson_user_id,
      sales_segment_id,
      taxable_sales,
      return_value,
      net_achievement,
      invoice_count,
      sales_line_count
    FROM public.sales_achievement_daily
    WHERE sales_date BETWEEN p_start_date AND p_end_date
  ),
  staged AS (
    SELECT
      sales_date,
      financial_year_id,
      salesperson_user_id,
      sales_segment_id,
      taxable_sales,
      return_value,
      net_achievement,
      invoice_count,
      sales_line_count
    FROM tmp_sales_achievement_stage
  ),
  changed AS (
    -- New or modified grains always rewrite their sales_date.
    SELECT sales_date FROM (
      SELECT * FROM staged
      EXCEPT
      SELECT * FROM existing
    ) added_or_changed
    UNION
    -- Removed grains: for recent refreshes, only when the date still has some
    -- staged rows (distribution/metric change). A date that vanishes entirely
    -- from public.sales is left untouched by recent jobs so a slightly-short
    -- Busy upload cannot blank a good day; financial_year / mapping / backfill
    -- still clear genuinely empty dates after the FY completeness gate passes.
    SELECT removed.sales_date FROM (
      SELECT * FROM existing
      EXCEPT
      SELECT * FROM staged
    ) removed
    WHERE p_refresh_kind <> 'recent'
       OR EXISTS (
         SELECT 1
         FROM staged s
         WHERE s.sales_date = removed.sales_date
       )
  )
  SELECT DISTINCT sales_date FROM changed;

  SELECT count(*)::integer
  INTO v_dates_changed
  FROM tmp_sales_achievement_changed_dates;

  IF v_dates_changed > 0 THEN
    DELETE FROM public.sales_achievement_daily d
    WHERE d.sales_date IN (SELECT c.sales_date FROM tmp_sales_achievement_changed_dates c);

    INSERT INTO public.sales_achievement_daily(
      sales_date,
      financial_year_id,
      salesperson_user_id,
      sales_segment_id,
      taxable_sales,
      return_value,
      net_achievement,
      invoice_count,
      sales_line_count,
      refreshed_at
    )
    SELECT
      s.sales_date,
      s.financial_year_id,
      s.salesperson_user_id,
      s.sales_segment_id,
      s.taxable_sales,
      s.return_value,
      s.net_achievement,
      s.invoice_count,
      s.sales_line_count,
      now()
    FROM tmp_sales_achievement_stage s
    WHERE s.sales_date IN (SELECT c.sales_date FROM tmp_sales_achievement_changed_dates c);

    GET DIAGNOSTICS v_aggregate_rows = ROW_COUNT;
  END IF;

  UPDATE public.sales_achievement_refresh_runs
  SET status = 'completed',
      source_rows = v_source_rows,
      aggregate_rows = v_aggregate_rows,
      source_max_voucher_date = v_source_max,
      unmatched_salesperson_rows = v_unmatched_salesperson_rows,
      unmatched_salesperson_value = v_unmatched_salesperson_value,
      unmatched_category_rows = v_unmatched_category_rows,
      unmatched_category_value = v_unmatched_category_value,
      completed_at = now()
  WHERE id = v_run_id;

  RETURN jsonb_build_object(
    'success', true,
    'run_id', v_run_id,
    'source_rows', v_source_rows,
    'aggregate_rows', v_aggregate_rows,
    'dates_changed', v_dates_changed,
    'source_max_voucher_date', v_source_max,
    'unmatched_salesperson_rows', v_unmatched_salesperson_rows,
    'unmatched_salesperson_value', v_unmatched_salesperson_value,
    'unmatched_category_rows', v_unmatched_category_rows,
    'unmatched_category_value', v_unmatched_category_value
  );
EXCEPTION WHEN OTHERS THEN
  IF v_run_id IS NOT NULL THEN
    UPDATE public.sales_achievement_refresh_runs
    SET status = 'failed', error_message = SQLERRM, completed_at = now()
    WHERE id = v_run_id;
  END IF;
  RAISE;
END;
$fn$;

REVOKE ALL ON FUNCTION public.refresh_sales_achievement_daily(DATE, DATE, TEXT)
  FROM PUBLIC, anon, authenticated;
