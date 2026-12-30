-- Company rep stock home: rep accounts, brand-scoped read RPCs, summary tables, cron.
-- Reads BUSY live tables only. No DDL, trigger, index, FK or write on
-- sales, ledger, customersos, stock_mrpnwise, stock_locationwise, items.

-- 1) Company settings ---------------------------------------------------------
ALTER TABLE public.partner_companies
  ADD COLUMN IF NOT EXISTS low_threshold_qty numeric
  CONSTRAINT partner_companies_low_threshold_qty_check
  CHECK (low_threshold_qty IS NULL OR low_threshold_qty > 0);

COMMENT ON COLUMN public.partner_companies.low_threshold_qty IS
  'NULL: Low = sold in 90 days and under 30 days of cover. Set: Low = 0 < stock <= this qty.';

INSERT INTO public.partner_companies (display_name, brand_keys)
SELECT 'KSPG', ARRAY['KSPG']
WHERE NOT EXISTS (
  SELECT 1 FROM public.partner_companies WHERE upper(btrim(display_name)) = 'KSPG'
);

-- 2) Rep accounts -------------------------------------------------------------
ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE public.users ADD CONSTRAINT users_role_check
  CHECK (role = ANY (ARRAY['sales', 'billing', 'picking', 'admin', 'partner']));

CREATE TABLE IF NOT EXISTS public.partner_company_users (
  user_id            bigint PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
  partner_company_id integer NOT NULL REFERENCES public.partner_companies(id),
  created_by_user_id bigint,
  created_at         timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.partner_company_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_company_users FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.partner_company_users TO authenticated;
DROP POLICY IF EXISTS partner_company_users_admin_read ON public.partner_company_users;
CREATE POLICY partner_company_users_admin_read ON public.partner_company_users
  FOR SELECT TO authenticated
  USING ((SELECT public.current_user_role()) = 'admin');

-- 3) Dedicated Postgres role: a rep token cannot read any table except its own
--    users row, whatever RLS says for "authenticated".
DO $role$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'company_rep') THEN
    CREATE ROLE company_rep NOLOGIN NOINHERIT;
  END IF;
END
$role$;
GRANT company_rep TO authenticator;
ALTER ROLE company_rep SET statement_timeout = '5s';

GRANT SELECT (id, full_name, role, stock_location_code, phone, is_active, auth_id)
  ON public.users TO company_rep;
DROP POLICY IF EXISTS company_rep_self_read ON public.users;
CREATE POLICY company_rep_self_read ON public.users
  FOR SELECT TO company_rep
  USING (id = (SELECT public.current_user_id()));
GRANT EXECUTE ON FUNCTION public.current_user_id() TO company_rep;

-- Supabase Auth copies auth.users.role into the JWT "role" claim.
CREATE OR REPLACE FUNCTION public.sync_partner_auth_role()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_target text;
BEGIN
  IF NEW.auth_id IS NULL THEN
    RETURN NULL;
  END IF;
  IF NEW.role = 'partner' THEN
    v_target := 'company_rep';
  ELSIF TG_OP = 'UPDATE' AND OLD.role = 'partner' THEN
    v_target := 'authenticated';
  ELSE
    RETURN NULL;
  END IF;
  UPDATE auth.users SET role = v_target
  WHERE id = NEW.auth_id AND role IS DISTINCT FROM v_target;
  RETURN NULL;
END;
$fn$;
REVOKE ALL ON FUNCTION public.sync_partner_auth_role() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_users_sync_partner_auth_role ON public.users;
CREATE TRIGGER trg_users_sync_partner_auth_role
  AFTER INSERT OR UPDATE OF role, auth_id ON public.users
  FOR EACH ROW EXECUTE FUNCTION public.sync_partner_auth_role();

CREATE OR REPLACE FUNCTION public.admin_create_partner_user(
  p_full_name text,
  p_partner_company_id integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_actor_user_id bigint;
  v_full_name text := btrim(p_full_name);
  v_user_id bigint;
BEGIN
  v_actor_user_id := public.assert_current_admin();

  IF v_full_name IS NULL OR length(v_full_name) < 2 OR length(v_full_name) > 50 THEN
    RETURN jsonb_build_object('success', false, 'error', 'invalid_full_name');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.partner_companies WHERE id = p_partner_company_id AND is_active
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'invalid_partner_company');
  END IF;
  IF EXISTS (SELECT 1 FROM public.users WHERE lower(full_name) = lower(v_full_name)) THEN
    RETURN jsonb_build_object('success', false, 'error', 'duplicate_full_name');
  END IF;

  -- stock_location_code is NOT NULL; it has no meaning for a rep.
  INSERT INTO public.users (full_name, role, stock_location_code, is_active, created_by_user_id)
  VALUES (v_full_name, 'partner', 'main_store', true, v_actor_user_id)
  RETURNING id INTO v_user_id;

  INSERT INTO public.partner_company_users (user_id, partner_company_id, created_by_user_id)
  VALUES (v_user_id, p_partner_company_id, v_actor_user_id);

  PERFORM public.log_user_admin_event(
    v_user_id, v_actor_user_id, 'user_created',
    jsonb_build_object('full_name', v_full_name, 'role', 'partner',
                       'partner_company_id', p_partner_company_id)
  );
  RETURN jsonb_build_object('success', true, 'user_id', v_user_id, 'full_name', v_full_name);
END;
$fn$;
REVOKE ALL ON FUNCTION public.admin_create_partner_user(text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_create_partner_user(text, integer) TO authenticated;

-- 4) Precomputed state --------------------------------------------------------
-- item_id has no FK on purpose: a FK would add RI triggers to public.items.
CREATE TABLE IF NOT EXISTS public.partner_item_sales_90d (
  item_id  bigint PRIMARY KEY,
  qty_sold numeric NOT NULL
);

CREATE TABLE IF NOT EXISTS public.partner_sync_state (
  id                  smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  stock_write_counter bigint NOT NULL,
  stock_synced_at     timestamptz,
  sales_source_rows   integer,
  sales_refreshed_at  timestamptz
);
ALTER TABLE public.partner_item_sales_90d ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_sync_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_item_sales_90d, public.partner_sync_state
  FROM PUBLIC, anon, authenticated;

INSERT INTO public.partner_sync_state (id, stock_write_counter)
VALUES (1, pg_stat_get_tuples_inserted('public.stock_locationwise'::regclass)
         + pg_stat_get_tuples_updated('public.stock_locationwise'::regclass))
ON CONFLICT (id) DO NOTHING;

-- The worker never writes stock_locationwise.updated_at on update, so the table's
-- own write counter is the only signal that a sync happened.
CREATE OR REPLACE FUNCTION public.partner_record_stock_sync()
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
  UPDATE public.partner_sync_state st
  SET stock_synced_at = CASE WHEN c.n > st.stock_write_counter THEN now() ELSE st.stock_synced_at END,
      stock_write_counter = c.n
  FROM (
    SELECT pg_stat_get_tuples_inserted('public.stock_locationwise'::regclass)
         + pg_stat_get_tuples_updated('public.stock_locationwise'::regclass) AS n
  ) c
  WHERE st.id = 1 AND st.stock_write_counter IS DISTINCT FROM c.n;
$fn$;

CREATE OR REPLACE FUNCTION public.refresh_partner_item_sales_90d()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET max_parallel_workers_per_gather = 0
SET statement_timeout = '120s'
AS $fn$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_rows integer;
  v_previous integer;
  v_items integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('refresh_partner_item_sales_90d')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'already_running');
  END IF;

  CREATE TEMP TABLE tmp_partner_sales ON COMMIT DROP AS
  SELECT s."Itemname" AS item_name,
         sum(greatest(public.busy_sales_number(s."Qty"), 0)) AS qty_sold,
         count(*) AS line_count
  FROM public.sales s
  WHERE public.busy_sales_date(s."VchDate") > v_today - 90
    AND public.busy_sales_date(s."VchDate") <= v_today
  GROUP BY s."Itemname";

  SELECT coalesce(sum(line_count), 0)::integer INTO v_rows FROM tmp_partner_sales;
  SELECT sales_source_rows INTO v_previous FROM public.partner_sync_state WHERE id = 1;

  -- The worker deletes and reloads sales. Keep yesterday's numbers if we caught
  -- the table part way through a reload.
  IF v_rows = 0 OR v_rows < coalesce(v_previous, 0) * 0.8 THEN
    RETURN jsonb_build_object('success', false, 'error', 'source_volume_guard',
                              'rows', v_rows, 'previous', v_previous);
  END IF;

  DELETE FROM public.partner_item_sales_90d WHERE item_id IS NOT NULL;
  INSERT INTO public.partner_item_sales_90d (item_id, qty_sold)
  SELECT i.id, t.qty_sold
  FROM tmp_partner_sales t
  JOIN public.items i ON i.name = t.item_name
  WHERE t.qty_sold > 0;
  GET DIAGNOSTICS v_items = ROW_COUNT;

  UPDATE public.partner_sync_state
  SET sales_source_rows = v_rows, sales_refreshed_at = now()
  WHERE id = 1;
  RETURN jsonb_build_object('success', true, 'rows', v_rows, 'items', v_items);
END;
$fn$;
REVOKE ALL ON FUNCTION public.partner_record_stock_sync(), public.refresh_partner_item_sales_90d()
  FROM PUBLIC, anon, authenticated;

-- 5) Internal building blocks (no grants; only the RPCs below call them) -------
-- The one place that defines "a customer is waiting".
CREATE OR REPLACE VIEW public.partner_waiting_lines AS
SELECT p.id, p.item_id, p.item_name, p.customer_name, p.order_number, p.source,
       p.qty_pending, p.created_at
FROM public.pending_items p
WHERE p.status = 'pending'
  AND p.recovery_status = 'waiting_stock'
  AND (SELECT o.workflow_status FROM public.orders o WHERE o.id = p.order_id)
      IS DISTINCT FROM 'rejected';
REVOKE ALL ON public.partner_waiting_lines FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.partner_search_key(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $fn$
  SELECT regexp_replace(lower(coalesce(p_value, '') COLLATE "C"), '[^a-z0-9]', '', 'g')
$fn$;

-- Partner: always the linked company; p_company_id is ignored.
-- Admin: the requested company (preview). Everyone else: error.
CREATE OR REPLACE FUNCTION public.partner_resolve_company(p_company_id integer)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_user record;
  v_company_id integer;
BEGIN
  SELECT id, role INTO v_user
  FROM public.users
  WHERE auth_id = auth.uid() AND is_active;

  IF v_user.role = 'partner' THEN
    SELECT partner_company_id INTO v_company_id
    FROM public.partner_company_users WHERE user_id = v_user.id;
  ELSIF v_user.role = 'admin' THEN
    v_company_id := p_company_id;
  END IF;

  SELECT id INTO v_company_id
  FROM public.partner_companies WHERE id = v_company_id AND is_active;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'no_company_linked';
  END IF;
  RETURN v_company_id;
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_shelf(p_company_id integer)
RETURNS TABLE (
  item_id bigint, part_no text, alias text, alias1 text, name text, sub_group text,
  indore_qty numeric, jabalpur_qty numeric, total_qty numeric,
  sold_90d numeric, cover_days numeric, status text,
  pending_qty numeric, pending_lines bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
ROWS 2500
AS $fn$
  WITH company AS (
    SELECT c.low_threshold_qty,
           ARRAY(SELECT upper(btrim(k) COLLATE "C") FROM unnest(c.brand_keys) k WHERE btrim(k) <> '') AS keys
    FROM public.partner_companies c
    WHERE c.id = p_company_id AND c.is_active
  ),
  parts AS MATERIALIZED (
    SELECT i.id, i.busy_code, i.name,
           nullif(btrim(i.alias), '') AS alias,
           nullif(btrim(i.alias1), '') AS alias1,
           coalesce(nullif(btrim(i.parent_group), ''), 'Other') AS sub_group
    FROM public.items i, company c
    WHERE i.is_active IS NOT FALSE
      AND (upper(btrim(i.main_group) COLLATE "C") = ANY (c.keys)
           OR upper(btrim(i.parent_group) COLLATE "C") = ANY (c.keys))
  ),
  stock AS (
    SELECT s.busy_code,
           sum(s.stock_qty) FILTER (WHERE public.normalize_stock_location_code(s.stock_location) = 'main_store') AS indore,
           sum(s.stock_qty) FILTER (WHERE public.normalize_stock_location_code(s.stock_location) = 'jabalpur') AS jabalpur
    FROM public.stock_locationwise s
    WHERE s.busy_code IN (SELECT p.busy_code FROM parts p)
    GROUP BY s.busy_code
  ),
  waiting AS (
    SELECT w.item_id, sum(w.qty_pending) AS qty, count(*) AS lines
    FROM public.partner_waiting_lines w
    WHERE w.item_id IN (SELECT p.id FROM parts p)
    GROUP BY w.item_id
  ),
  joined AS (
    SELECT p.id, p.alias, p.alias1, p.name, p.sub_group,
           coalesce(s.indore, 0) AS indore, coalesce(s.jabalpur, 0) AS jabalpur,
           coalesce(s.indore, 0) + coalesce(s.jabalpur, 0) AS total,
           coalesce(d.qty_sold, 0) AS sold,
           coalesce(w.qty, 0) AS pending_qty, coalesce(w.lines, 0) AS pending_lines
    FROM parts p
    LEFT JOIN stock s ON s.busy_code = p.busy_code
    LEFT JOIN public.partner_item_sales_90d d ON d.item_id = p.id
    LEFT JOIN waiting w ON w.item_id = p.id
  )
  SELECT j.id, coalesce(j.alias, j.alias1), j.alias, j.alias1, j.name, j.sub_group,
         j.indore, j.jabalpur, j.total, j.sold,
         CASE WHEN j.total > 0 AND j.sold > 0 THEN round(j.total * 90 / j.sold, 2) END,
         CASE
           WHEN j.total <= 0 THEN 'out'
           WHEN c.low_threshold_qty IS NOT NULL THEN
             CASE WHEN j.total <= c.low_threshold_qty THEN 'low' ELSE 'in' END
           WHEN j.sold > 0 AND j.total * 90 < 30 * j.sold THEN 'low'
           ELSE 'in'
         END,
         j.pending_qty, j.pending_lines
  FROM joined j, company c
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_search_key(text),
  public.partner_resolve_company(integer),
  public.partner_shelf(integer)
FROM PUBLIC, anon, authenticated;

-- 6) RPCs -----------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.partner_stock_summary(p_company_id integer DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
BEGIN
  RETURN (
    WITH shelf AS MATERIALIZED (SELECT * FROM public.partner_shelf(v_company_id)),
    groups AS (
      SELECT sub_group,
             count(*) AS n_all,
             count(*) FILTER (WHERE status = 'low') AS n_low,
             count(*) FILTER (WHERE status = 'out') AS n_out
      FROM shelf GROUP BY sub_group
    )
    SELECT jsonb_build_object(
      'company_id', c.id,
      'company_name', c.display_name,
      'low_threshold_qty', c.low_threshold_qty,
      'stock_synced_at', st.stock_synced_at,
      'sales_refreshed_at', st.sales_refreshed_at,
      'version', (SELECT coalesce(sum(hashtextextended(
                    concat_ws('|', item_id, indore_qty, jabalpur_qty, status, pending_qty, pending_lines), 0)), 0)::text
                  FROM shelf),
      'buckets', (SELECT jsonb_build_object('all', coalesce(sum(n_all), 0), 'low', coalesce(sum(n_low), 0),
                                            'out', coalesce(sum(n_out), 0)) FROM groups),
      'sub_groups', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', sub_group, 'all', n_all,
                                                                  'low', n_low, 'out', n_out)
                                               ORDER BY n_all DESC, sub_group), '[]'::jsonb) FROM groups),
      'pending_lines', (SELECT coalesce(sum(pending_lines), 0) FROM shelf)
    )
    FROM public.partner_companies c
    LEFT JOIN public.partner_sync_state st ON st.id = 1
    WHERE c.id = v_company_id
  );
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_brand_stock(
  p_bucket text DEFAULT 'all',
  p_search text DEFAULT NULL,
  p_sub_group text DEFAULT NULL,
  p_cursor jsonb DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_key text := public.partner_search_key(p_search);
  v_searching boolean := v_key <> '';
  v_tokens text[];
BEGIN
  IF p_bucket IS NULL OR p_bucket NOT IN ('all', 'low', 'out') THEN
    RAISE EXCEPTION 'invalid_bucket';
  END IF;
  SELECT coalesce(array_agg('%' || t.k || '%'), '{}') INTO v_tokens
  FROM (
    SELECT public.partner_search_key(w) AS k
    FROM regexp_split_to_table(coalesce(p_search, ''), '\s+') w
  ) t
  WHERE t.k <> '';

  RETURN (
    WITH candidates AS (
      SELECT s.*,
             CASE WHEN v_searching THEN public.partner_search_key(s.alias) END AS a,
             CASE WHEN v_searching THEN public.partner_search_key(s.alias1) END AS a1,
             CASE WHEN v_searching THEN public.partner_search_key(s.name) END AS n
      FROM public.partner_shelf(v_company_id) s
      WHERE (p_bucket = 'all' OR s.status = p_bucket)
        AND (p_sub_group IS NULL OR s.sub_group = p_sub_group)
    ),
    keyed AS MATERIALIZED (
      SELECT c.*,
             CASE
               WHEN v_searching THEN CASE
                 WHEN c.a = v_key OR c.a1 = v_key THEN 0
                 WHEN starts_with(c.a, v_key) OR starts_with(c.a1, v_key) THEN 1
                 WHEN position(v_key IN c.a) > 0 OR position(v_key IN c.a1) > 0 THEN 2
                 WHEN c.n LIKE ALL (v_tokens) THEN 3
               END
               WHEN p_bucket = 'low' THEN 0
               WHEN p_bucket = 'out' THEN CASE WHEN c.pending_lines > 0 THEN 0 WHEN c.sold_90d > 0 THEN 1 ELSE 2 END
               ELSE CASE WHEN c.pending_lines > 0 THEN 0 ELSE 10 END
                  + CASE c.status WHEN 'out' THEN 0 WHEN 'low' THEN 1 ELSE 2 END
             END AS k1,
             CASE WHEN p_bucket = 'low' AND NOT v_searching THEN coalesce(c.cover_days, 1000000000) ELSE 0 END AS k2,
             lower(coalesce(c.part_no, c.name)) COLLATE "C" AS k3
      FROM candidates c
    ),
    matched AS (SELECT * FROM keyed WHERE k1 IS NOT NULL),
    page AS (
      SELECT * FROM matched
      WHERE p_cursor IS NULL
         OR (k1, k2, k3, item_id) > ((p_cursor->>0)::integer, (p_cursor->>1)::numeric,
                                     (p_cursor->>2) COLLATE "C", (p_cursor->>3)::bigint)
      ORDER BY k1, k2, k3, item_id
      LIMIT v_limit + 1
    ),
    numbered AS (SELECT page.*, row_number() OVER (ORDER BY k1, k2, k3, item_id) AS rn FROM page)
    SELECT jsonb_build_object(
      'total', (SELECT count(*) FROM matched),
      'rows', coalesce(
        jsonb_agg(to_jsonb(numbered) - ARRAY['a', 'a1', 'n', 'k1', 'k2', 'k3', 'rn'] ORDER BY rn)
          FILTER (WHERE rn <= v_limit), '[]'::jsonb),
      'next_cursor', CASE WHEN count(*) > v_limit THEN
        (SELECT jsonb_build_array(l.k1::text, l.k2::text, l.k3, l.item_id::text) FROM numbered l WHERE l.rn = v_limit)
      END
    )
    FROM numbered
  );
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_part(
  p_item_id bigint,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
  SELECT to_jsonb(s)
  FROM public.partner_shelf(public.partner_resolve_company(p_company_id)) s
  WHERE s.item_id = p_item_id
$fn$;

CREATE OR REPLACE FUNCTION public.partner_pending_orders(
  p_item_id bigint DEFAULT NULL,
  p_cursor jsonb DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
BEGIN
  RETURN (
    WITH page AS (
      SELECT w.id, w.item_id, s.part_no, w.item_name, w.customer_name, w.order_number,
             w.source, w.qty_pending, w.created_at
      FROM public.partner_waiting_lines w
      JOIN public.partner_shelf(v_company_id) s ON s.item_id = w.item_id
      WHERE (p_item_id IS NULL OR w.item_id = p_item_id)
        AND (p_cursor IS NULL
             OR (w.created_at, w.id) < ((p_cursor->>0)::timestamptz, (p_cursor->>1)::bigint))
      ORDER BY w.created_at DESC, w.id DESC
      LIMIT v_limit + 1
    ),
    numbered AS (SELECT page.*, row_number() OVER (ORDER BY created_at DESC, id DESC) AS rn FROM page)
    SELECT jsonb_build_object(
      'rows', coalesce(jsonb_agg(to_jsonb(numbered) - 'rn' ORDER BY rn) FILTER (WHERE rn <= v_limit), '[]'::jsonb),
      'next_cursor', CASE WHEN count(*) > v_limit THEN
        (SELECT jsonb_build_array(l.created_at, l.id::text) FROM numbered l WHERE l.rn = v_limit)
      END
    )
    FROM numbered
  );
END;
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_stock_summary(integer),
  public.partner_brand_stock(text, text, text, jsonb, integer, integer),
  public.partner_part(bigint, integer),
  public.partner_pending_orders(bigint, jsonb, integer, integer)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.partner_stock_summary(integer),
  public.partner_brand_stock(text, text, text, jsonb, integer, integer),
  public.partner_part(bigint, integer),
  public.partner_pending_orders(bigint, jsonb, integer, integer)
TO authenticated, company_rep;

-- 7) First fill and schedules (UTC). Stock check: 08:30 to 23:29 IST, every minute.
SELECT public.refresh_partner_item_sales_90d();
SELECT cron.schedule('partner-stock-sync-heartbeat', '* 3-17 * * *',
                     $job$SELECT public.partner_record_stock_sync();$job$);
SELECT cron.schedule('partner-item-sales-90d', '50 20 * * *',
                     $job$SELECT public.refresh_partner_item_sales_90d();$job$);
