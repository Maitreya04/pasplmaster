import assert from 'node:assert/strict';
import {
  formatPartnerSalesInr,
  istMonthLabel,
  monthSameDateDeltaPct,
} from './partnerSalesFormat.ts';

function runTests(): void {
  assert.equal(formatPartnerSalesInr(370_922), '₹3.71 L');
  assert.equal(formatPartnerSalesInr(5_666_648), '₹56.67 L');
  assert.match(formatPartnerSalesInr(12_000_000), /Cr/);

  const dec = istMonthLabel(new Date('2026-12-15T12:00:00Z'));
  assert.equal(dec, 'December');

  assert.equal(monthSameDateDeltaPct(110, 100), 10);
  assert.equal(monthSameDateDeltaPct(90, 100), -10);
  assert.equal(monthSameDateDeltaPct(10, 0), null);

  console.log('partnerSalesFormat.test.ts: ok');
}

runTests();