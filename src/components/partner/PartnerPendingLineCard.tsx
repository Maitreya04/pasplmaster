import { formatNumber } from '../supply/supplyDemandShared';
import { formatPartnerPendingRaised } from '../../lib/partner/pendingRaised';
import type { PartnerPendingRow } from '../../hooks/usePartnerStock';

interface PartnerPendingLineCardProps {
  item: PartnerPendingRow;
}

export function PartnerPendingLineCard({ item }: PartnerPendingLineCardProps): React.JSX.Element {
  const raisedLabel = formatPartnerPendingRaised(item.created_at);

  return (
    <div className="rounded-3xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-4 py-4">
      <p className="text-base font-semibold text-[var(--content-primary)]">{item.customer_name}</p>
      <p className="mt-1 text-sm text-[var(--content-secondary)]">{item.item_name}</p>
      <p className="mt-2 text-sm text-[var(--content-secondary)]">
        Pending{' '}
        <span className="font-mono font-bold text-[var(--content-warning)]">
          {formatNumber(item.qty_pending)}
        </span>
      </p>
      <p className="mt-2 text-xs text-[var(--content-tertiary)]">{raisedLabel}</p>
    </div>
  );
}