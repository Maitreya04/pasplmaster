SELECT cron.unschedule(jobid)
FROM cron.job
WHERE jobname = 'partner-company-sales-daily';

DROP FUNCTION IF EXISTS public.partner_sales_summary(integer);
DROP FUNCTION IF EXISTS public.refresh_partner_company_sales_daily(timestamptz);
DROP FUNCTION IF EXISTS public.partner_company_sales_evaluate_source_volume_guard(date, date, timestamptz);
DROP FUNCTION IF EXISTS public.partner_company_sales_volume_guard_decision(
  date, date, integer, integer, integer, integer, timestamptz, timestamptz
);
DROP FUNCTION IF EXISTS public.partner_sales_line_matches_company(text, text[], text, text);
DROP FUNCTION IF EXISTS public.partner_sales_line_value_pre_tax(numeric);
DROP FUNCTION IF EXISTS public.partner_sales_line_value_gst(numeric, numeric, numeric);
DROP FUNCTION IF EXISTS public.partner_sales_line_sign(numeric, numeric);
DROP TABLE IF EXISTS public.partner_company_sales_sync_state;
DROP TABLE IF EXISTS public.partner_sales_source_lines_by_day;
DROP TABLE IF EXISTS public.partner_company_sales_daily;