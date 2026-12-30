import { CircleHalfIcon, CircleIcon } from '@phosphor-icons/react';
import type { PartnerStockStatus as Status } from '../../hooks/usePartnerStock';

interface PartnerStockStatusProps {
  status: Status;
  totalQty: number;
  compact?: boolean;
}

export function PartnerStockStatus({
  status,
  totalQty,
  compact = false,
}: PartnerStockStatusProps): React.JSX.Element {
  const needsCheck = totalQty < 0;
  const colorVar =
    status === 'in'
      ? 'var(--content-positive)'
      : status === 'low'
        ? 'var(--content-signal-low)'
        : 'var(--content-signal-out)';
  const label = status === 'in' ? 'In stock' : status === 'low' ? 'Low' : 'Out';

  return (
    <span className={`inline-flex flex-wrap items-center gap-1.5 ${compact ? 'text-xs' : 'text-sm'}`}>
      {status === 'low' ? (
        <CircleHalfIcon size={compact ? 14 : 16} weight="fill" color={colorVar} aria-hidden />
      ) : (
        <CircleIcon size={compact ? 14 : 16} weight={status === 'in' ? 'fill' : 'bold'} color={colorVar} aria-hidden />
      )}
      <span className="font-medium" style={{ color: colorVar }}>
        {label}
      </span>
      {needsCheck && (
        <span className="rounded-full bg-[var(--bg-warning-subtle)] px-2 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-[var(--content-warning)]">
          Check
        </span>
      )}
    </span>
  );
}