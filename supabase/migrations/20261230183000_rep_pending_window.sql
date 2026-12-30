-- Rep pending window: last N IST calendar days only (single knob below).
-- Replaces partner_waiting_lines + partner_stock_summary fields; no BUSY DDL.

CREATE OR REPLACE FUNCTION public.partner_pending_window_days()
RETURNS integer
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT 30;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_pending_cutoff()
RETURNS timestamptz
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $fn$
  SELECT ((now() AT TIME ZONE 'Asia/Kolkata')::date - public.partner_pending_window_days())::timestamp
         AT TIME ZONE 'Asia/Kolkata';
$fn$;

REVOKE ALL ON FUNCTION public.partner_pending_window_days(), public.partner_pending_cutoff()
  FROM PUBLIC, anon, authenticated, company_rep;

CREATE OR REPLACE VIEW public.partner_waiting_lines AS
SELECT p.id, p.item_id, p.item_name, p.customer_name, p.order_number, p.source,
       p.qty_pending, p.created_at
FROM public.pending_items p
WHERE p.status = 'pending'
  AND p.recovery_status = 'waiting_stock'
  AND p.created_at >= public.partner_pending_cutoff()
  AND (SELECT o.workflow_status FROM public.orders o WHERE o.id = p.order_id)
      IS DISTINCT FROM 'rejected';
REVOKE ALL ON public.partner_waiting_lines FROM PUBLIC, anon, authenticated;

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
      'pending_window_days', public.partner_pending_window_days(),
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

REVOKE ALL ON FUNCTION public.partner_stock_summary(integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.partner_stock_summary(integer) TO authenticated, company_rep;