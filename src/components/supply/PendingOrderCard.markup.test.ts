/**
 * Ensures admin Queue card markup stayed equivalent after extracting PendingOrderCard.
 * Compares against the inline structure from main (SupplyDemandTabs PendingTab).
 */
import assert from 'node:assert/strict';
import { renderToStaticMarkup } from 'react-dom/server';
import React from 'react';
import { PendingOrderCard } from './PendingOrderCard.tsx';

const fixtureItem = {
  id: 42,
  customer_name: 'Fixture Customer',
  source: 'sales' as const,
  order_number: 'ORD-FIX-1',
  item_name: 'Fixture Part Name',
  qty_pending: 3,
  created_at: '2026-12-28T10:00:00.000Z',
  stock_location_code: 'main_store' as const,
  note: 'Check bin',
};

function runTests(): void {
  const html = renderToStaticMarkup(
    React.createElement(PendingOrderCard, {
      item: fixtureItem,
      locationLabel: fixtureItem.stock_location_code,
      note: fixtureItem.note,
      showQtyLine: true,
    }),
  );

  const expectedSnippets = [
    'rounded-3xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] px-4 py-4',
    'Fixture Customer',
    'ORD-FIX-1',
    'Fixture Part Name',
    'Pending',
    'Qty',
    'Check bin',
  ];

  for (const snippet of expectedSnippets) {
    assert.ok(html.includes(snippet), `missing expected markup fragment: ${snippet}`);
  }

  assert.equal((html.match(/rounded-3xl border/g) ?? []).length, 1, 'single card wrapper');

  console.log('PendingOrderCard.markup.test.ts: ok');
}

runTests();