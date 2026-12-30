import type { ReactNode } from 'react';
import { WarningCircle } from '@phosphor-icons/react';
import type { PendingItem } from '../../types';
import type { StockLocationCode } from '../../types';
import {
  AgePill,
  demandLocationLabel,
  formatNumber,
  pendingSourceLabel,
} from './supplyDemandShared';

export interface PendingOrderCardItem {
  customer_name: string;
  source: PendingItem['source'] | string;
  order_number: string;
  item_name: string;
  qty_pending: number;
  created_at: string;
}

interface PendingOrderCardProps {
  item: PendingOrderCardItem;
  locationLabel?: StockLocationCode | null;
  note?: string | null;
  showQtyLine?: boolean;
  children?: ReactNode;
}

export function PendingOrderCard({
  item,
  locationLabel,
  note,
  showQtyLine = false,
  children,
}: PendingOrderCardProps): React.JSX.Element {
  const source = item.source as PendingItem['source'];

  return (
    <div className="rounded-3xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-4 py-4">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2">
            <p className="text-base font-semibold text-[var(--content-primary)]">{item.customer_name}</p>
            <span className="rounded-full bg-[var(--bg-warning-subtle)] px-2.5 py-1 text-xs font-semibold text-[var(--content-warning)]">
              {pendingSourceLabel(source)}
            </span>
          </div>
          <p className="mt-1 font-mono text-xs text-[var(--content-tertiary)]">{item.order_number}</p>
        </div>
        <AgePill createdAt={item.created_at} />
      </div>

      <p className="mt-1 text-sm text-[var(--content-secondary)]">{item.item_name}</p>
      <div className="mt-3 flex flex-wrap gap-2 text-sm text-[var(--content-secondary)]">
        <span>
          Pending{' '}
          <span className="font-mono font-bold text-[var(--content-warning)]">
            {formatNumber(item.qty_pending)}
          </span>
        </span>
        {locationLabel !== undefined && (
          <span className="rounded-md bg-[var(--bg-primary)] px-2 py-0.5">
            {demandLocationLabel(locationLabel)}
          </span>
        )}
      </div>

      {showQtyLine && (
        <div className="mt-3 flex flex-wrap gap-2 text-sm text-[var(--content-secondary)]">
          <span>
            Qty{' '}
            <span className="font-mono font-bold text-[var(--content-primary)]">
              {formatNumber(item.qty_pending)}
            </span>
          </span>
          {note && (
            <span className="inline-flex items-center gap-1 text-[var(--content-warning)]">
              <WarningCircle size={14} weight="fill" />
              {note}
            </span>
          )}
        </div>
      )}

      {children}
    </div>
  );
}