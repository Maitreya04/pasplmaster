import { useEffect, useRef } from 'react';
import { CaretRight } from '@phosphor-icons/react';
import { BottomSheet } from '../shared/BottomSheet';
import { BigButton } from '../shared/BigButton';
import { AgePill, formatNumber } from '../supply/supplyDemandShared';
import { formatStockQty } from '../../lib/stockDisplay';
import { describeStockFreshness } from '../../lib/partner/stockFreshness';
import type { PartnerStockRow } from '../../hooks/usePartnerStock';
import { flattenPages, usePartnerPendingOrders, type PartnerPendingRow } from '../../hooks/usePartnerStock';
import { PartnerStockStatus } from './PartnerStockStatus';

function coverLabel(row: PartnerStockRow | null): string {
  if (!row) return '';
  if (row.total_qty <= 0) return 'Out of stock';
  if (row.sold_90d <= 0) return 'No sales in 90 days';
  if (row.cover_days != null && Number.isFinite(row.cover_days)) {
    return `about ${Math.round(row.cover_days)} days`;
  }
  return 'No sales in 90 days';
}

interface PartnerPartSheetProps {
  isOpen: boolean;
  onClose: () => void;
  itemId: number | null;
  row: PartnerStockRow | null | undefined;
  loading: boolean;
  syncedAt: string | null;
  now: Date;
  scrollToPending: boolean;
  onSeeAllPending: () => void;
}

export function PartnerPartSheet({
  isOpen,
  onClose,
  itemId,
  row,
  loading,
  syncedAt,
  now,
  scrollToPending,
  onSeeAllPending,
}: PartnerPartSheetProps): React.JSX.Element | null {
  const pendingRef = useRef<HTMLDivElement>(null);
  const pendingQuery = usePartnerPendingOrders(itemId);
  const pendingRows = flattenPages(pendingQuery.data, 'id') as PartnerPendingRow[];
  const freshness = describeStockFreshness(syncedAt, now);

  useEffect(() => {
    if (!isOpen || !scrollToPending || !pendingRef.current) return;
    const id = window.setTimeout(() => {
      pendingRef.current?.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }, 120);
    return () => window.clearTimeout(id);
  }, [isOpen, scrollToPending, pendingRows.length]);

  const title = row?.part_no ?? row?.name ?? 'Part';
  const missing = !loading && row === null;

  return (
    <BottomSheet isOpen={isOpen} onClose={onClose} title={title} contentClassName="pb-6">
      {loading && !row && (
        <p className="text-sm text-[var(--content-tertiary)] py-4">Loading part…</p>
      )}
      {missing && (
        <p className="text-sm text-[var(--content-secondary)] py-4">
          This part is not in your brand&apos;s list.
        </p>
      )}
      {row && (
        <div className="space-y-4">
          <div>
            <p className="text-base font-semibold text-[var(--content-primary)]">{row.name}</p>
            {row.alias1 && row.alias1 !== title && (
              <p className="mt-1 font-mono text-xs text-[var(--content-tertiary)]">{row.alias1}</p>
            )}
            <p className="mt-1 text-sm text-[var(--content-secondary)]">{row.sub_group}</p>
            <div className="mt-2">
              <PartnerStockStatus status={row.status} totalQty={row.total_qty} />
            </div>
          </div>

          <div className="rounded-2xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] divide-y divide-[var(--border-subtle)]">
            {(
              [
                ['Indore', row.indore_qty],
                ['Jabalpur', row.jabalpur_qty],
                ['Total', row.total_qty],
              ] as const
            ).map(([label, qty]) => (
              <div key={label} className="flex items-center justify-between px-4 py-3 text-sm">
                <span className="text-[var(--content-secondary)]">{label}</span>
                <span className="font-mono tabular-nums font-semibold text-[var(--content-primary)]">
                  {formatStockQty(qty)}
                </span>
              </div>
            ))}
          </div>

          <div className="rounded-2xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-4 py-3 text-sm space-y-2">
            <RowLine label="Sold last 90 days" value={formatNumber(row.sold_90d)} />
            <RowLine label="Cover" value={coverLabel(row)} />
          </div>

          <div ref={pendingRef}>
            <h3 className="text-sm font-semibold text-[var(--content-primary)]">
              Pending for customers ({row.pending_lines})
            </h3>
            {pendingQuery.isLoading && (
              <p className="mt-2 text-sm text-[var(--content-tertiary)]">Loading…</p>
            )}
            {!pendingQuery.isLoading && pendingRows.length === 0 && (
              <p className="mt-2 text-sm text-[var(--content-secondary)]">
                No customers are waiting for this part.
              </p>
            )}
            <ul className="mt-3 space-y-2">
              {pendingRows.map((line) => (
                <li
                  key={line.id}
                  className="rounded-xl border border-[var(--border-subtle)] bg-[var(--bg-primary)] px-3 py-2.5 text-sm"
                >
                  <div className="flex items-start justify-between gap-2">
                    <div className="min-w-0">
                      <p className="font-medium text-[var(--content-primary)]">{line.customer_name}</p>
                      <p className="font-mono text-xs text-[var(--content-tertiary)]">{line.order_number}</p>
                    </div>
                    <AgePill createdAt={line.created_at} />
                  </div>
                  <p className="mt-1 text-[var(--content-secondary)]">
                    Qty{' '}
                    <span className="font-mono font-bold">{formatNumber(line.qty_pending)}</span>
                  </p>
                </li>
              ))}
            </ul>
            {pendingQuery.hasNextPage && (
              <div className="mt-3">
                <BigButton
                  variant="secondary"
                  loading={pendingQuery.isFetchingNextPage}
                  onClick={() => void pendingQuery.fetchNextPage()}
                >
                  Show more
                </BigButton>
              </div>
            )}
          </div>

          {row.pending_lines > 0 && (
            <button
              type="button"
              onClick={onSeeAllPending}
              className="flex min-h-11 w-full items-center justify-between rounded-xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-4 text-sm font-semibold text-[var(--role-content)]"
            >
              See all pending orders
              <CaretRight size={18} weight="bold" />
            </button>
          )}

          <p
            className={`text-xs ${freshness.stale ? 'text-[var(--content-warning-on-light)]' : 'text-[var(--content-tertiary)]'}`}
          >
            {freshness.text}
          </p>
        </div>
      )}
    </BottomSheet>
  );
}

function RowLine({ label, value }: { label: string; value: string }): React.JSX.Element {
  return (
    <div className="flex items-center justify-between gap-3">
      <span className="text-[var(--content-secondary)]">{label}</span>
      <span className="font-medium text-[var(--content-primary)]">{value}</span>
    </div>
  );
}