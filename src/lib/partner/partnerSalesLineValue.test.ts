/**
 * Mirrors SQL partner_sales_line_value_gst / value_pre_tax for unit tests.
 */
import assert from 'node:assert/strict';

function lineSign(taxable: number, qty: number): -1 | 0 | 1 {
  if (taxable < 0) return -1;
  if (taxable > 0) return 1;
  if (qty < 0) return -1;
  if (qty > 0) return 1;
  return 0;
}

function lineValueGst(taxable: number, net: number, qty: number): number {
  const sign = lineSign(taxable, qty);
  if (sign === -1) return -Math.abs(net);
  if (sign === 1) return Math.abs(net);
  return net;
}

function runTests(): void {
  assert.equal(lineValueGst(1000, 1180, 1), 1180);
  assert.equal(lineValueGst(-1000, 1180, -1), -1180);
  assert.equal(lineValueGst(100, 50, 1) + lineValueGst(-20, 30, -1), 20);
  console.log('partnerSalesLineValue.test.ts: ok');
}

runTests();