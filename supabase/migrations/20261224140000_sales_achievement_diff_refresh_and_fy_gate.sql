-- Harden sales achievement refresh for Busy partial syncs and Micro memory.
--
-- 1) Whole-FY completeness gate (95% of last completed financial_year run)
--    closes the midnight range-shift loophole in the same-range volume guard.
-- 2) Diff-only DELETE+INSERT by sales_date avoids rewriting ~59k unchanged rows.
-- 3) Recent window widens to 14 days so backdated Busy edits land before nightly.
-- 4) Cron: recent hourly at :05 (after Busy :49 upload); mid-day FY at :20 past
--    11 UTC (avoids locking against the :05 recent job).
--
-- STRICT: does not rename, retype, index, trigger, or mutate public.sales (or
-- other Busy live tables). Uses only existing sales indexes.

CREATE OR REPLACE FUNCTION public.refresh_sales_achievement_daily(
  p_start_date DATE,
  p_end_date DATE,
  p_refresh_kind TEXT DEFAULT 'recent'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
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
$$;

REVOKE ALL ON FUNCTION public.refresh_sales_achievement_daily(DATE, DATE, TEXT)
  FROM PUBLIC, anon, authenticated;

-- Capture backdated Busy edits/cancellations for two weeks, not just yesterday.
CREATE OR REPLACE FUNCTION public.refresh_recent_sales_achievement()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.refresh_sales_achievement_daily(
    ((now() AT TIME ZONE 'Asia/Kolkata')::date - 14),
    (now() AT TIME ZONE 'Asia/Kolkata')::date,
    'recent'
  );
$$;

REVOKE ALL ON FUNCTION public.refresh_recent_sales_achievement()
  FROM PUBLIC, anon, authenticated;

-- Hourly recent refresh at :05 — after Busy :49 uploads and 75% fewer runs
-- than */15. Mid-day FY sweep at 11:20 UTC (15 minutes after the :05 recent
-- job, ~29 minutes before Busy :49) so it does not lose the advisory lock to
-- refresh_already_running; keep the existing nightly FY sweep at 20:35 UTC.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM cron.job WHERE jobname = 'refresh-recent-sales-achievement'
  ) THEN
    PERFORM cron.alter_job(
      job_id := (
        SELECT jobid FROM cron.job WHERE jobname = 'refresh-recent-sales-achievement'
      ),
      schedule := '5 * * * *'
    );
  ELSE
    PERFORM cron.schedule(
      'refresh-recent-sales-achievement',
      '5 * * * *',
      'SELECT public.refresh_recent_sales_achievement()'
    );
  END IF;

  IF EXISTS (
    SELECT 1 FROM cron.job WHERE jobname = 'refresh-active-fy-sales-achievement'
  ) THEN
    PERFORM cron.alter_job(
      job_id := (
        SELECT jobid FROM cron.job WHERE jobname = 'refresh-active-fy-sales-achievement'
      ),
      schedule := '35 20 * * *'
    );
  ELSE
    PERFORM cron.schedule(
      'refresh-active-fy-sales-achievement',
      '35 20 * * *',
      'SELECT public.refresh_active_fy_sales_achievement()'
    );
  END IF;

  IF EXISTS (
    SELECT 1
    FROM cron.job
    WHERE jobname = 'refresh-active-fy-sales-achievement-midday'
  ) THEN
    PERFORM cron.alter_job(
      job_id := (
        SELECT jobid
        FROM cron.job
        WHERE jobname = 'refresh-active-fy-sales-achievement-midday'
      ),
      schedule := '20 11 * * *'
    );
  ELSE
    PERFORM cron.schedule(
      'refresh-active-fy-sales-achievement-midday',
      '20 11 * * *',
      'SELECT public.refresh_active_fy_sales_achievement()'
    );
  END IF;
END;
$$;

-- Match dashboard freshness to the hourly recent cadence (was 10 minutes when
-- recent ran every 15 minutes).
-- Use tagged dollar quotes so inner string literals do not close this DO block.
DO $patch$
DECLARE
  v_function_definition TEXT;
  v_updated_definition TEXT;
BEGIN
  SELECT pg_get_functiondef('public.get_my_sales_pace(date,bigint)'::regprocedure)
  INTO v_function_definition;

  v_updated_definition := replace(
    v_function_definition,
    $lit$v_latest_refresh < now() - interval '10 minutes'$lit$,
    $lit$v_latest_refresh < now() - interval '75 minutes'$lit$
  );

  IF v_updated_definition = v_function_definition THEN
    -- Already updated, or an older definition without the sync-health patch.
    v_updated_definition := replace(
      v_function_definition,
      $lit$'is_stale', v_latest_refresh IS NULL OR v_latest_refresh < now() - interval '10 minutes'$lit$,
      $lit$'is_stale', v_latest_refresh IS NULL OR v_latest_refresh < now() - interval '75 minutes'$lit$
    );
  END IF;

  IF v_updated_definition = v_function_definition THEN
    RAISE NOTICE 'get_my_sales_pace stale interval already updated or unexpected; skipping';
  ELSE
    EXECUTE v_updated_definition;
  END IF;
END;
$patch$;

REVOKE ALL ON FUNCTION public.get_my_sales_pace(DATE, BIGINT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_sales_pace(DATE, BIGINT) TO authenticated;
