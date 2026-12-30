const IST = 'Asia/Kolkata';

export function formatPartnerPendingRaised(createdAt: string, now: Date = new Date()): string {
  const raised = new Date(createdAt);
  if (!Number.isFinite(raised.getTime())) return 'Raised date unavailable';

  const dateLabel = new Intl.DateTimeFormat('en-GB', {
    timeZone: IST,
    day: 'numeric',
    month: 'short',
  }).format(raised);

  const ageDays = calendarAgeDaysIst(createdAt, now);
  const ageLabel =
    ageDays <= 0 ? 'today' : ageDays === 1 ? '1 day ago' : `${ageDays} days ago`;

  return `Raised ${dateLabel}, ${ageLabel}`;
}

/** Whole IST calendar days from raised day through today (inclusive of raised day as 0). */
export function calendarAgeDaysIst(createdAt: string, now: Date = new Date()): number {
  const raisedDay = istDayKey(createdAt);
  const todayDay = istDayKey(now.toISOString());
  if (!raisedDay || !todayDay) return 0;
  const [ry, rm, rd] = raisedDay.split('-').map(Number);
  const [ty, tm, td] = todayDay.split('-').map(Number);
  const raisedUtc = Date.UTC(ry, rm - 1, rd);
  const todayUtc = Date.UTC(ty, tm - 1, td);
  return Math.round((todayUtc - raisedUtc) / 86_400_000);
}

function istDayKey(iso: string): string | null {
  const date = new Date(iso);
  if (!Number.isFinite(date.getTime())) return null;
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone: IST,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const get = (type: string) => parts.find((p) => p.type === type)?.value ?? '';
  const y = get('year');
  const m = get('month');
  const d = get('day');
  if (!y || !m || !d) return null;
  return `${y}-${m}-${d}`;
}