-- Order matters: stop access first, then remove objects. BUSY tables are not involved.
-- Deliberately kept: role company_rep, the users grant/policy, the auth role trigger and
-- 'partner' in users_role_check. Resetting a rep's auth role to "authenticated" would hand
-- that login the staff grants, so reps are deactivated instead.
BEGIN;
UPDATE public.users SET is_active = false WHERE role = 'partner';

SELECT cron.unschedule(jobname) FROM cron.job
WHERE jobname IN ('partner-stock-sync-heartbeat', 'partner-item-sales-90d');

DROP FUNCTION IF EXISTS public.partner_pending_orders(bigint, jsonb, integer, integer);
DROP FUNCTION IF EXISTS public.partner_part(bigint, integer);
DROP FUNCTION IF EXISTS public.partner_brand_stock(text, text, text, jsonb, integer, integer);
DROP FUNCTION IF EXISTS public.partner_stock_summary(integer);
DROP FUNCTION IF EXISTS public.partner_shelf(integer);
DROP FUNCTION IF EXISTS public.partner_resolve_company(integer);
DROP FUNCTION IF EXISTS public.partner_search_key(text);
DROP VIEW IF EXISTS public.partner_waiting_lines;
DROP FUNCTION IF EXISTS public.refresh_partner_item_sales_90d();
DROP FUNCTION IF EXISTS public.partner_record_stock_sync();
DROP FUNCTION IF EXISTS public.admin_create_partner_user(text, integer);
DROP TABLE IF EXISTS public.partner_item_sales_90d;
DROP TABLE IF EXISTS public.partner_sync_state;
COMMIT;
-- Kept as data: partner_company_users, partner_companies.low_threshold_qty, the KSPG row.
