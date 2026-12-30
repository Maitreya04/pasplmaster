import { useEffect, useState } from 'react';
import { Outlet, useNavigate } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { ArrowsClockwiseIcon, SignOut, WarningIcon } from '@phosphor-icons/react';
import { useAuth } from '../../context/AuthContext';
import { describeStockFreshness } from '../../lib/partner/stockFreshness';
import {
  partnerQueryKeyRoot,
  usePartnerScope,
  usePartnerSummary,
  usePartnerVersionSync,
} from '../../hooks/usePartnerStock';

export default function PartnerLayout(): React.JSX.Element {
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  const { logout, switchRole, canSwitchRoles } = useAuth();
  const { userId, companyId } = usePartnerScope();
  const summaryQuery = usePartnerSummary();
  usePartnerVersionSync();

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
    <div className="role-partner min-h-screen bg-[var(--bg-primary)]">
      <header className="sticky top-0 z-20 border-b border-[var(--border-subtle)] bg-[var(--bg-primary)]/95 backdrop-blur-sm">
        <div className="mx-auto flex h-16 max-w-6xl items-center gap-3 px-4 lg:px-6">
          <div className="min-w-0 flex-1">
            {summaryQuery.isLoading && !companyName ? (
              <div className="h-6 w-32 max-w-[70%] animate-pulse rounded-lg bg-[var(--bg-tertiary)]" />
            ) : (
              <p className="truncate text-lg font-bold text-[var(--content-primary)]">
                {companyName ?? 'Stock'}
              </p>
            )}
            <button
              type="button"
              onClick={refreshAll}
              className={`mt-0.5 flex min-h-10 max-w-full items-center gap-1.5 text-left text-xs ${
                freshness.stale
                  ? 'text-[var(--content-warning-on-light)]'
                  : 'text-[var(--content-tertiary)]'
              }`}
            >
              {freshness.stale ? (
                <WarningIcon size={14} weight="fill" className="shrink-0" />
              ) : (
                <ArrowsClockwiseIcon
                  size={14}
                  weight="bold"
                  className={`shrink-0 ${refreshing ? 'animate-spin' : ''}`}
                />
              )}
              <span className="truncate">{freshness.text}</span>
            </button>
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
      </header>
      <Outlet />
    </div>
  );
}