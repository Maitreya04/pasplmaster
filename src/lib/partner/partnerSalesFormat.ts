const IST = 'Asia/Kolkata';

export function formatPartnerSalesInr(amount: number | null | undefined): string {
  const n = Number(amount ?? 0);
  if (!Number.isFinite(n)) return '—';
  const abs = Math.abs(n);
  if (abs >= 10_000_000) {
    return `₹${(n / 10_000_000).toLocaleString('en-IN', { maximumFractionDigits: 2 })} Cr`;
  }
  if (abs >= 100_000) {
    return `₹${(n / 100_000).toLocaleString('en-IN', { maximumFractionDigits: 2 })} L`;
  }
  return `₹${Math.round(n).toLocaleString('en-IN')}`;
}

export function istMonthLabel(date: Date = new Date()): string {
  return new Intl.DateTimeFormat('en-IN', { timeZone: IST, month: 'long' }).format(date);
}

export function formatSalesAsOfLabel(refreshedAt: string | null | undefined): string {
  if (!refreshedAt) return 'Sales, incl. GST';
  const d = new Date(refreshedAt);
  if (!Number.isFinite(d.getTime())) return 'Sales, incl. GST';
  const time = new Intl.DateTimeFormat('en-IN', {
    timeZone: IST,
    hour: 'numeric',
    minute: '2-digit',
    hour12: true,
  }).format(d);
  return `Sales as of ${time}, incl. GST`;
}

export function monthSameDateDeltaPct(
  monthToDate: number,
  lastMonthToSameDate: number,
): number | null {
  if (!Number.isFinite(lastMonthToSameDate) || lastMonthToSameDate <= 0) return null;
  return ((monthToDate - lastMonthToSameDate) / lastMonthToSameDate) * 100;
}