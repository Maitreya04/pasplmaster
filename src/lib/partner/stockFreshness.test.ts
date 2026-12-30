import assert from 'node:assert/strict';
import { describeStockFreshness } from './stockFreshness.ts';

function runTests(): void {
  assert.deepEqual(describeStockFreshness(null, new Date()), {
    text: 'Stock time not known yet',
    stale: false,
  });

  const justNow = new Date('2026-12-30T10:00:00.000Z'); // 15:30 IST, in sync hours
  assert.equal(
    describeStockFreshness(new Date(justNow.getTime() - 30_000).toISOString(), justNow).text,
    'Stock updated just now',
  );

  const twelveMin = new Date('2026-12-30T09:48:00.000Z'); // 15:18 IST
  const fresher = new Date(twelveMin.getTime() - 12 * 60_000);
  assert.equal(describeStockFreshness(fresher.toISOString(), twelveMin).text, 'Stock updated 12 min ago');
  assert.equal(describeStockFreshness(fresher.toISOString(), twelveMin).stale, false);

  const fortyEight = new Date('2026-12-30T09:12:00.000Z'); // 14:42 IST
  const old48 = new Date(fortyEight.getTime() - 48 * 60_000);
  const stale48 = describeStockFreshness(old48.toISOString(), fortyEight);
  assert.match(stale48.text, /48 min ago/);
  assert.equal(stale48.stale, true);

  const twoTenPm = new Date('2026-12-30T08:40:00.000Z'); // 14:10 IST
  const syncAt210 = new Date('2026-12-30T07:10:00.000Z'); // 12:40 IST, >60 min ago
  const longStale = describeStockFreshness(syncAt210.toISOString(), twoTenPm);
  assert.match(longStale.text, /today.*Numbers may be old/);
  assert.equal(longStale.stale, true);

  const outsideHours = new Date('2026-12-30T16:30:00.000Z'); // 22:00 IST, after 21:15
  const syncEvening = new Date('2026-12-30T13:04:00.000Z'); // 18:34 IST
  const evening = describeStockFreshness(syncEvening.toISOString(), outsideHours);
  assert.match(evening.text, /^Stock as of /);
  assert.equal(evening.stale, false);

  const beforeSyncWindow = new Date('2026-12-30T04:50:00.000Z'); // 10:20 IST, before 10:45
  const syncMorning = new Date('2026-12-29T13:00:00.000Z'); // 18:30 IST prior day
  const morning = describeStockFreshness(syncMorning.toISOString(), beforeSyncWindow);
  assert.equal(morning.stale, false);

  const utcCross = new Date('2026-12-30T20:30:00.000Z'); // 02:00 IST Dec 31
  const syncUtc = new Date('2026-12-30T13:00:00.000Z'); // 18:30 IST Dec 30
  const cross = describeStockFreshness(syncUtc.toISOString(), utcCross);
  assert.match(cross.text, /yesterday|Dec/);

  console.log('stockFreshness.test.ts: ok');
}

runTests();