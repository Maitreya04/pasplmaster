-- After partner stock home + this migration. Rolls back at end.

BEGIN;

DO $chk$
BEGIN
  ASSERT NOT has_table_privilege('authenticated', 'public.partner_company_sales_daily', 'SELECT'),
    'authenticated can read partner_company_sales_daily';
  ASSERT NOT has_table_privilege('company_rep', 'public.partner_company_sales_daily', 'SELECT'),
    'company_rep can read partner_company_sales_daily';
  ASSERT has_function_privilege('authenticated', 'public.partner_sales_summary(integer)', 'EXECUTE'),
    'authenticated missing partner_sales_summary';
  ASSERT has_function_privilege('company_rep', 'public.partner_sales_summary(integer)', 'EXECUTE'),
    'company_rep missing partner_sales_summary';
  ASSERT NOT has_function_privilege('authenticated', 'public.refresh_partner_company_sales_daily()', 'EXECUTE'),
    'authenticated can refresh partner company sales';
END
$chk$;

DO $guard$
BEGIN
  ASSERT to_regclass('public.partner_sales_source_lines_by_day') IS NOT NULL,
    'missing partner_sales_source_lines_by_day';
  ASSERT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'partner_company_sales_volume_guard_decision'
  ), 'missing partner_company_sales_volume_guard_decision';
  ASSERT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'partner_company_sales_sync_state'
      AND column_name = 'consecutive_guard_failures'
  ), 'missing consecutive_guard_failures on sync_state';
END
$guard$;

DO $sign$
BEGIN
  ASSERT public.partner_sales_line_value_pre_tax(-100) = -100;
  ASSERT public.partner_sales_line_value_gst(-50, 118, -1) = -118;
  ASSERT public.partner_sales_line_value_gst(50, 118, 1) = 118;
  ASSERT public.partner_sales_line_matches_company('TAFE', ARRAY['TAFE'], 'TAFE', 'TAFE PARTS');
  ASSERT NOT public.partner_sales_line_matches_company('TAFE', ARRAY['TAFE'], 'TAFE G', 'TAFE G');
END
$sign$;

DO $month$
DECLARE
  v_today date := '2026-03-31'::date;
  v_month_start date := date_trunc('month', v_today::timestamp)::date;
  v_prev_month_start date := (v_month_start - interval '1 month')::date;
  v_prev_month_last date := (v_month_start - interval '1 day')::date;
  v_dom integer := extract(day FROM v_today)::integer;
  v_prev_compare_end date := least(v_prev_month_start + (v_dom - 1), v_prev_month_last);
BEGIN
  ASSERT v_prev_compare_end = '2026-02-28'::date, 'Feb clamp for Mar 31';
END
$month$;

DO $isolation$
DECLARE
  tafe_id integer;
  kspg_id integer;
  r jsonb;
BEGIN
  SELECT id INTO tafe_id FROM public.partner_companies WHERE display_name = 'TAFE' AND is_active LIMIT 1;
  SELECT id INTO kspg_id FROM public.partner_companies WHERE upper(display_name) = 'KSPG' AND is_active LIMIT 1;
  IF tafe_id IS NULL OR kspg_id IS NULL THEN
    RAISE NOTICE 'skip isolation: TAFE/KSPG companies not seeded';
    RETURN;
  END IF;

  INSERT INTO auth.users (id, email) VALUES
    ('00000000-0000-0000-0000-0000000000b1', 'verify-tafe-rep@paspl.local')
  ON CONFLICT DO NOTHING;
  INSERT INTO public.users (full_name, role, stock_location_code, is_active, auth_id)
  VALUES ('Verify TAFE Rep', 'partner', 'main_store', true, '00000000-0000-0000-0000-0000000000b1')
  ON CONFLICT DO NOTHING;
  INSERT INTO public.partner_company_users (user_id, partner_company_id)
  SELECT id, tafe_id FROM public.users WHERE auth_id = '00000000-0000-0000-0000-0000000000b1'
  ON CONFLICT DO NOTHING;

  GRANT company_rep TO postgres WITH SET TRUE, INHERIT FALSE;
  SELECT set_config('request.jwt.claims',
    '{"sub":"00000000-0000-0000-0000-0000000000b1","role":"company_rep"}', true);
  SET LOCAL ROLE company_rep;
  r := public.partner_sales_summary(kspg_id);
  ASSERT (r->>'company_id')::integer = tafe_id, 'rep must not read KSPG via forged company_id';
  RESET ROLE;
END
$isolation$;

ROLLBACK;

SELECT 'verify_partner_company_sales_daily: all checks passed' AS result;