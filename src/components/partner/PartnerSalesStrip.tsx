import { CaretDown, CaretUp } from '@phosphor-icons/react';
import {
  formatPartnerSalesInr,
  formatSalesAsOfLabel,
  istMonthLabel,
  monthSameDateDeltaPct,
} from '../../lib/partner/partnerSalesFormat';
import type { PartnerSalesSummary } from '../../hooks/usePartnerSalesSummary';

interface PartnerSalesStripProps {
  data: PartnerSalesSummary;
}

export function PartnerSalesStrip({ data }: PartnerSalesStripProps): React.JSX.Element {
  const month = istMonthLabel();
  const delta = monthSameDateDeltaPct(data.month_to_date_gst, data.last_month_to_same_date_gst);
  const deltaRounded = delta == null ? null : Math.round(delta);

  return (
    <div className="mt-1.5 rounded-xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-2.5 py-2">
      <div className="grid grid-cols-2 gap-x-3 gap-y-1 text-xs leading-snug sm:text-sm">
        <div>
          <p className="text-[var(--content-tertiary)]">Today</p>
          <p className="font-mono font-semibold tabular-nums text-[var(--content-primary)]">
            {formatPartnerSalesInr(data.today_gst)}
          </p>
        </div>
        <div>
          <p className="text-[var(--content-tertiary)]">
            {month} so far
            {deltaRounded != null && (
              <span
                className={`ml-1 inline-flex items-center gap-0.5 font-medium ${
                  deltaRounded >= 0
                    ? 'text-[var(--content-positive)]'
                    : 'text-[var(--content-negative)]'
                }`}
              >
                {deltaRounded >= 0 ? <CaretUp size={12} weight="bold" /> : <CaretDown size={12} weight="bold" />}
                {Math.abs(deltaRounded)}%
              </span>
            )}
          </p>
          <p className="font-mono font-semibold tabular-nums text-[var(--content-primary)]">
            {formatPartnerSalesInr(data.month_to_date_gst)}
          </p>
        </div>
      </div>
      <p className="mt-1 text-[10px] text-[var(--content-quaternary)] sm:text-xs">
        {formatSalesAsOfLabel(data.refreshed_at)}
      </p>
    </div>
  );
}