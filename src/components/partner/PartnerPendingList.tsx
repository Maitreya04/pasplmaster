import { useEffect, useRef } from 'react';
import { HourglassHighIcon } from '@phosphor-icons/react';
import { EmptyState } from '../shared/EmptyState';
import { Skeleton } from '../shared/Skeleton';
import { BigButton } from '../shared/BigButton';
import { PartnerPendingLineCard } from './PartnerPendingLineCard';
import { flattenPages, usePartnerPendingOrders, type PartnerPendingRow } from '../../hooks/usePartnerStock';

interface PartnerPendingListProps {
  companyName: string;
  onOpenPart: (itemId: number) => void;
  onRetry: () => void;
}

export function PartnerPendingList({
  companyName,
  onOpenPart,
  onRetry,
}: PartnerPendingListProps): React.JSX.Element {
  const query = usePartnerPendingOrders(null);
  const rows = flattenPages(query.data, 'id') as PartnerPendingRow[];
  const sentinelRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const el = sentinelRef.current;
    if (!el) return;
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries[0]?.isIntersecting && query.hasNextPage && !query.isFetchingNextPage) {
          void query.fetchNextPage();
        }
      },
      { rootMargin: '600px' },
    );
    observer.observe(el);
    return () => observer.disconnect();
  }, [query]);

  if (query.isLoading && rows.length === 0) {
    return (
      <div className="px-4 pb-8 pt-1">
        <Skeleton variant="list" count={4} />
      </div>
    );
  }

  if (query.error && rows.length === 0) {
    return (
      <div className="px-4 py-8 text-center">
        <p className="text-sm text-[var(--content-negative)]">Could not load pending orders.</p>
        <div className="mt-4 mx-auto max-w-xs">
          <BigButton variant="secondary" onClick={onRetry}>
            Try again
          </BigButton>
        </div>
      </div>
    );
  }

  if (!query.isLoading && rows.length === 0) {
    return (
      <div className="px-4 pt-1">
        <EmptyState
          icon={HourglassHighIcon}
          title="No pending orders in the last 30 days."
          description={`No customers are waiting for ${companyName} parts in this window.`}
        />
      </div>
    );
  }

  return (
    <ul className="space-y-3 px-4 pb-8 pt-1">
      {rows.map((item) => (
        <li key={item.id}>
          <button
            type="button"
            onClick={() => onOpenPart(item.item_id)}
            className="w-full text-left"
          >
            <PartnerPendingLineCard item={item} />
          </button>
        </li>
      ))}
      <li>
        <div ref={sentinelRef} className="h-1" aria-hidden />
      </li>
      {query.hasNextPage && (
        <li>
          <BigButton
            variant="secondary"
            loading={query.isFetchingNextPage}
            onClick={() => void query.fetchNextPage()}
          >
            Load more
          </BigButton>
        </li>
      )}
    </ul>
  );
}