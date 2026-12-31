import { useEffect, useRef, useState } from 'react';
import { Outlet, useNavigate } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { ArrowsClockwiseIcon, SignOut, WarningIcon } from '@phosphor-icons/react';
import { useAuth } from '../../context/AuthContext';
import { PartnerChromeProvider } from '../../context/PartnerChromeContext';
import { describeStockFreshness } from '../../lib/partner/stockFreshness';
import {
  partnerQueryKeyRoot,
  usePartnerScope,
  usePartnerSummary,
  usePartnerVersionSync,
} from '../../hooks/usePartnerStock';
import { isPartnerSalesRpcMissing, usePartnerSalesSummary } from '../../hooks/usePartnerSalesSummary';
import { PartnerSalesStrip } from '../../components/partner/PartnerSalesStrip';

export default function PartnerLayout(): React.JSX.Element {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const headerRef = useRef<HTMLElement>(null);
  const { logout, switchRole, canSwitchRoles } = useAuth();
  const { userId, companyId } = usePartnerScope();
  const summaryQuery = usePartnerSummary();
  const salesQuery = usePartnerSalesSummary();
  usePartnerVersionSync();
  const salesRpcMissing = salesQuery.isError && isPartnerSalesRpcMissing(salesQuery.error);
  const showSalesStrip = salesQuery.data != null && !salesRpcMissing;

  const [now, setNow] = useState(() => new Date());
  useEffect(() => {
    const id = window.setInterval(() => setNow(new Date()), 30_000);
    return () => window.clearInterval(id);
  }, []);

  const syncedAt = summaryQuery.data?.stock_synced_at ?? null;
  const freshness = describeStockFreshness(syncedAt, now);
  const companyName = summaryQuery.data?.company_name;
  const refreshing = summaryQuery.isFetching;

  const refreshAll = () => {
    void queryClient.invalidateQueries({ queryKey: [...partnerQueryKeyRoot(userId, companyId)] });
  };

  const handleExit = async () => {
    if (canSwitchRoles) {
      switchRole();
      navigate('/select-role');
      return;
    }
    await logout();
    navigate('/login');
  };

  return (
    <div className="role-partner isolate min-h-screen bg-[var(--bg-primary)] [--partner-header-h:5rem] [--partner-tabs-h:3.25rem]">
      <PartnerChromeProvider headerRef={headerRef}>
        <header
          ref={headerRef}
          className="sticky top-0 z-50 border-b border-[var(--border-subtle)] bg-[var(--bg-primary)] pt-[max(0.5rem,env(safe-area-inset-top,0px))] shadow-[0_1px_0_0_var(--border-subtle)]"
        >
          <div className="mx-auto max-w-6xl px-4 pb-2 lg:px-6">
            <div className="flex items-start gap-3">
              <div className="min-w-0 flex-1">
                {summaryQuery.isLoading && !companyName ? (
                  <div className="h-6 w-32 max-w-[70%] animate-pulse rounded-lg bg-[var(--bg-tertiary)]" />
                ) : (
                  <p className="truncate text-lg font-bold leading-tight text-[var(--content-primary)]">
                    {companyName ?? 'Stock'}
                  </p>
                )}
                {showSalesStrip && salesQuery.data && <PartnerSalesStrip data={salesQuery.data} />}
                {salesQuery.isLoading && !salesRpcMissing && !showSalesStrip && (
                  <div className="mt-1.5 h-14 animate-pulse rounded-xl bg-[var(--bg-tertiary)]" />
                )}
              </div>
              <button
                type="button"
                onClick={() => void handleExit()}
                className="flex min-h-11 shrink-0 items-center gap-2 rounded-xl px-3 py-2 text-sm font-medium text-[var(--content-secondary)] hover:bg-[var(--bg-secondary)] hover:text-[var(--content-primary)]"
              >
                <SignOut size={18} weight="regular" />
                {canSwitchRoles ? 'Exit preview' : 'Sign out'}
              </button>
            </div>
            <button
              type="button"
              onClick={refreshAll}
              aria-label="Refresh stock"
              className={`mt-1.5 flex min-h-11 w-full items-start gap-2 rounded-xl px-1 py-1.5 text-left text-xs leading-snug active:bg-[var(--bg-secondary)] ${
                freshness.stale
                  ? 'text-[var(--content-warning-on-light)]'
                  : 'text-[var(--content-tertiary)]'
              }`}
            >
              <span className="flex shrink-0 items-center gap-1 pt-0.5">
                {freshness.stale && <WarningIcon size={16} weight="fill" aria-hidden />}
                <ArrowsClockwiseIcon
                  size={16}
                  weight="bold"
                  className={refreshing ? 'animate-spin' : ''}
                  aria-hidden
                />
              </span>
              <span className="min-w-0 flex-1 whitespace-normal">{freshness.text}</span>
            </button>
          </div>
        </header>
        <Outlet />
      </PartnerChromeProvider>
    </div>
  );
}