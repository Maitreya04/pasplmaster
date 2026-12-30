import assert from 'node:assert/strict';
import { calendarAgeDaysIst, formatPartnerPendingRaised } from './pendingRaised.ts';

function runTests(): void {
  const now = new Date('2026-12-30T12:00:00.000Z');
  const label = formatPartnerPendingRaised('2026-12-02T06:30:00.000Z', now);
  assert.match(label, /^Raised 2 Dec, 28 days ago$/);

  assert.equal(calendarAgeDaysIst('2026-12-30T01:00:00.000Z', now), 0);
  assert.equal(calendarAgeDaysIst('2026-12-28T12:00:00.000Z', now), 2);

  console.log('pendingRaised.test.ts: ok');
}

runTests();