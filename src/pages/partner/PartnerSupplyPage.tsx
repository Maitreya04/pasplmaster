import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import { useQueryClient } from '@tanstack/react-query';
import { usePartnerChrome } from '../../context/PartnerChromeContext';
import { PartnerSegmented } from '../../components/partner/PartnerSegmented';
import { PARTNER_PENDING_WINDOW_DAYS } from '../../lib/partner/pendingWindow';
import { PartnerStockList } from '../../components/partner/PartnerStockList';
import { PartnerPendingList } from '../../components/partner/PartnerPendingList';
import { PartnerPartSheet } from '../../components/partner/PartnerPartSheet';
import type { PartnerBucket, PartnerStockRow } from '../../hooks/usePartnerStock';
import {
  flattenPages,
  partnerQueryKeyRoot,
  usePartnerPart,
  usePartnerScope,
  usePartnerStockList,
  usePartnerSummary,
} from '../../hooks/usePartnerStock';

function parseBucket(raw: string | null): PartnerBucket {
  if (raw === 'low' || raw === 'out') return raw;
  return 'all';
}

export default function PartnerSupplyPage(): React.JSX.Element {
  const { tabsRef } = usePartnerChrome();
  const navigate = useNavigate();
  const location = useLocation();
  const [searchParams, setSearchParams] = useSearchParams();
  const queryClient = useQueryClient();
  const { userId, companyId } = usePartnerScope();
  const summaryQuery = usePartnerSummary();
  const companyName = summaryQuery.data?.company_name ?? 'your brand';

  const tab = searchParams.get('tab') === 'pending' ? 'pending' : 'stock';
  const bucket = parseBucket(searchParams.get('bucket'));
  const subGroup = searchParams.get('group');
  const search = searchParams.get('q') ?? '';
  const partParam = searchParams.get('part');
  const partId = partParam ? Number.parseInt(partParam, 10) : null;
  const scrollPending = searchParams.get('at') === 'pending';

  const stockScrollY = useRef(0);
  const pendingScrollY = useRef(0);

  const [now] = useState(() => new Date());

  const stockListForPlaceholder = usePartnerStockList({
    bucket,
    search,
    subGroup,
  });
  const placeholderRow = useMemo(() => {
    if (partId == null) return null;
    const rows = flattenPages(stockListForPlaceholder.data, 'item_id') as PartnerStockRow[];
    return rows.find((r) => r.item_id === partId) ?? null;
  }, [partId, stockListForPlaceholder.data]);

  const partQuery = usePartnerPart(partId, placeholderRow);

  const setReplace = useCallback(
    (mutate: (params: URLSearchParams) => void) => {
      setSearchParams(
        (prev) => {
          const next = new URLSearchParams(prev);
          mutate(next);
          return next;
        },
        { replace: true },
      );
    },
    [setSearchParams],
  );

  useEffect(() => {
    if (tab === 'stock') {
      pendingScrollY.current = window.scrollY;
      window.scrollTo(0, stockScrollY.current);
    } else {
      stockScrollY.current = window.scrollY;
      window.scrollTo(0, pendingScrollY.current);
    }
  }, [tab]);

  const openPart = (row: PartnerStockRow, pendingFocus: boolean) => {
    const params = new URLSearchParams(searchParams);
    params.set('part', String(row.item_id));
    if (pendingFocus) params.set('at', 'pending');
    else params.delete('at');
    navigate({ pathname: location.pathname, search: `?${params.toString()}` }, {
      state: { sheet: true },
    });
  };

  const openPartById = (itemId: number) => {
    const params = new URLSearchParams(searchParams);
    params.set('part', String(itemId));
    params.delete('at');
    navigate({ pathname: location.pathname, search: `?${params.toString()}` }, {
      state: { sheet: true },
    });
  };

  const closeSheet = () => {
    if (location.state && typeof location.state === 'object' && 'sheet' in location.state) {
      navigate(-1);
      return;
    }
    setReplace((params) => {
      params.delete('part');
      params.delete('at');
    });
  };

  const retry = () => {
    void queryClient.invalidateQueries({ queryKey: [...partnerQueryKeyRoot(userId, companyId)] });
  };

  const pendingLines = summaryQuery.data?.pending_lines ?? 0;

  return (
    <div className="mx-auto max-w-6xl pb-6">
      <div
        ref={tabsRef}
        className="sticky z-40 border-b border-[var(--border-subtle)] bg-[var(--bg-primary)] px-4 pt-3 pb-2 shadow-[0_1px_0_0_var(--border-subtle)]"
        style={{ top: 'var(--partner-header-h, 5rem)' }}
      >
        <PartnerSegmented
          options={[
            { id: 'stock', label: 'Stock' },
            { id: 'pending', label: `Pending orders ${pendingLines}` },
          ]}
          value={tab}
          onChange={(id) => {
            setReplace((params) => {
              if (id === 'stock') params.delete('tab');
              else params.set('tab', 'pending');
            });
          }}
        />
        {tab === 'pending' && (
          <p className="mt-2 text-xs text-[var(--content-tertiary)]">
            Last {PARTNER_PENDING_WINDOW_DAYS} days
          </p>
        )}
      </div>

      {tab === 'stock' && (
        <PartnerStockList
          summary={summaryQuery.data}
          summaryLoading={summaryQuery.isLoading}
          summaryError={summaryQuery.error}
          companyName={companyName}
          bucket={bucket}
          onBucketChange={(next) => {
            setReplace((params) => {
              if (next === 'all') params.delete('bucket');
              else params.set('bucket', next);
            });
          }}
          search={search}
          onSearchChange={(value) => {
            setReplace((params) => {
              if (value.trim()) params.set('q', value);
              else params.delete('q');
            });
          }}
          subGroup={subGroup}
          onSubGroupChange={(value) => {
            setReplace((params) => {
              if (value) params.set('group', value);
              else params.delete('group');
            });
          }}
          onOpenPart={openPart}
          onRetry={retry}
        />
      )}

      {tab === 'pending' && (
        <PartnerPendingList companyName={companyName} onOpenPart={openPartById} onRetry={retry} />
      )}

      <PartnerPartSheet
        isOpen={partId != null && Number.isFinite(partId)}
        onClose={closeSheet}
        itemId={partId}
        row={partQuery.data ?? placeholderRow}
        loading={partQuery.isLoading}
        syncedAt={summaryQuery.data?.stock_synced_at ?? null}
        now={now}
        scrollToPending={scrollPending}
        onSeeAllPending={() => {
          closeSheet();
          setReplace((params) => {
            params.set('tab', 'pending');
            params.delete('part');
            params.delete('at');
          });
        }}
      />
    </div>
  );
}