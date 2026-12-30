/** Must match public.partner_pending_window_days() after pending-window migration is applied. */
export const PARTNER_PENDING_WINDOW_DAYS = 30;

const IST = 'Asia/Kolkata';

function istCalendarDay(date: Date): string {
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone: IST,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(date);
  const get = (type: string) => parts.find((p) => p.type === type)?.value ?? '0';
  return `${get('year')}-${get('month')}-${get('day')}`;
}

/** Inclusive window: lines with created_at on or after IST midnight (today − N days). */
export function partnerPendingCutoffIso(now: Date = new Date()): string {
  const todayKey = istCalendarDay(now);
  const [y, m, d] = todayKey.split('-').map(Number);
  const anchor = new Date(Date.UTC(y, m - 1, d, 12, 0, 0));
  anchor.setUTCDate(anchor.getUTCDate() - PARTNER_PENDING_WINDOW_DAYS);
  const cutoffKey = istCalendarDay(anchor);
  return new Date(`${cutoffKey}T00:00:00+05:30`).toISOString();
}

export function isWithinPartnerPendingWindow(
  createdAt: string,
  now: Date = new Date(),
): boolean {
  const t = Date.parse(createdAt);
  if (!Number.isFinite(t)) return false;
  return t >= Date.parse(partnerPendingCutoffIso(now));
}

export function serverEnforcesPendingWindow(summary: { pending_window_days?: number } | undefined): boolean {
  return summary?.pending_window_days === PARTNER_PENDING_WINDOW_DAYS;
}