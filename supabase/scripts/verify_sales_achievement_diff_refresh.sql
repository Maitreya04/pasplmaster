-- Verification queries for 20261224140000_sales_achievement_diff_refresh_and_fy_gate.
-- Run in Supabase SQL Editor after deploying the migration. Read-only.

-- 1) Cron schedules
SELECT jobid, jobname, schedule, command
FROM cron.job
WHERE jobname IN (
  'refresh-recent-sales-achievement',
  'refresh-active-fy-sales-achievement',
  'refresh-active-fy-sales-achievement-midday'
)
ORDER BY jobname;

-- Expect:
--   refresh-recent-sales-achievement          | 5 * * * *
--   refresh-active-fy-sales-achievement       | 35 20 * * *
--   refresh-active-fy-sales-achievement-midday| 20 11 * * *
-- Mid-day is :20 (not :05) so it does not collide with the hourly recent job.

-- 2) Recent window is 14 days
SELECT pg_get_functiondef('public.refresh_recent_sales_achievement()'::regprocedure);

-- 3) Function body includes FY gate + diff-only staging
SELECT
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
  LIKE '%fy_completeness_guard%' AS has_fy_gate,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
  LIKE '%tmp_sales_achievement_changed_dates%' AS has_diff_writes,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
  LIKE '%direct%' AS has_blank_salesman_direct;

-- 4) Latest refresh runs (look for dates_changed in app logs / RPC JSON;
--    aggregate_rows should be small on quiet hours)
SELECT
  id,
  refresh_kind,
  range_start,
  range_end,
  status,
  source_rows,
  aggregate_rows,
  error_message,
  started_at,
  completed_at
FROM public.sales_achievement_refresh_runs
ORDER BY id DESC
LIMIT 20;

-- 5) Active FY completeness snapshot (same math as the gate)
WITH active_fy AS (
  SELECT * FROM public.financial_years WHERE is_active = true LIMIT 1
),
live_count AS (
  SELECT count(*) AS source_rows
  FROM public.sales s
  JOIN active_fy fy
    ON trim(s."FYear") = fy.history_fyear_key
  WHERE public.busy_sales_date(s."VchDate") BETWEEN fy.starts_on AND fy.ends_on
),
baseline AS (
  SELECT r.source_rows AS baseline_source_rows, r.completed_at
  FROM public.sales_achievement_refresh_runs r
  JOIN active_fy fy
    ON r.range_start = fy.starts_on
   AND r.range_end = fy.ends_on
  WHERE r.status = 'completed'
    AND r.refresh_kind = 'financial_year'
  ORDER BY r.completed_at DESC NULLS LAST, r.id DESC
  LIMIT 1
)
SELECT
  lc.source_rows AS live_fy_source_rows,
  b.baseline_source_rows,
  floor(b.baseline_source_rows * 0.95) AS gate_minimum,
  lc.source_rows >= coalesce(b.baseline_source_rows, 0) * 0.95 AS would_pass_gate,
  b.completed_at AS baseline_completed_at
FROM live_count lc
LEFT JOIN baseline b ON true;

-- 6) Spot-check: app rollup vs live sales for one salesperson (example window)
-- Replace the name filter as needed.
WITH params AS (
  SELECT
    public.normalize_sales_dimension('Mahendra Rajput') AS norm_name,
    date '2026-12-01' AS d0,
    date '2026-12-24' AS d1
),
live AS (
  SELECT
    round(sum(public.busy_sales_number(s."Taxableamt"))::numeric, 2) AS live_net
  FROM public.sales s
  JOIN public.salesperson_source_aliases a
    ON a.normalized_source_name = coalesce(
      nullif(public.normalize_sales_dimension(s."Salesman"), ''),
      'direct'
    )
  JOIN public.users u ON u.id = a.salesperson_user_id
  JOIN params p ON public.normalize_sales_dimension(u.full_name) = p.norm_name
  WHERE public.busy_sales_date(s."VchDate") BETWEEN p.d0 AND p.d1
),
rollup AS (
  SELECT round(sum(d.net_achievement)::numeric, 2) AS rollup_net
  FROM public.sales_achievement_daily d
  JOIN public.users u ON u.id = d.salesperson_user_id
  JOIN params p ON public.normalize_sales_dimension(u.full_name) = p.norm_name
  WHERE d.sales_date BETWEEN p.d0 AND p.d1
)
SELECT live.live_net, rollup.rollup_net, live.live_net - rollup.rollup_net AS delta
FROM live, rollup;
