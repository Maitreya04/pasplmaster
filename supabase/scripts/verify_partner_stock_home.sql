-- Run after the migration, as postgres. Everything happens in one transaction
-- that is rolled back. Any failed check raises and stops the script.
BEGIN;

-- A. Structure and grants
DO $chk$
DECLARE
  v_bad text;
BEGIN
  SELECT string_agg(c.relname || ':' || a.privilege_type, ', ') INTO v_bad
  FROM pg_class c, aclexplode(c.relacl) a
  WHERE c.relnamespace = 'public'::regnamespace AND a.grantee = 'company_rep'::regrole;
  ASSERT v_bad IS NULL, 'company_rep has table level grants: ' || v_bad;

  SELECT string_agg(p.proname, ', ' ORDER BY p.proname) INTO v_bad
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND has_function_privilege('company_rep', p.oid, 'EXECUTE')
    AND p.proname NOT IN ('current_user_id', 'partner_stock_summary', 'partner_brand_stock',
                          'partner_part', 'partner_pending_orders');
  ASSERT v_bad IS NULL, 'company_rep can execute: ' || v_bad;

  SELECT string_agg(p.proname, ', ') INTO v_bad
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND p.proname IN ('partner_shelf', 'partner_resolve_company', 'partner_record_stock_sync',
                      'refresh_partner_item_sales_90d', 'sync_partner_auth_role')
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');
  ASSERT v_bad IS NULL, 'authenticated can execute internal: ' || v_bad;

  ASSERT NOT has_table_privilege('authenticated', 'public.partner_waiting_lines', 'SELECT'),
    'authenticated can read partner_waiting_lines';

  ASSERT (SELECT count(*) = 2 FROM cron.job
          WHERE jobname IN ('partner-stock-sync-heartbeat', 'partner-item-sales-90d')),
    'cron jobs missing';
  ASSERT (SELECT sales_refreshed_at IS NOT NULL FROM public.partner_sync_state), 'sales summary not filled';
  ASSERT EXISTS (SELECT 1 FROM public.partner_companies WHERE brand_keys = ARRAY['KSPG']), 'KSPG missing';
END
$chk$;

-- B. BUSY tables untouched. Run this same SELECT before the migration and compare;
--    all numbers must be identical.
SELECT c.oid::regclass AS busy_table,
       (SELECT count(*) FROM pg_trigger t WHERE t.tgrelid = c.oid) AS triggers,
       (SELECT count(*) FROM pg_index i WHERE i.indrelid = c.oid) AS indexes,
       (SELECT count(*) FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS columns
FROM pg_class c
WHERE c.relnamespace = 'public'::regnamespace
  AND c.relname IN ('sales', 'ledger', 'customersos', 'stock_mrpnwise', 'stock_locationwise', 'items')
ORDER BY 1;

-- C. Counts per company. Expect, near Dec 30, 2026 values:
--    TAFE all 2273 low 117 out 658 negative 48; KSPG all 645 low 35 out 248 negative 16.
SELECT c.display_name, count(*) AS all_parts,
       count(*) FILTER (WHERE s.status = 'low') AS low,
       count(*) FILTER (WHERE s.status = 'out') AS out_of_stock,
       count(*) FILTER (WHERE s.total_qty < 0) AS negative,
       sum(s.pending_lines) AS waiting_lines
FROM public.partner_companies c, LATERAL public.partner_shelf(c.id) s
GROUP BY 1 ORDER BY 1;

-- D. Isolation, as a real rep session for TAFE.
INSERT INTO auth.users (id, email) VALUES ('00000000-0000-0000-0000-0000000000aa', 'verify-rep@paspl.local');
WITH u AS (
  INSERT INTO public.users (full_name, role, stock_location_code, is_active, auth_id)
  VALUES ('Verify Rep', 'partner', 'main_store', true, '00000000-0000-0000-0000-0000000000aa')
  RETURNING id
)
INSERT INTO public.partner_company_users (user_id, partner_company_id)
SELECT u.id, c.id FROM u, public.partner_companies c WHERE c.display_name = 'TAFE';

DO $chk$
BEGIN
  ASSERT (SELECT role = 'company_rep' FROM auth.users WHERE id = '00000000-0000-0000-0000-0000000000aa'),
    'trigger did not set the auth role';
END
$chk$;

GRANT company_rep TO postgres WITH SET TRUE, INHERIT FALSE;
SELECT set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000aa","role":"company_rep"}', true);
SELECT set_config('verify.kspg', (SELECT id::text FROM public.partner_companies WHERE display_name = 'KSPG'), true);
SET LOCAL ROLE company_rep;

DO $chk$
DECLARE
  t text;
  r jsonb;
BEGIN
  FOREACH t IN ARRAY ARRAY['items', 'stock_locationwise', 'sales', 'pending_items', 'orders', 'customers',
                           'partner_companies', 'partner_company_users', 'partner_item_sales_90d'] LOOP
    BEGIN
      EXECUTE format('SELECT 1 FROM public.%I LIMIT 1', t);
      RAISE EXCEPTION 'rep can read %', t;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
  END LOOP;
  ASSERT (SELECT count(*) = 1 FROM public.users), 'rep can see other users';

  -- Asking for another company must still return the linked one.
  r := public.partner_stock_summary(current_setting('verify.kspg')::integer);
  ASSERT r->>'company_name' = 'TAFE', 'rep escaped to ' || (r->>'company_name');
  ASSERT (r->'buckets'->>'all')::integer > 0, 'rep sees no parts';
END
$chk$;

RESET ROLE;
DELETE FROM public.partner_company_users
WHERE user_id = (SELECT id FROM public.users WHERE auth_id = '00000000-0000-0000-0000-0000000000aa');
SET LOCAL ROLE company_rep;
DO $chk$
BEGIN
  PERFORM public.partner_stock_summary();
  RAISE EXCEPTION 'unlinked rep got data';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'no_company_linked' THEN RAISE; END IF;
END
$chk$;
RESET ROLE;

ROLLBACK;
SELECT 'verify_partner_stock_home: all checks passed' AS result;
