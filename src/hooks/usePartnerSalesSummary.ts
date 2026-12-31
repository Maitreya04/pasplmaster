import { useQuery } from '@tanstack/react-query';
import { supabase } from '../lib/supabase/client';
import { companyRpcArgs, partnerQueryKeyRoot, usePartnerScope } from './usePartnerStock';

export interface PartnerSalesSummary {
  company_id: number;
  today_gst: number;
  month_to_date_gst: number;
  last_month_to_same_date_gst: number;
  month_start: string;
  today: string;
  last_month_compare_end: string;
  latest_bill_date: string | null;
  refreshed_at: string | null;
  includes_gst: boolean;
}

export function isPartnerSalesRpcMissing(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  const code = String((error as { code?: string }).code ?? '');
  const message = String((error as { message?: string }).message ?? '');
  const details = String((error as { details?: string }).details ?? '');
  return (
    code === 'PGRST202' ||
    /partner_sales_summary/i.test(message) ||
    /partner_sales_summary/i.test(details) ||
    /Could not find the function/i.test(message)
  );
}

export function usePartnerSalesSummary() {
  const { userId, companyId } = usePartnerScope();

  return useQuery({
    queryKey: [...partnerQueryKeyRoot(userId, companyId), 'sales-summary'],
    queryFn: async (): Promise<PartnerSalesSummary> => {
      const { data, error } = await supabase.rpc('partner_sales_summary', companyRpcArgs(companyId));
      if (error) throw error;
      return data as PartnerSalesSummary;
    },
    enabled: userId != null || companyId != null,
    staleTime: 60_000,
    refetchInterval: 120_000,
    refetchIntervalInBackground: false,
    retry: (count, error) => !isPartnerSalesRpcMissing(error) && count < 1,
  });
}