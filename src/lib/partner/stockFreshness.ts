export interface StockFreshness {
  text: string;
  stale: boolean;
}

const IST = 'Asia/Kolkata';

/** Sync window when a stale warning is meaningful (10:45–21:15 IST). */
const SYNC_START_MINUTES = 10 * 60 + 45;
const SYNC_END_MINUTES = 21 * 60 + 15;

function istParts(date: Date): { y: number; m: number; d: number; minutes: number } {
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone: IST,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  }).formatToParts(date);
  const get = (type: string) => parts.find((p) => p.type === type)?.value ?? '0';
  const hour = Number(get('hour'));
  const minute = Number(get('minute'));
  return {
    y: Number(get('year')),
    m: Number(get('month')),
    d: Number(get('day')),
    minutes: hour * 60 + minute,
  };
}

function istCalendarDay(date: Date): string {
  const { y, m, d } = istParts(date);
  return `${y}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
}

function isInSyncHours(now: Date): boolean {
  const { minutes } = istParts(now);
  return minutes >= SYNC_START_MINUTES && minutes <= SYNC_END_MINUTES;
}

function formatIstTime(date: Date): string {
  return new Intl.DateTimeFormat('en-IN', {
    timeZone: IST,
    hour: 'numeric',
    minute: '2-digit',
    hour12: true,
  }).format(date);
}

function formatIstDateShort(date: Date): string {
  return new Intl.DateTimeFormat('en-IN', {
    timeZone: IST,
    day: 'numeric',
    month: 'short',
  }).format(date);
}

function dayLabel(syncDay: string, nowDay: string, syncDate: Date): string {
  if (syncDay === nowDay) return 'today';
  const syncMs = Date.parse(`${syncDay}T12:00:00Z`);
  const nowMs = Date.parse(`${nowDay}T12:00:00Z`);
  const diffDays = Math.round((nowMs - syncMs) / 86_400_000);
  if (diffDays === 1) return 'yesterday';
  return formatIstDateShort(syncDate);
}

export function describeStockFreshness(syncedAt: string | null, now: Date): StockFreshness {
  if (syncedAt === null) {
    return { text: 'Stock time not known yet', stale: false };
  }

  const syncTime = Date.parse(syncedAt);
  if (!Number.isFinite(syncTime)) {
    return { text: 'Stock time not known yet', stale: false };
  }

  const syncDate = new Date(syncTime);
  const ageMs = now.getTime() - syncTime;
  const ageMinutes = Math.floor(ageMs / 60_000);

  if (ageMinutes < 1) {
    return { text: 'Stock updated just now', stale: false };
  }

  if (ageMinutes <= 15) {
    return { text: `Stock updated ${ageMinutes} min ago`, stale: false };
  }

  const timeLabel = formatIstTime(syncDate);
  const syncDay = istCalendarDay(syncDate);
  const nowDay = istCalendarDay(now);
  const dayWord = dayLabel(syncDay, nowDay, syncDate);

  if (!isInSyncHours(now)) {
    return { text: `Stock as of ${dayWord}, ${timeLabel}`, stale: false };
  }

  if (ageMinutes < 60) {
    return {
      text: `Stock last updated ${ageMinutes} min ago. Numbers may be old.`,
      stale: true,
    };
  }

  return {
    text: `Stock last updated ${dayWord}, ${timeLabel}. Numbers may be old.`,
    stale: true,
  };
}