import { formatNumber } from '../supply/supplyDemandShared';
import { formatStockQty } from '../../lib/stockDisplay';
import type { PartnerStockRow as Row } from '../../hooks/usePartnerStock';
import { PartnerStockStatus } from './PartnerStockStatus';

interface PartnerStockRowProps {
  row: Row;
  onOpen: () => void;
  onOpenPending: () => void;
}

export function PartnerStockRow({ row, onOpen, onOpenPending }: PartnerStockRowProps): React.JSX.Element {
  const title = row.part_no ?? row.name;
  const showNameLine = row.part_no != null && row.name !== row.part_no;
  const statusWord = row.status === 'in' ? 'In stock' : row.status === 'low' ? 'Low' : 'Out';

  return (
    <div className="relative px-4 py-3.5">
      <button
        type="button"
        onClick={onOpen}
        className="absolute inset-0 rounded-none text-left active:bg-[var(--bg-tertiary)]"
        aria-label={`${title}, ${statusWord}, Indore ${formatStockQty(row.indore_qty)}, Jabalpur ${formatStockQty(row.jabalpur_qty)}`}
      />
      <div className="relative z-10 pointer-events-none">
        <div className="flex items-start justify-between gap-2">
          <p className="min-w-0 flex-1 truncate font-mono text-sm font-semibold text-[var(--content-primary)]">
            {title}
          </p>
          {row.pending_lines > 0 && (
            <button
              type="button"
              onClick={(event) => {
                event.stopPropagation();
                onOpenPending();
              }}
              className="pointer-events-auto shrink-0 rounded-full bg-[var(--bg-warning-subtle)] px-2.5 py-1 text-xs font-semibold text-[var(--content-warning)]"
            >
              Pending {formatNumber(row.pending_qty)}
            </button>
          )}
        </div>
        {showNameLine && (
          <p className="mt-0.5 truncate text-sm text-[var(--content-secondary)]">{row.name}</p>
        )}
        <div className="mt-2 flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-[var(--content-secondary)]">
          <PartnerStockStatus status={row.status} totalQty={row.total_qty} compact />
          <span>
            Indore{' '}
            <span className="font-mono tabular-nums font-semibold text-[var(--content-primary)]">
              {formatStockQty(row.indore_qty)}
            </span>
          </span>
          <span>
            Jabalpur{' '}
            <span className="font-mono tabular-nums font-semibold text-[var(--content-primary)]">
              {formatStockQty(row.jabalpur_qty)}
            </span>
          </span>
        </div>
      </div>
    </div>
  );
}