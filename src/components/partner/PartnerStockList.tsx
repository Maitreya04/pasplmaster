import { useEffect, useRef } from 'react';
import { MagnifyingGlass } from '@phosphor-icons/react';
import { SearchInput } from '../shared/SearchInput';
import { FilterChip } from '../shared/FilterChip';
import { EmptyState } from '../shared/EmptyState';
import { Skeleton } from '../shared/Skeleton';
import { BigButton } from '../shared/BigButton';
import type { PartnerBucket, PartnerStockRow, PartnerSubGroupCounts, PartnerSummary } from '../../hooks/usePartnerStock';
import { flattenPages, isNotLinkedError, usePartnerStockList } from '../../hooks/usePartnerStock';
import { PartnerSegmented } from './PartnerSegmented';
import { PartnerStockRow as StockRow } from './PartnerStockRow';

interface PartnerStockListProps {
  summary: PartnerSummary | undefined;
  summaryLoading: boolean;
  summaryError: unknown;
  companyName: string;
  bucket: PartnerBucket;
  onBucketChange: (bucket: PartnerBucket) => void;
  search: string;
  onSearchChange: (value: string) => void;
  subGroup: string | null;
  onSubGroupChange: (value: string | null) => void;
  onOpenPart: (row: PartnerStockRow, pendingFocus: boolean) => void;
  onRetry: () => void;
}

function bucketCount(summary: PartnerSummary | undefined, bucket: PartnerBucket): number {
  if (!summary) return 0;
  return summary.buckets[bucket];
}

function subGroupCounts(groups: PartnerSubGroupCounts[], name: string, bucket: PartnerBucket): number {
  const row = groups.find((g) => g.name === name);
  if (!row) return 0;
  if (bucket === 'low') return row.low;
  if (bucket === 'out') return row.out;
  return row.all;
}

export function PartnerStockList({
  summary,
  summaryLoading,
  summaryError,
  companyName,
  bucket,
  onBucketChange,
  search,
  onSearchChange,
  subGroup,
  onSubGroupChange,
  onOpenPart,
  onRetry,
}: PartnerStockListProps): React.JSX.Element {
  const listQuery = usePartnerStockList({ bucket, search, subGroup });
  const rows = flattenPages(listQuery.data, 'item_id') as PartnerStockRow[];
  const sentinelRef = useRef<HTMLDivElement>(null);
  const trimmed = search.trim();
  const isFetching = listQuery.isFetching && !listQuery.isFetchingNextPage;
  const showDimmed = isFetching && rows.length > 0;

  useEffect(() => {
    const el = sentinelRef.current;
    if (!el) return;
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries[0]?.isIntersecting && listQuery.hasNextPage && !listQuery.isFetchingNextPage) {
          void listQuery.fetchNextPage();
        }
      },
      { rootMargin: '600px' },
    );
    observer.observe(el);
    return () => observer.disconnect();
  }, [listQuery]);

  if (summaryError && isNotLinkedError(summaryError)) {
    return (
      <div className="px-4 py-12 text-center">
        <p className="text-base font-semibold text-[var(--content-primary)]">
          Your account is not linked to a company yet.
        </p>
        <p className="mt-2 text-sm text-[var(--content-secondary)]">Contact PASPL.</p>
      </div>
    );
  }

  const bucketOptions = [
    { id: 'all', label: `All ${bucketCount(summary, 'all')}` },
    { id: 'low', label: `Low ${bucketCount(summary, 'low')}` },
    { id: 'out', label: `Out ${bucketCount(summary, 'out')}` },
  ];

  const groups = summary?.sub_groups ?? [];
  const showChips = groups.length > 1;

  const resultLine = (() => {
    if (!trimmed) return null;
    const total = listQuery.data?.pages[0]?.total;
    if (total == null) return null;
    const scope = bucket === 'all' ? '' : ` in ${bucket === 'low' ? 'Low' : 'Out'}`;
    const groupBit = subGroup ? `, ${subGroup}` : '';
    return `${total} result${total === 1 ? '' : 's'}${scope}${groupBit}`;
  })();

  const emptyBucket =
    bucket === 'low'
      ? `No ${companyName} parts are running low right now.`
      : bucket === 'out'
        ? `Every ${companyName} part has stock right now.`
        : null;

  return (
    <div className="relative z-0 space-y-3 px-4 pb-8">
      <div
        className="sticky z-30 -mx-4 border-b border-[var(--border-subtle)] bg-[var(--bg-primary)] px-4 pb-2 pt-1 shadow-[0_1px_0_0_var(--border-subtle)]"
        style={{ top: 'calc(var(--partner-header-h, 5rem) + var(--partner-tabs-h, 3.25rem))' }}
      >
        <SearchInput
          placeholder="Search part no. or name"
          value={search}
          onChange={onSearchChange}
          autoFocus={false}
          debounceMs={300}
          loading={isFetching && trimmed.length > 0}
        />
      </div>

      <PartnerSegmented
        options={bucketOptions}
        value={bucket}
        onChange={(id) => onBucketChange(id as PartnerBucket)}
      />

      {showChips && (
        <div className="-mx-1 overflow-x-auto px-1 pb-1 [&_button]:relative [&_button]:before:absolute [&_button]:before:-inset-y-1.5 [&_button]:before:inset-x-0 [&_button]:before:content-['']">
          <div className="flex w-max gap-2">
            <FilterChip
              label="All"
              selected={subGroup === null}
              count={bucketCount(summary, bucket)}
              onClick={() => onSubGroupChange(null)}
            />
            {groups.map((g) => (
              <FilterChip
                key={g.name}
                label={g.name}
                selected={subGroup === g.name}
                count={subGroupCounts(groups, g.name, bucket)}
                onClick={() => onSubGroupChange(g.name)}
              />
            ))}
          </div>
        </div>
      )}

      {resultLine && <p className="text-xs text-[var(--content-tertiary)]">{resultLine}</p>}

      {Boolean(listQuery.error) && rows.length === 0 && (
        <div className="rounded-2xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] p-4 text-center">
          <p className="text-sm text-[var(--content-negative)]">Could not load stock.</p>
          <div className="mt-4">
            <BigButton variant="secondary" onClick={onRetry}>
              Try again
            </BigButton>
          </div>
        </div>
      )}

      {Boolean(listQuery.error) && rows.length > 0 && (
        <div className="rounded-xl border border-[var(--border-subtle)] bg-[var(--bg-warning-subtle)] px-3 py-2 text-sm text-[var(--content-warning-on-light)]">
          Could not load stock. Try again.
          <button type="button" onClick={onRetry} className="ml-2 font-semibold underline">
            Try again
          </button>
        </div>
      )}

      {(listQuery.isLoading || summaryLoading) && rows.length === 0 && !listQuery.error && (
        <Skeleton variant="list" count={5} />
      )}

      {!listQuery.isLoading && rows.length === 0 && !listQuery.error && trimmed && (
        <EmptyState
          icon={MagnifyingGlass}
          title={`No ${companyName} part matches ${trimmed}.`}
          description="Check the part number, or search all buckets."
          action={
            bucket !== 'all' || subGroup
              ? {
                  label: 'Search all buckets',
                  onClick: () => {
                    onBucketChange('all');
                    onSubGroupChange(null);
                  },
                }
              : undefined
          }
        />
      )}

      {!listQuery.isLoading && rows.length === 0 && !listQuery.error && !trimmed && emptyBucket && (
        <p className="py-8 text-center text-sm text-[var(--content-secondary)]">{emptyBucket}</p>
      )}

      {rows.length > 0 && (
        <div
          className={`overflow-hidden rounded-2xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)] divide-y divide-[var(--border-subtle)] ${showDimmed ? 'opacity-60' : ''}`}
        >
          {rows.map((row) => (
            <StockRow
              key={row.item_id}
              row={row}
              onOpen={() => onOpenPart(row, false)}
              onOpenPending={() => onOpenPart(row, true)}
            />
          ))}
        </div>
      )}

      <div ref={sentinelRef} className="h-1" aria-hidden />
      {listQuery.hasNextPage && (
        <BigButton
          variant="secondary"
          loading={listQuery.isFetchingNextPage}
          onClick={() => void listQuery.fetchNextPage()}
        >
          Load more
        </BigButton>
      )}
    </div>
  );
}