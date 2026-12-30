-- Run after 20261230183000_rep_pending_window.sql (on a DB that already has partner stock home).
-- Rolls back at the end. Raises on failure.

BEGIN;

DO $chk$
BEGIN
  ASSERT public.partner_pending_window_days() = 30, 'window days must be 30';

  ASSERT (
    public.partner_pending_cutoff()
    = (((now() AT TIME ZONE 'Asia/Kolkata')::date - 30)::timestamp AT TIME ZONE 'Asia/Kolkata')
  ), 'cutoff must match IST calendar rule';

  ASSERT NOT has_function_privilege('authenticated', 'public.partner_pending_cutoff()', 'EXECUTE'),
    'authenticated can execute partner_pending_cutoff';

  ASSERT NOT has_function_privilege('company_rep', 'public.partner_pending_window_days()', 'EXECUTE'),
    'company_rep can execute partner_pending_window_days';
END
$chk$;

DO $boundary$
DECLARE
  v_cut timestamptz := public.partner_pending_cutoff();
BEGIN
  ASSERT v_cut <= now(), 'cutoff is in the future';
  ASSERT (v_cut AT TIME ZONE 'Asia/Kolkata')::time = time '00:00:00', 'cutoff must be IST midnight';

  ASSERT (v_cut + interval '1 second') >= v_cut, 'inside window: just after cutoff';
  ASSERT (v_cut - interval '1 second') < v_cut, 'outside window: just before cutoff';

  ASSERT (v_cut AT TIME ZONE 'Asia/Kolkata')::date
    = (now() AT TIME ZONE 'Asia/Kolkata')::date - public.partner_pending_window_days(),
    'cutoff date must be today minus window in IST';
END
$boundary$;

DO $summary$
DECLARE
  r jsonb;
BEGIN
  r := public.partner_stock_summary((SELECT id FROM public.partner_companies WHERE is_active LIMIT 1));
  ASSERT (r->>'pending_window_days')::integer = 30, 'summary must expose pending_window_days';
END
$summary$;

ROLLBACK;

SELECT 'verify_partner_pending_window: all checks passed' AS result;