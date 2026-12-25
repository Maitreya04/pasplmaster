-- Verification for 20261225093000_fix_parallel_safe_subtx_and_value_guard.
-- Run in Supabase SQL Editor after deploying the migration. Read-only.
-- Does not touch Busy live tables or rebuild indexes.

-- 1) busy_sales_number: pure SQL, IMMUTABLE, PARALLEL SAFE, no EXCEPTION
SELECT
  p.proname,
  l.lanname AS language,
  p.provolatile,
  p.proparallel,
  pg_get_functiondef(p.oid) LIKE '%EXCEPTION%' AS has_exception_block,
  pg_get_functiondef(p.oid) LIKE '%LANGUAGE sql%' AS is_language_sql
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_language l ON l.oid = p.prolang
WHERE n.nspname = 'public'
  AND p.proname = 'busy_sales_number'
  AND pg_get_function_identity_arguments(p.oid) = 'text';

-- Expect: language=sql, provolatile=i (immutable), proparallel=s (safe),
--         has_exception_block=false, is_language_sql=true

-- 2) busy_sales_date: still IMMUTABLE, now PARALLEL UNSAFE (catalog-only)
SELECT
  p.proname,
  l.lanname AS language,
  p.provolatile,
  p.proparallel,
  pg_get_functiondef(p.oid) LIKE '%EXCEPTION WHEN OTHERS%' AS still_has_exception
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_language l ON l.oid = p.prolang
WHERE n.nspname = 'public'
  AND p.proname = 'busy_sales_date'
  AND pg_get_function_identity_arguments(p.oid) = 'text';

-- Expect: proparallel=u (unsafe), provolatile=i, still_has_exception=true
-- (body unchanged — idx_sales_busy_sales_date was NOT rebuilt)

-- 3) normalize_sales_dimension: pure SQL, no EXCEPTION, PARALLEL SAFE
SELECT
  p.proname,
  l.lanname AS language,
  p.provolatile,
  p.proparallel,
  pg_get_functiondef(p.oid) LIKE '%EXCEPTION%' AS has_exception_block
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_language l ON l.oid = p.prolang
WHERE n.nspname = 'public'
  AND p.proname = 'normalize_sales_dimension'
  AND pg_get_function_identity_arguments(p.oid) = 'text';

-- Expect: language=sql, proparallel=s, has_exception_block=false

-- 4) Expression index on public.sales still present (untouched)
SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'public'
  AND tablename = 'sales'
  AND indexname = 'idx_sales_busy_sales_date';

-- Expect: one row; definition still references busy_sales_date("VchDate")

-- 5) refresh_sales_achievement_daily body: parallel pin + value guard + PR #8 gates
SELECT
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%max_parallel_workers_per_gather%' AS has_parallel_pin,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%staged_value_sanity_guard%' AS has_value_guard,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%fy_completeness_guard%' AS has_fy_gate,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%tmp_sales_achievement_changed_dates%' AS has_diff_writes,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%source_volume_guard%' AS has_volume_guard,
  pg_get_functiondef('public.refresh_sales_achievement_daily(date,date,text)'::regprocedure)
    LIKE '%pg_try_advisory_xact_lock%' AS has_advisory_lock;

-- Expect: all true

-- 6) Cron schedules unchanged from PR #8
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

-- 7) busy_sales_number smoke tests (safe casting, no subtransactions)
SELECT
  public.busy_sales_number('1234.56') AS n1,
  public.busy_sales_number('-99.5') AS n2,
  public.busy_sales_number('.5') AS n3,
  public.busy_sales_number('-.5') AS n4,
  public.busy_sales_number('1,234.56') AS n5,
  public.busy_sales_number('') AS n6,
  public.busy_sales_number(NULL) AS n7,
  public.busy_sales_number('abc') AS n8,
  public.busy_sales_number('-') AS n9,
  public.busy_sales_number('.') AS n10,
  public.busy_sales_number('-.') AS n11;

-- Expect: 1234.56, -99.5, 0.5, -0.5, 1234.56, 0, 0, 0, 0, 0, 0

-- 8) Latest refresh runs (look for staged_value_sanity_guard failures if any)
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
