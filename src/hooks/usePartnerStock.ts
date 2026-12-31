import { useEffect, useRef } from 'react';
import {
  keepPreviousData,
  useInfiniteQuery,
  useQuery,
  useQueryClient,
  type InfiniteData,
} from '@tanstack/react-query';
import { useAuth } from '../context/AuthContext';
import { supabase } from '../lib/supabase/client';
import { shouldRecoverSessionFromError } from '../lib/supabase/authError';
import { isWithinPartnerPendingWindow, serverEnforcesPendingWindow } from '../lib/partner/pendingWindow';

export type PartnerBucket = 'all' | 'low' | 'out';
export type PartnerStockStatus = 'in' | 'low' | 'out';

export interface PartnerStockRow {
  item_id: number;
  part_no: string | null;
  alias: string | null;
  alias1: string | null;
  name: string;
  sub_group: string;
  indore_qty: number;
  jabalpur_qty: number;
  total_qty: number;
  sold_90d: number;
  cover_days: number | null;
  status: PartnerStockStatus;
  pending_qty: number;
  pending_lines: number;
}

export interface PartnerSubGroupCounts {
  name: string;
  all: number;
  low: number;
  out: number;
}

export interface PartnerSummary {
  company_id: number;
  company_name: string;
  low_threshold_qty: number | null;
  stock_synced_at: string | null;
  sales_refreshed_at: string | null;
  version: string;
  buckets: { all: number; low: number; out: number };
  sub_groups: PartnerSubGroupCounts[];
  pending_lines: number;
  pending_window_days?: number;
}

export interface PartnerBrandStockPage {
  total: number;
  rows: PartnerStockRow[];
  next_cursor: unknown[] | null;
}

export interface PartnerPendingRow {
  id: number;
  item_id: number;
  part_no: string | null;
  item_name: string;
  customer_name: string;
  order_number: string;
  source: string;
  qty_pending: number;
  created_at: string;
}

export interface PartnerPendingPage {
  rows: PartnerPendingRow[];
  next_cursor: unknown[] | null;
}

const partnerRetry = (failureCount: number, error: unknown): boolean =>
  !isNotLinkedError(error) && !shouldRecoverSessionFromError(error) && failureCount < 2;

export function isNotLinkedError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  const message = String((error as { message?: string }).message ?? '');
  return message.includes('no_company_linked');
}

export function usePartnerScope(): { userId: number | null; companyId: number | null } {
  const { userId, partnerCompanyId } = useAuth();
  return { userId, companyId: partnerCompanyId };
}

export function companyRpcArgs(companyId: number | null): Record<string, unknown> {
  return companyId != null ? { p_company_id: companyId } : {};
}

export function partnerQueryKeyRoot(userId: number | null, companyId: number | null): readonly unknown[] {
  return ['partner', userId, companyId] as const;
}

export function flattenPages<T extends { item_id?: number; id?: number }>(
  pages: InfiniteData<{ rows: T[] }> | undefined,
  idKey: 'item_id' | 'id',
): T[] {
  if (!pages) return [];
  const seen = new Set<number>();
  const out: T[] = [];
  for (const page of pages.pages) {
    for (const row of page.rows) {
      const id = row[idKey];
      if (typeof id !== 'number' || seen.has(id)) continue;
      seen.add(id);
      out.push(row);
    }
  }
  return out;
}

export function usePartnerSummary() {
  const { userId, companyId } = usePartnerScope();
  return useQuery({
    queryKey: [...partnerQueryKeyRoot(userId, companyId), 'summary'],
    queryFn: async (): Promise<PartnerSummary> => {
      const { data, error } = await supabase.rpc('partner_stock_summary', companyRpcArgs(companyId));
      if (error) throw error;
      return data as PartnerSummary;
    },
    enabled: userId != null || companyId != null,
    refetchInterval: 60_000,
    refetchIntervalInBackground: false,
    refetchOnWindowFocus: true,
    staleTime: 30_000,
    retry: partnerRetry,
  });
}

export function usePartnerStockList(params: {
  bucket: PartnerBucket;
  search: string;
  subGroup: string | null;
}) {
  const { userId, companyId } = usePartnerScope();
  const { bucket, search, subGroup } = params;
  const trimmedSearch = search.trim();

  return useInfiniteQuery({
    queryKey: [...partnerQueryKeyRoot(userId, companyId), 'stock', bucket, subGroup, trimmedSearch],
    queryFn: async ({ pageParam }): Promise<PartnerBrandStockPage> => {
      const cursor = pageParam as unknown[] | null;
      const { data, error } = await supabase.rpc('partner_brand_stock', {
        p_bucket: bucket,
        p_search: trimmedSearch || null,
        p_sub_group: subGroup,
        p_cursor: cursor,
        p_limit: cursor === null ? 50 : 100,
        ...companyRpcArgs(companyId),
      });
      if (error) throw error;
      return data as PartnerBrandStockPage;
    },
    initialPageParam: null as unknown[] | null,
    getNextPageParam: (last) => last.next_cursor ?? undefined,
    enabled: userId != null || companyId != null,
    placeholderData: keepPreviousData,
    retry: partnerRetry,
  });
}

export function usePartnerPart(itemId: number | null, row?: PartnerStockRow | null) {
  const { userId, companyId } = usePartnerScope();
  return useQuery({
    queryKey: [...partnerQueryKeyRoot(userId, companyId), 'part', itemId],
    queryFn: async (): Promise<PartnerStockRow | null> => {
      const { data, error } = await supabase.rpc('partner_part', {
        p_item_id: itemId,
        ...companyRpcArgs(companyId),
      });
      if (error) throw error;
      return (data as PartnerStockRow | null) ?? null;
    },
    enabled: itemId !== null && (userId !== null || companyId !== null),
    placeholderData: row ?? undefined,
    retry: partnerRetry,
  });
}

function filterPendingPage(
  page: PartnerPendingPage,
  enforceOnServer: boolean,
): PartnerPendingPage {
  if (enforceOnServer) return page;
  const rows = page.rows.filter((row) => isWithinPartnerPendingWindow(row.created_at));
  return { ...page, rows };
}

export function usePartnerPendingOrders(itemId?: number | null) {
  const { userId, companyId } = usePartnerScope();
  const scopedItemId = itemId ?? null;
  const { data: summary } = usePartnerSummary();
  const enforceOnServer = serverEnforcesPendingWindow(summary);

  return useInfiniteQuery({
    queryKey: [...partnerQueryKeyRoot(userId, companyId), 'pending', scopedItemId],
    queryFn: async ({ pageParam }): Promise<PartnerPendingPage> => {
      const cursor = pageParam as unknown[] | null;
      const { data, error } = await supabase.rpc('partner_pending_orders', {
        p_item_id: scopedItemId,
        p_cursor: cursor,
        p_limit: cursor === null ? 50 : 100,
        ...companyRpcArgs(companyId),
      });
      if (error) throw error;
      return filterPendingPage(data as PartnerPendingPage, enforceOnServer);
    },
    initialPageParam: null as unknown[] | null,
    getNextPageParam: (last) => last.next_cursor ?? undefined,
    enabled: userId != null || companyId != null,
    retry: partnerRetry,
  });
}

/** Invalidate list queries when summary version changes (not in query keys). */
export function usePartnerVersionSync(): void {
  const queryClient = useQueryClient();
  const { userId, companyId } = usePartnerScope();
  const { data: summary } = usePartnerSummary();
  const lastVersion = useRef<string | null>(null);

  useEffect(() => {
    const version = summary?.version;
    if (version == null) return;
    if (lastVersion.current !== null && lastVersion.current !== version) {
      const root = partnerQueryKeyRoot(userId, companyId);
      void queryClient.invalidateQueries({
        predicate: (q) => {
          const key = q.queryKey;
          if (key[0] !== root[0] || key[1] !== root[1] || key[2] !== root[2]) return false;
          return key[3] !== 'summary';
        },
      });
    }
    lastVersion.current = version;
  }, [summary?.version, queryClient, userId, companyId]);
}