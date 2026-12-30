import assert from 'node:assert/strict';
import {
  PARTNER_PENDING_WINDOW_DAYS,
  isWithinPartnerPendingWindow,
  partnerPendingCutoffIso,
  serverEnforcesPendingWindow,
} from './pendingWindow.ts';

function runTests(): void {
  const now = new Date('2026-12-30T12:00:00.000Z');
  const cutoff = partnerPendingCutoffIso(now);

  assert.equal(PARTNER_PENDING_WINDOW_DAYS, 30);
  assert.ok(isWithinPartnerPendingWindow(new Date(cutoff).toISOString(), now));
  assert.ok(isWithinPartnerPendingWindow(new Date(Date.parse(cutoff) + 1000).toISOString(), now));

  const beforeCutoff = new Date(Date.parse(cutoff) - 1000).toISOString();
  assert.equal(isWithinPartnerPendingWindow(beforeCutoff, now), false);

  assert.equal(serverEnforcesPendingWindow({ pending_window_days: 30 }), true);
  assert.equal(serverEnforcesPendingWindow({}), false);

  console.log('pendingWindow.test.ts: ok');
}

runTests();