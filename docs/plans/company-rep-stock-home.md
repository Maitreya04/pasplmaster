# Company rep stock home: implementation plan

Status: implemented on branch `cursor/company-rep-stock-home-060e` (Dec 30, 2026). Migration SQL is in-repo but not applied to production.

Source: `company_rep_stock_home_PRD.txt` ("the PRD"). Live figures below are read-only checks from Dec 30, 2026.

**For the implementer:** decisions are made. Follow section 5 in order, one commit per step. Copy the SQL from the appendices exactly; it has been run (section 6). If something in the repo contradicts this plan, stop on that step and report it.

## 1. What gets built

A company rep signs in with phone and PIN and lands on their brand's stock list: Indore and Jabalpur quantities, search, All / Low / Out with counts, sub group chips, and a part sheet on tap. A second tab lists customer orders waiting for stock. The server decides the brand from the login.

### Where this plan differs from the PRD

| PRD says | This plan does | Why |
| --- | --- | --- |
| Freshness is the latest `stock_locationwise.updated_at` | A one-minute job watches the table's own write counter and records when it last moved | The sync never touches `updated_at` on an update. All 25,670 rows have `created_at = updated_at`, so that column would always look old. |
| Reuse the matching in `src/lib/search/itemSearch.ts` | The same idea, written in SQL | Search must run on the server, within the brand and across pages. |
| The client never sends a company id | Reps' requests never carry one, and the server ignores it if they do. Only an admin's preview uses it. | The PRD also asks for an admin preview. |
| Build behind a flag | No flag. Creating a rep account is the switch. | Nobody has the role until an admin creates an account. |
| Pull to refresh stays available | Tap the freshness line, or use the browser's own pull gesture | The app has no pull-to-refresh of its own to keep. |
| 2,274 TAFE and 646 KSPG parts | 2,273 and 645 | The PRD figures each include one inactive part, which the PRD also says to hide. |

All other PRD defaults are adopted as written: the Low rule and its fixed-quantity override, TAFE G left out, negative stock counted as Out with a Check flag, the KSPG company, visible customer names.

### One decision for the owner

**Should Pending orders include lines for parts that are now in stock?** The brief says `waiting_stock` lines only, and the plan does that. But 200 of TAFE's 295 waiting lines, and 48 of KSPG's 131, are for parts that have stock today. A rep will see parts marked In stock with a Pending badge.

- Planned: follow the brief. The count matches the existing recovery status.
- Alternative: also require the part to be out of stock. The list gets shorter, but it hides lines where some stock exists and not enough.

The rule lives in one view, `partner_waiting_lines`, so changing it later is one small migration. This does not block the build.

## 2. Current state, checked in the code

| Finding | Where |
| --- | --- |
| The rep role is picked in the browser, not held by an account. | `src/pages/RoleSelectPage.tsx`, `selectRole('partner', …)` |
| `RequireRole` only checks that some role exists. | `src/App.tsx` |
| The landing page is a demand report: Qty to fulfill, date range, warehouse filter, summary strip, age legend, three tabs. It has no stock list or search. | `src/pages/partner/PartnerSupplyPage.tsx` |
| The header says "Pending demand portal" and "Switch role". | `src/pages/partner/PartnerLayout.tsx` |
| Brand filtering runs in the browser after fetching all brands. | `src/hooks/useOpenPoDemandLines.ts`, `src/hooks/usePendingItems.ts`, `src/lib/purchase/partnerBrandMatch.ts` |
| Those hooks fetch without paging, so the 1,000-row API limit can cut them. | same hooks |
| The pending card is written inline inside the admin tab. | `src/components/supply/SupplyDemandTabs.tsx`, `PendingTab` |
| Low means under 20 for everything. | `DEFAULT_LOW_STOCK_THRESHOLD`, `src/lib/stockDisplay.ts` |
| Stock status is shown by colour alone. | `src/components/supply/LocationStockChips.tsx` |
| `users.role` allows sales, billing, picking and admin only. The live constraint is named `users_role_check`. | database |
| `partner_companies` has no KSPG row. | database |
| Every item name sold in the last 90 days matches exactly one item. | database, 5,835 names |
| The sync reloads `sales` by deleting and inserting, so a job can catch it half loaded. | database |

## 3. Architecture and data design

### 3.1 How a rep is kept to one brand

1. An admin creates the rep under User management and picks the company. This writes `users.role = 'partner'` and one row in `partner_company_users`.
2. The rep activates through the existing Get started page and signs in with phone and PIN. `activate-user`, the login page and PIN reset need no server change.
3. A trigger on `public.users` sets that login's `auth.users.role` to a new Postgres role, `company_rep`. Supabase Auth puts this value in the token's `role` claim ([source](https://github.com/supabase/auth/blob/master/internal/tokens/service.go)), and the Data API switches to that Postgres role.
4. `company_rep` has no access to tables except seven columns of its own `users` row. It can call the four read functions and `current_user_id()`.
5. Each read function finds the company from the session. A rep's `p_company_id` is ignored. A rep without a company gets the error `no_company_linked`, never all brands.

Why a separate Postgres role: staff logins share one broad role. Scoping only inside functions would leave the tables reachable with a rep's token. The separate role closes that without changing any policy staff rely on.

### 3.2 New objects

| Object | Purpose | Who can use it |
| --- | --- | --- |
| `partner_companies.low_threshold_qty numeric` | Optional fixed Low quantity | as today |
| `partner_company_users(user_id PK, partner_company_id, created_by_user_id, created_at)` | One company per rep | admins read |
| role `company_rep` | What a rep's token runs as; 5 s statement timeout | rep logins |
| policy `company_rep_self_read` on `users` | Rep reads own row only | `company_rep` |
| trigger `trg_users_sync_partner_auth_role` on `users` | Keeps the login's Postgres role in step | internal |
| `admin_create_partner_user(p_full_name text, p_partner_company_id integer) → jsonb` | Creates and links a rep | admins (checked inside) |
| `partner_item_sales_90d(item_id PK, qty_sold)` | Daily 90-day sales | internal |
| `partner_sync_state` (one row) | Last stock sync, last sales refresh | internal |
| `partner_record_stock_sync()` | Records a sync, every minute 08:30 to 23:29 IST | cron |
| `refresh_partner_item_sales_90d() → jsonb` | Rebuilds sales at 02:20 IST. Keeps the old numbers if `sales` is empty or under 80% of last time. | cron |
| view `partner_waiting_lines` | The only definition of "customer waiting" | internal |
| `partner_search_key(text)`, `partner_resolve_company(integer)`, `partner_shelf(integer)` | Building blocks | internal |

`public.users` is not a BUSY table. The BUSY tables (`sales`, `ledger`, `customersos`, `stock_mrpnwise`, `stock_locationwise`, `items`) are only read. `partner_item_sales_90d.item_id` has no foreign key because one would add triggers to `items`.

### 3.3 Functions the app calls

All four are `STABLE SECURITY DEFINER` with a fixed `search_path`, callable by `authenticated` (for the admin preview) and `company_rep`.

```text
partner_stock_summary(p_company_id integer = NULL)
  → { company_id, company_name, low_threshold_qty, stock_synced_at, sales_refreshed_at, version,
      buckets: { all, low, out }, sub_groups: [{ name, all, low, out }], pending_lines }

partner_brand_stock(p_bucket text = 'all', p_search text = NULL, p_sub_group text = NULL,
                    p_cursor jsonb = NULL, p_limit integer = 50, p_company_id integer = NULL)
  → { total, rows: [PartnerStockRow], next_cursor }

partner_part(p_item_id bigint, p_company_id integer = NULL)
  → PartnerStockRow, or null when the part is not in the brand

partner_pending_orders(p_item_id bigint = NULL, p_cursor jsonb = NULL,
                       p_limit integer = 50, p_company_id integer = NULL)
  → { rows: [{ id, item_id, part_no, item_name, customer_name, order_number, source,
               qty_pending, created_at }], next_cursor }

PartnerStockRow = { item_id, part_no, alias, alias1, name, sub_group, indore_qty, jabalpur_qty,
                    total_qty, sold_90d, cover_days, status: 'in' | 'low' | 'out',
                    pending_qty, pending_lines }
```

- **Status.** Out: total 0 or below. Low: the company's fixed quantity if set, otherwise sold in 90 days with under 30 days of cover. In: everything else.
- **Order.** All: pending first, then Out, Low, In, then part number. Low: fewest days of cover first. Out: pending first, then recently sold, then the rest. Search: exact part number, prefix, contains, then all words in the name.
- **Search** ignores case, spaces, dots and hyphens in `alias`, `alias1` and `name`.
- **Paging** is keyset. Treat `next_cursor` as opaque and send it back unchanged; `null` means the end. The server clamps the limit to 1–100.
- **`version`** changes only when something visible for this brand changes.

### 3.4 Load

- Poll `partner_stock_summary` every 60 seconds while the page is visible. Refetch lists only when `version` changes. No realtime.
- The core brand read took about 60 ms on production for TAFE (one run). The functions took 60–87 ms on a local copy with production-sized made-up data.
- Fetch 50 rows for the first page and 100 for later ones, so refetching a deep scroll stays cheap.

## 4. File-by-file changes

### New

| File | Contents |
| --- | --- |
| `supabase/migrations/20261230120000_partner_stock_home.sql` | Appendix A |
| `supabase/scripts/verify_partner_stock_home.sql` | Appendix B |
| `supabase/scripts/rollback_partner_stock_home.sql` | Appendix C |
| `src/lib/partner/stockFreshness.ts` and `.test.ts` | Freshness wording |
| `src/hooks/usePartnerStock.ts` | Types and the four queries |
| `src/components/partner/PartnerSegmented.tsx` | Segmented control, using the markup now in `PartnerSupplyPage` |
| `src/components/partner/PartnerStockStatus.tsx` | Shape, word and colour, plus the Check flag |
| `src/components/partner/PartnerStockRow.tsx` | One list row |
| `src/components/partner/PartnerStockList.tsx` | Search, buckets, chips, list and its states |
| `src/components/partner/PartnerPartSheet.tsx` | Part sheet |
| `src/components/partner/PartnerPendingList.tsx` | Pending orders tab |
| `src/components/supply/PendingOrderCard.tsx` | Card moved out of `PendingTab` |

### Modified

| File | Change |
| --- | --- |
| `src/App.tsx` | Route guards; drop the partner SKU route |
| `src/pages/partner/PartnerLayout.tsx` | Brand, freshness, Sign out |
| `src/pages/partner/PartnerSupplyPage.tsx` | Replaced by the stock home shell |
| `src/pages/partner/PartnerSupplySkuDetailPage.tsx` | Deleted |
| `src/pages/RoleSelectPage.tsx` | Card text; send real reps home |
| `src/pages/auth/GetStartedPage.tsx`, `src/pages/auth/ResetPinPage.tsx` | `partner` in `ROLE_HOME`; rep label |
| `src/components/supply/SupplyDemandTabs.tsx` | Use `PendingOrderCard`; output unchanged |
| `src/components/admin/AddUserModal.tsx` | Company rep option and company select |
| `src/components/admin/UserTable.tsx` | Rep label and company; hide two actions |
| `src/pages/admin/UserManagementPage.tsx` | Wire the above |
| `src/hooks/useUserActivationStatus.ts` | `useCreatePartnerUser`, `usePartnerCompanyUsers` |
| `src/lib/admin/userManagement.ts` | Message for `invalid_partner_company` |
| `supabase/functions/_shared/assertStaff.ts` | Reject `partner` |
| `package.json` | `test:partner-freshness` script |

Leave alone: `/admin/supply` pages, `useOpenPoDemandLines`, `usePendingItems`, `LocationStockChips`, `stockDisplay.ts`, and the shared `UserRole` type. Widening `UserRole` would ripple through staff screens.

### Design system pieces to reuse

- **Components** from `src/components/shared`: `SearchInput`, `FilterChip`, `BottomSheet`, `EmptyState`, `Skeleton`, `BigButton`. From `supplyDemandShared.tsx`: `AgePill`, `pendingSourceLabel`, `formatNumber`. From `stockDisplay.ts`: `formatStockQty`.
- **Theme:** `.role-partner` in `src/index.css`. Selected states use `--role-primary-subtle` and `--role-content`, as `FilterChip` does.
- **Tokens only:** `--content-*`, `--bg-*`, `--border-subtle`. No hex values, Tailwind palette colours or new CSS.
- **Type and shape:** part numbers `font-mono text-sm font-semibold`, names `text-sm`, meta `text-xs`, quantities `tabular-nums`. Cards `rounded-2xl border border-[var(--border-subtle)] bg-[var(--bg-secondary)]`.
- **Icons:** Phosphor only.
- **Touch:** every tap target is at least 44 px high.

## 5. Implementation steps

After every step: `npx tsc -b` passes and lint reports no new problems (baseline in section 6).

### Step 1. SQL files

Create the three SQL files from the appendices, unchanged. **Do not apply them to Supabase.**

Accept when:
- The files match the appendices exactly, plus a final newline.
- `rg -n '\$\$' supabase/migrations/20261230120000_partner_stock_home.sql` finds nothing.
- Every BUSY table name in the migration appears only in a `FROM`, `JOIN`, `::regclass` or comment.

### Step 2. Keep reps out of staff functions

In `assertStaff.ts`, select `id, role` and return the existing 403 `forbidden` when `role === 'partner'`. Do not deploy.

Accept when: only that file changed, and staff behaviour is the same.

### Step 3. Freshness helper

```ts
export interface StockFreshness { text: string; stale: boolean }
export function describeStockFreshness(syncedAt: string | null, now: Date): StockFreshness;
```

Work in IST whatever the phone's time zone (`Intl.DateTimeFormat` with `timeZone: 'Asia/Kolkata'`). "Sync hours" are 10:45 AM to 9:15 PM. That is 15 minutes after syncing normally starts, so the morning does not open with a false warning.

| Case | Text | Stale |
| --- | --- | --- |
| `null` | Stock time not known yet | no |
| Under 1 minute, or in the future | Stock updated just now | no |
| 1 to 15 minutes | Stock updated 12 min ago | no |
| Over 15 minutes, in sync hours, under 60 | Stock last updated 48 min ago. Numbers may be old. | yes |
| Over 15 minutes, in sync hours, 60 or more | Stock last updated today, 2:10 PM. Numbers may be old. (or `yesterday, …`, or `28 Dec, …`) | yes |
| Over 15 minutes, outside sync hours | Stock as of yesterday, 6:34 PM (or `today, …`, or `28 Dec, …`) | no |

Accept when: a `node:assert/strict` test in the style of `src/lib/billing/orderAgeTier.test.ts` covers every row, both edges of sync hours, and a UTC date that differs from the IST date. `npm run test:partner-freshness` passes.

### Step 4. Data hooks

In `src/hooks/usePartnerStock.ts`, define the types from section 3.3 and:

- `usePartnerScope()` returns `{ userId, companyId }`. `companyId` is `partnerCompanyId` from `useAuth()`. It is set only in the admin preview and `null` for a rep.
- `usePartnerSummary()`: key `['partner', userId, companyId, 'summary']`, `refetchInterval: 60_000`, `refetchIntervalInBackground: false`, `refetchOnWindowFocus: true`, `staleTime: 30_000`.
- `usePartnerStockList({ bucket, search, subGroup })`: `useInfiniteQuery`, key `['partner', userId, companyId, 'stock', bucket, subGroup, search]`, `initialPageParam: null`, `getNextPageParam: (last) => last.next_cursor ?? undefined`. Use `p_limit` 50 when the cursor is null, otherwise 100.
- `usePartnerPart(itemId, row?)`: `row` as `placeholderData`; disabled when `itemId` is null.
- `usePartnerPendingOrders(itemId?)`: `useInfiniteQuery`, same paging.
- `usePartnerVersionSync()`: called once, in `PartnerLayout`. When `summary.version` changes from a previous non-null value, invalidate every `['partner', userId, companyId]` query except the summary. **Never put `version` in a query key**; that would drop the loaded pages.
- `flattenPages(pages, key)`: removes repeats by id, since a row can move between pages while the rep scrolls.
- `isNotLinkedError(error)`: message contains `no_company_linked`.

Send `p_company_id` only when `companyId` is not null. Set `retry: (n, e) => !isNotLinkedError(e) && !shouldRecoverSessionFromError(e) && n < 2`.

Accept when: nothing in the file reads a table directly, and a rep's requests contain no `p_company_id`.

### Step 5. Routes and entry

- `App.tsx`: in `RequireRole`, after the existing checks, return `<Navigate to="/partner/supply" replace />` when `role === 'partner'`. Wrap `/partner` in `RequireAuth` then `RequirePartnerRole`, **not** `RequireRole`, or it will loop. Remove the `supply/sku/:itemId` route and its lazy import, and delete the page. Add an index redirect from `/partner` to `supply`.
- `RoleSelectPage.tsx`: description becomes "See live stock for a brand". When `role === 'partner' && !canSwitchRoles`, redirect to `/partner/supply`.
- `GetStartedPage.tsx` and `ResetPinPage.tsx`: add `partner: '/partner/supply'` to `ROLE_HOME`. Where the page shows role and branch, show "Company rep" with no branch for a partner.

Accept when: a rep opening `/`, `/select-role`, `/sales`, `/billing/queue`, `/picking` or `/admin` lands on `/partner/supply`. Staff routes behave as before. The admin preview opens from the role page.

### Step 6. Layout header

`PartnerLayout.tsx`, sticky, `h-16`:

- Left: `company_name` in `text-lg font-bold`, with a `Skeleton`-style bar while loading. Never show the rep's own name in its place.
- Below it: a button with the freshness text and `ArrowsClockwiseIcon`. Tapping it refetches every `['partner', userId, companyId]` query, and the icon spins while fetching. When stale, use `WarningIcon` and `--content-warning-on-light`. Recompute the text every 30 seconds.
- Right: Sign out, calling `logout()` and then going to `/login`. In the admin preview (`canSwitchRoles`), show "Exit preview" instead, with today's `switchRole()` behaviour.
- Call `usePartnerVersionSync()` here.

Accept when: "Pending demand portal" and "Switch role" are gone, and only one summary request runs per minute.

### Step 7. Status and row

`PartnerStockStatus({ status, totalQty })`:

| Status | Icon | Word | Colour |
| --- | --- | --- | --- |
| in | `CircleIcon weight="fill"` | In stock | `--content-positive` |
| low | `CircleHalfIcon weight="fill"` | Low | `--content-signal-low` |
| out | `CircleIcon weight="bold"` | Out | `--content-signal-out` |

When `totalQty < 0`, add a small "Check" pill (`--bg-warning-subtle`, `--content-warning`).

`PartnerStockRow({ row, onOpen, onOpenPending })`:

```text
line 1  part_no (or the name when part_no is null)              [Pending 6]
line 2  name (skip when it is already on line 1), one line, truncated
line 3  status      Indore 3      Jabalpur 0
```

- The container is `relative`. The row's button fills it (`absolute inset-0`, with an `aria-label` of part, status and both quantities). The Pending badge is a separate button above it (`relative z-10`). Never nest buttons.
- The pressed state is `active:bg-[var(--bg-tertiary)]`. Rows sit in one card with `divide-y divide-[var(--border-subtle)]`.
- The badge shows `pending_qty`, only when `pending_lines > 0`. It uses the badge style already in `PendingTab`.
- Show quantities through `formatStockQty`, including negatives and fractions.

Accept when: status is still readable in greyscale, and both locations show on every row at 360 px wide.

### Step 8. Stock home

`PartnerSupplyPage.tsx` owns the URL state:

| Param | Values | On change |
| --- | --- | --- |
| `tab` | absent = Stock, `pending` | replace |
| `bucket` | absent = all, `low`, `out` | replace |
| `group` | sub group name | replace |
| `q` | search text | replace |
| `part` | item id: sheet open | **push**, with `state: { sheet: true }` |
| `at` | `pending`: scroll the sheet to its pending lines | set with `part` |

Closing the sheet calls `navigate(-1)` when `location.state?.sheet` is set, otherwise it removes `part` and `at` with replace. So Back closes the sheet, and a shared link still works. The list stays mounted underneath and keeps its scroll position. Keep each tab's `window.scrollY` in a ref and restore it on return.

`PartnerStockList.tsx`, top to bottom:

1. Tabs, in the page: `PartnerSegmented` with "Stock" and "Pending orders 295" (`pending_lines`).
2. `SearchInput`: `autoFocus={false}`, `debounceMs={300}`, placeholder "Search part no. or name". Sticky at `top-16`.
3. Buckets: `PartnerSegmented` with All, Low and Out, each with its count.
4. Sub group chips: `FilterChip` in a horizontally scrolling row, All first. Counts follow the active bucket. Hide the row when there is only one group. The chip is 32 px high, so extend its hit area from the wrapper (`[&>button]:relative [&>button]:before:absolute [&>button]:before:-inset-y-1.5 [&>button]:before:inset-x-0 [&>button]:before:content-['']`) instead of changing the shared component.
5. While searching, a result line: "4 results in Out", with the group added when one is chosen. For All, "4 results".
6. Rows. An `IntersectionObserver` on a marker 600 px before the end calls `fetchNextPage`. Keep a visible "Load more" button as the fallback.

Use `keepPreviousData` so rows do not flash on each keystroke, and dim them (`opacity-60`) while showing old results.

| State | What shows |
| --- | --- |
| First load | `Skeleton variant="list"`; header and controls stay in place |
| Low is empty | No TAFE parts are running low right now. |
| Out is empty | Every TAFE part has stock right now. |
| No match | No TAFE part matches 12345. / Check the part number, or search all buckets. Button "Search all buckets" clears `bucket` and `group`; show it only when one is set. |
| Error, nothing loaded | Could not load stock. Button "Try again". |
| Error, list on screen | Keep the list; above it "Could not load stock. Last loaded 10:42 AM. Try again." |
| Not linked | Your account is not linked to a company yet. Contact PASPL. Hide all controls. |

"TAFE" above stands for `company_name`.

Accept when:
- The first rows are visible without scrolling at 390 × 844.
- Search, bucket and group combine, and the counts match the server.
- Opening and closing a part keeps bucket, search and scroll position. So does the phone's Back button.
- The date range, warehouse filter, summary strip, age legend, Qty to fulfill, and the Items / Orders / Queue tabs are gone.

### Step 9. Part sheet

`PartnerPartSheet.tsx` uses `BottomSheet` with the part number as title (the name when there is none). Contents:

1. Name, sub group, `PartnerStockStatus`. Show `alias1` as small mono text when it differs from the title.
2. Indore, Jabalpur, Total.
3. "Sold last 90 days". "Cover": `about 19 days`, or `No sales in 90 days`, or `Out of stock` when the total is 0 or below.
4. "Pending for customers (2)": customer, order number, quantity and `AgePill` per line, and "Show more" when there is a next page. With no lines: "No customers are waiting for this part."
5. "See all pending orders": goes to `?tab=pending`, replacing the sheet's history entry.
6. The freshness line.

With `at=pending`, scroll section 4 into view after it loads. If the part comes back null, show "This part is not in your brand's list."

Accept when: opening from a row shows data at once from the row, opening from the badge lands on the pending lines, and opening `?part=…` directly works.

### Step 10. Pending orders tab

Move the card in `PendingTab` to `PendingOrderCard.tsx`:

```ts
interface PendingOrderCardProps {
  item: Pick<PendingItem, 'customer_name' | 'source' | 'order_number' | 'item_name' | 'qty_pending' | 'created_at'>;
  locationLabel?: string;
  note?: string | null;
  showQtyLine?: boolean; // admin's second "Qty" line
  children?: ReactNode;  // admin's stock chips
}
```

`PendingTab` passes everything and must render exactly the same markup as before. `PartnerPendingList` passes only `item`, wraps the card in a button that opens that part's sheet, and pages like the stock list. When empty: "No customers are waiting for TAFE parts right now." Its loading and error states follow Step 8.

Accept when: the admin Queue tab markup is unchanged, and the rep's list shows no note, location or stock chips.

### Step 11. Admin creates a rep

- `useCreatePartnerUser()` calls `admin_create_partner_user` with `p_full_name` and `p_partner_company_id`, and refreshes the same list as `useCreateUser`.
- `usePartnerCompanyUsers()` reads `user_id, partner_company_id` from `partner_company_users`.
- `AddUserModal`: add "Company rep" to this form's role options only. Leave `MANAGEABLE_ROLES` alone, because the edit form uses it too. When chosen, replace the Branch field with a required Company select from `usePartnerCompanies()`. Submit through a new `onCreateRep({ fullName, partnerCompanyId })` prop.
- `UserManagementPage`: its role filter also uses `MANAGEABLE_ROLES`, so add "Company rep" to that filter in place.
- `UserTable`: for role `partner`, show "Company rep" and the company name in place of the branch. Leave out "Edit details" and "Login as user". Keep revoke, deactivate and reactivate.
- Error `invalid_partner_company`: "Choose a company."

Accept when: creating sales, billing and picking users sends exactly the same request as before.

### Step 12. Clean up and finish

- Search for `mode === 'partner'`, `brandKeys`, `partnerBrandMatch` and the partner copy in `SupplyDemandSkuDetailView`. Remove a partner-only branch only when nothing calls it any more. If a removal would touch the admin screens' behaviour, leave it.
- Run everything in section 6, then update the pull request's title and description to describe the feature.

## 6. Tests and verification

### Already done while planning

Run on a local PostgreSQL 16 copy with made-up data at production size:

- The migration applied as a non-superuser and can be run twice. The verify script passed. Rollback and re-apply worked.
- Paging returned every row exactly once for All, Low, Out, search and pending.
- Through a real PostgREST server with a rep token: `items`, `stock_locationwise`, `sales`, `pending_items`, `orders`, `partner_companies` and other users were all refused (403). Asking for KSPG as a TAFE rep returned TAFE. Staff got `no_company_linked`. The admin preview worked.

Not tested: a real Supabase login, and anything on production beyond read-only checks.

### For the implementation run

| Check | Expected |
| --- | --- |
| `npx tsc -b`, `npm run build` | pass (both pass on `main` today) |
| `npm run lint` | no new problems; `main` already reports 115 (100 errors, 15 warnings) |
| `npm run test:partner-freshness`, `npm run test:order-age-tier` | pass |
| `npm run test:contrast` | already fails on `main`; no new failures |
| Migration, verify and rollback on a local or throwaway Postgres, if available | pass |
| Browser, 390 × 844 and 360 × 740 | the walkthrough below |

The database changes will not be live, so test the UI in a browser that answers `**/rest/v1/rpc/partner_*` and the login calls with fixture data. Keep fixtures and scripts out of the repo.

Walkthrough: sign in and land on the list; scroll to page 2; search a part; open Low and Out; pick a sub group; open a part, press Back, check the scroll position; open from the Pending badge; open Pending orders; see each empty, error, stale and not-linked state; sign out. Then check that `/admin/supply` and User management are unchanged for an admin.

## 7. Rollout, risks and rollback

### Rollout (each step needs the owner's go-ahead)

1. Run section B of the verify script on production and keep the output.
2. Apply the migration. Run the full verify script; it rolls back everything it creates. Expect TAFE near 2,273 / 117 / 658 and KSPG near 645 / 35 / 248 (all / low / out), and BUSY table numbers identical to step 1.
3. Redeploy `verify-item` and `send-internal-notification`, which share `assertStaff.ts`.
4. Merge and deploy the app.
5. Create **one** test rep. Sign in and check that the token's `role` claim is `company_rep`, and that reading `/rest/v1/items` with it returns 403. **Give no real rep a login until this passes.**
6. Pilot with one TAFE and one KSPG rep. Then link reps for Lucas, Varroc and Tiger Power.

### Risks

| Risk | What limits it |
| --- | --- |
| Supabase does not issue the `company_rep` token as expected | Rollout step 5 catches it before any rep has a login. |
| Pending badge on parts that are in stock | Owner decision in section 1; one view to change. |
| Freshness is blank right after the migration | "Stock time not known yet" until the first sync, normally about a minute in sync hours. |
| A server restart resets the write counter | The job stores the new value without claiming a sync, and recovers on the next write. |
| The sync does not run on some day (a holiday, for example) | The stale warning shows. It is accurate, but expect a question. |
| Low is wrong because `sales` was mid-reload | The 80% guard keeps the previous numbers. |
| More reps means more polling | One brand-scoped call per rep per minute, only while the page is visible. Watch database CPU during the pilot. |
| A rep needs to change company | Not in v1. Deactivate and create a new account. |

### Rollback

1. Revert the app deploy.
2. Run the rollback script. It deactivates rep accounts first, then removes the functions, summary tables and jobs.
3. It keeps the `company_rep` role, the trigger and the `partner` role value on purpose. Removing them could turn a rep's login into a staff login. No BUSY table is touched in either direction.

## Appendix A. Migration

`supabase/migrations/20261230120000_partner_stock_home.sql`

```sql
-- Company rep stock home: rep accounts, brand-scoped read RPCs, summary tables, cron.
-- Reads BUSY live tables only. No DDL, trigger, index, FK or write on
-- sales, ledger, customersos, stock_mrpnwise, stock_locationwise, items.

-- 1) Company settings ---------------------------------------------------------
ALTER TABLE public.partner_companies
  ADD COLUMN IF NOT EXISTS low_threshold_qty numeric
  CONSTRAINT partner_companies_low_threshold_qty_check
  CHECK (low_threshold_qty IS NULL OR low_threshold_qty > 0);

COMMENT ON COLUMN public.partner_companies.low_threshold_qty IS
  'NULL: Low = sold in 90 days and under 30 days of cover. Set: Low = 0 < stock <= this qty.';

INSERT INTO public.partner_companies (display_name, brand_keys)
SELECT 'KSPG', ARRAY['KSPG']
WHERE NOT EXISTS (
  SELECT 1 FROM public.partner_companies WHERE upper(btrim(display_name)) = 'KSPG'
);

-- 2) Rep accounts -------------------------------------------------------------
ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_role_check;
ALTER TABLE public.users ADD CONSTRAINT users_role_check
  CHECK (role = ANY (ARRAY['sales', 'billing', 'picking', 'admin', 'partner']));

CREATE TABLE IF NOT EXISTS public.partner_company_users (
  user_id            bigint PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
  partner_company_id integer NOT NULL REFERENCES public.partner_companies(id),
  created_by_user_id bigint,
  created_at         timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.partner_company_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_company_users FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.partner_company_users TO authenticated;
DROP POLICY IF EXISTS partner_company_users_admin_read ON public.partner_company_users;
CREATE POLICY partner_company_users_admin_read ON public.partner_company_users
  FOR SELECT TO authenticated
  USING ((SELECT public.current_user_role()) = 'admin');

-- 3) Dedicated Postgres role: a rep token cannot read any table except its own
--    users row, whatever RLS says for "authenticated".
DO $role$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'company_rep') THEN
    CREATE ROLE company_rep NOLOGIN NOINHERIT;
  END IF;
END
$role$;
GRANT company_rep TO authenticator;
ALTER ROLE company_rep SET statement_timeout = '5s';

GRANT SELECT (id, full_name, role, stock_location_code, phone, is_active, auth_id)
  ON public.users TO company_rep;
DROP POLICY IF EXISTS company_rep_self_read ON public.users;
CREATE POLICY company_rep_self_read ON public.users
  FOR SELECT TO company_rep
  USING (id = (SELECT public.current_user_id()));
GRANT EXECUTE ON FUNCTION public.current_user_id() TO company_rep;

-- Supabase Auth copies auth.users.role into the JWT "role" claim.
CREATE OR REPLACE FUNCTION public.sync_partner_auth_role()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  v_target text;
BEGIN
  IF NEW.auth_id IS NULL THEN
    RETURN NULL;
  END IF;
  IF NEW.role = 'partner' THEN
    v_target := 'company_rep';
  ELSIF TG_OP = 'UPDATE' AND OLD.role = 'partner' THEN
    v_target := 'authenticated';
  ELSE
    RETURN NULL;
  END IF;
  UPDATE auth.users SET role = v_target
  WHERE id = NEW.auth_id AND role IS DISTINCT FROM v_target;
  RETURN NULL;
END;
$fn$;
REVOKE ALL ON FUNCTION public.sync_partner_auth_role() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_users_sync_partner_auth_role ON public.users;
CREATE TRIGGER trg_users_sync_partner_auth_role
  AFTER INSERT OR UPDATE OF role, auth_id ON public.users
  FOR EACH ROW EXECUTE FUNCTION public.sync_partner_auth_role();

CREATE OR REPLACE FUNCTION public.admin_create_partner_user(
  p_full_name text,
  p_partner_company_id integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_actor_user_id bigint;
  v_full_name text := btrim(p_full_name);
  v_user_id bigint;
BEGIN
  v_actor_user_id := public.assert_current_admin();

  IF v_full_name IS NULL OR length(v_full_name) < 2 OR length(v_full_name) > 50 THEN
    RETURN jsonb_build_object('success', false, 'error', 'invalid_full_name');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.partner_companies WHERE id = p_partner_company_id AND is_active
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'invalid_partner_company');
  END IF;
  IF EXISTS (SELECT 1 FROM public.users WHERE lower(full_name) = lower(v_full_name)) THEN
    RETURN jsonb_build_object('success', false, 'error', 'duplicate_full_name');
  END IF;

  -- stock_location_code is NOT NULL; it has no meaning for a rep.
  INSERT INTO public.users (full_name, role, stock_location_code, is_active, created_by_user_id)
  VALUES (v_full_name, 'partner', 'main_store', true, v_actor_user_id)
  RETURNING id INTO v_user_id;

  INSERT INTO public.partner_company_users (user_id, partner_company_id, created_by_user_id)
  VALUES (v_user_id, p_partner_company_id, v_actor_user_id);

  PERFORM public.log_user_admin_event(
    v_user_id, v_actor_user_id, 'user_created',
    jsonb_build_object('full_name', v_full_name, 'role', 'partner',
                       'partner_company_id', p_partner_company_id)
  );
  RETURN jsonb_build_object('success', true, 'user_id', v_user_id, 'full_name', v_full_name);
END;
$fn$;
REVOKE ALL ON FUNCTION public.admin_create_partner_user(text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_create_partner_user(text, integer) TO authenticated;

-- 4) Precomputed state --------------------------------------------------------
-- item_id has no FK on purpose: a FK would add RI triggers to public.items.
CREATE TABLE IF NOT EXISTS public.partner_item_sales_90d (
  item_id  bigint PRIMARY KEY,
  qty_sold numeric NOT NULL
);

CREATE TABLE IF NOT EXISTS public.partner_sync_state (
  id                  smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  stock_write_counter bigint NOT NULL,
  stock_synced_at     timestamptz,
  sales_source_rows   integer,
  sales_refreshed_at  timestamptz
);
ALTER TABLE public.partner_item_sales_90d ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_sync_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.partner_item_sales_90d, public.partner_sync_state
  FROM PUBLIC, anon, authenticated;

INSERT INTO public.partner_sync_state (id, stock_write_counter)
VALUES (1, pg_stat_get_tuples_inserted('public.stock_locationwise'::regclass)
         + pg_stat_get_tuples_updated('public.stock_locationwise'::regclass))
ON CONFLICT (id) DO NOTHING;

-- The worker never writes stock_locationwise.updated_at on update, so the table's
-- own write counter is the only signal that a sync happened.
CREATE OR REPLACE FUNCTION public.partner_record_stock_sync()
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
  UPDATE public.partner_sync_state st
  SET stock_synced_at = CASE WHEN c.n > st.stock_write_counter THEN now() ELSE st.stock_synced_at END,
      stock_write_counter = c.n
  FROM (
    SELECT pg_stat_get_tuples_inserted('public.stock_locationwise'::regclass)
         + pg_stat_get_tuples_updated('public.stock_locationwise'::regclass) AS n
  ) c
  WHERE st.id = 1 AND st.stock_write_counter IS DISTINCT FROM c.n;
$fn$;

CREATE OR REPLACE FUNCTION public.refresh_partner_item_sales_90d()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
SET max_parallel_workers_per_gather = 0
SET statement_timeout = '120s'
AS $fn$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_rows integer;
  v_previous integer;
  v_items integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtext('refresh_partner_item_sales_90d')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'already_running');
  END IF;

  CREATE TEMP TABLE tmp_partner_sales ON COMMIT DROP AS
  SELECT s."Itemname" AS item_name,
         sum(greatest(public.busy_sales_number(s."Qty"), 0)) AS qty_sold,
         count(*) AS line_count
  FROM public.sales s
  WHERE public.busy_sales_date(s."VchDate") > v_today - 90
    AND public.busy_sales_date(s."VchDate") <= v_today
  GROUP BY s."Itemname";

  SELECT coalesce(sum(line_count), 0)::integer INTO v_rows FROM tmp_partner_sales;
  SELECT sales_source_rows INTO v_previous FROM public.partner_sync_state WHERE id = 1;

  -- The worker deletes and reloads sales. Keep yesterday's numbers if we caught
  -- the table part way through a reload.
  IF v_rows = 0 OR v_rows < coalesce(v_previous, 0) * 0.8 THEN
    RETURN jsonb_build_object('success', false, 'error', 'source_volume_guard',
                              'rows', v_rows, 'previous', v_previous);
  END IF;

  DELETE FROM public.partner_item_sales_90d WHERE item_id IS NOT NULL;
  INSERT INTO public.partner_item_sales_90d (item_id, qty_sold)
  SELECT i.id, t.qty_sold
  FROM tmp_partner_sales t
  JOIN public.items i ON i.name = t.item_name
  WHERE t.qty_sold > 0;
  GET DIAGNOSTICS v_items = ROW_COUNT;

  UPDATE public.partner_sync_state
  SET sales_source_rows = v_rows, sales_refreshed_at = now()
  WHERE id = 1;
  RETURN jsonb_build_object('success', true, 'rows', v_rows, 'items', v_items);
END;
$fn$;
REVOKE ALL ON FUNCTION public.partner_record_stock_sync(), public.refresh_partner_item_sales_90d()
  FROM PUBLIC, anon, authenticated;

-- 5) Internal building blocks (no grants; only the RPCs below call them) -------
-- The one place that defines "a customer is waiting".
CREATE OR REPLACE VIEW public.partner_waiting_lines AS
SELECT p.id, p.item_id, p.item_name, p.customer_name, p.order_number, p.source,
       p.qty_pending, p.created_at
FROM public.pending_items p
WHERE p.status = 'pending'
  AND p.recovery_status = 'waiting_stock'
  AND (SELECT o.workflow_status FROM public.orders o WHERE o.id = p.order_id)
      IS DISTINCT FROM 'rejected';
REVOKE ALL ON public.partner_waiting_lines FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.partner_search_key(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $fn$
  SELECT regexp_replace(lower(coalesce(p_value, '') COLLATE "C"), '[^a-z0-9]', '', 'g')
$fn$;

-- Partner: always the linked company; p_company_id is ignored.
-- Admin: the requested company (preview). Everyone else: error.
CREATE OR REPLACE FUNCTION public.partner_resolve_company(p_company_id integer)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_user record;
  v_company_id integer;
BEGIN
  SELECT id, role INTO v_user
  FROM public.users
  WHERE auth_id = auth.uid() AND is_active;

  IF v_user.role = 'partner' THEN
    SELECT partner_company_id INTO v_company_id
    FROM public.partner_company_users WHERE user_id = v_user.id;
  ELSIF v_user.role = 'admin' THEN
    v_company_id := p_company_id;
  END IF;

  SELECT id INTO v_company_id
  FROM public.partner_companies WHERE id = v_company_id AND is_active;
  IF v_company_id IS NULL THEN
    RAISE EXCEPTION 'no_company_linked';
  END IF;
  RETURN v_company_id;
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_shelf(p_company_id integer)
RETURNS TABLE (
  item_id bigint, part_no text, alias text, alias1 text, name text, sub_group text,
  indore_qty numeric, jabalpur_qty numeric, total_qty numeric,
  sold_90d numeric, cover_days numeric, status text,
  pending_qty numeric, pending_lines bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
ROWS 2500
AS $fn$
  WITH company AS (
    SELECT c.low_threshold_qty,
           ARRAY(SELECT upper(btrim(k) COLLATE "C") FROM unnest(c.brand_keys) k WHERE btrim(k) <> '') AS keys
    FROM public.partner_companies c
    WHERE c.id = p_company_id AND c.is_active
  ),
  parts AS MATERIALIZED (
    SELECT i.id, i.busy_code, i.name,
           nullif(btrim(i.alias), '') AS alias,
           nullif(btrim(i.alias1), '') AS alias1,
           coalesce(nullif(btrim(i.parent_group), ''), 'Other') AS sub_group
    FROM public.items i, company c
    WHERE i.is_active IS NOT FALSE
      AND (upper(btrim(i.main_group) COLLATE "C") = ANY (c.keys)
           OR upper(btrim(i.parent_group) COLLATE "C") = ANY (c.keys))
  ),
  stock AS (
    SELECT s.busy_code,
           sum(s.stock_qty) FILTER (WHERE public.normalize_stock_location_code(s.stock_location) = 'main_store') AS indore,
           sum(s.stock_qty) FILTER (WHERE public.normalize_stock_location_code(s.stock_location) = 'jabalpur') AS jabalpur
    FROM public.stock_locationwise s
    WHERE s.busy_code IN (SELECT p.busy_code FROM parts p)
    GROUP BY s.busy_code
  ),
  waiting AS (
    SELECT w.item_id, sum(w.qty_pending) AS qty, count(*) AS lines
    FROM public.partner_waiting_lines w
    WHERE w.item_id IN (SELECT p.id FROM parts p)
    GROUP BY w.item_id
  ),
  joined AS (
    SELECT p.id, p.alias, p.alias1, p.name, p.sub_group,
           coalesce(s.indore, 0) AS indore, coalesce(s.jabalpur, 0) AS jabalpur,
           coalesce(s.indore, 0) + coalesce(s.jabalpur, 0) AS total,
           coalesce(d.qty_sold, 0) AS sold,
           coalesce(w.qty, 0) AS pending_qty, coalesce(w.lines, 0) AS pending_lines
    FROM parts p
    LEFT JOIN stock s ON s.busy_code = p.busy_code
    LEFT JOIN public.partner_item_sales_90d d ON d.item_id = p.id
    LEFT JOIN waiting w ON w.item_id = p.id
  )
  SELECT j.id, coalesce(j.alias, j.alias1), j.alias, j.alias1, j.name, j.sub_group,
         j.indore, j.jabalpur, j.total, j.sold,
         CASE WHEN j.total > 0 AND j.sold > 0 THEN round(j.total * 90 / j.sold, 2) END,
         CASE
           WHEN j.total <= 0 THEN 'out'
           WHEN c.low_threshold_qty IS NOT NULL THEN
             CASE WHEN j.total <= c.low_threshold_qty THEN 'low' ELSE 'in' END
           WHEN j.sold > 0 AND j.total * 90 < 30 * j.sold THEN 'low'
           ELSE 'in'
         END,
         j.pending_qty, j.pending_lines
  FROM joined j, company c
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_search_key(text),
  public.partner_resolve_company(integer),
  public.partner_shelf(integer)
FROM PUBLIC, anon, authenticated;

-- 6) RPCs -----------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.partner_stock_summary(p_company_id integer DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
BEGIN
  RETURN (
    WITH shelf AS MATERIALIZED (SELECT * FROM public.partner_shelf(v_company_id)),
    groups AS (
      SELECT sub_group,
             count(*) AS n_all,
             count(*) FILTER (WHERE status = 'low') AS n_low,
             count(*) FILTER (WHERE status = 'out') AS n_out
      FROM shelf GROUP BY sub_group
    )
    SELECT jsonb_build_object(
      'company_id', c.id,
      'company_name', c.display_name,
      'low_threshold_qty', c.low_threshold_qty,
      'stock_synced_at', st.stock_synced_at,
      'sales_refreshed_at', st.sales_refreshed_at,
      'version', (SELECT coalesce(sum(hashtextextended(
                    concat_ws('|', item_id, indore_qty, jabalpur_qty, status, pending_qty, pending_lines), 0)), 0)::text
                  FROM shelf),
      'buckets', (SELECT jsonb_build_object('all', coalesce(sum(n_all), 0), 'low', coalesce(sum(n_low), 0),
                                            'out', coalesce(sum(n_out), 0)) FROM groups),
      'sub_groups', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', sub_group, 'all', n_all,
                                                                  'low', n_low, 'out', n_out)
                                               ORDER BY n_all DESC, sub_group), '[]'::jsonb) FROM groups),
      'pending_lines', (SELECT coalesce(sum(pending_lines), 0) FROM shelf)
    )
    FROM public.partner_companies c
    LEFT JOIN public.partner_sync_state st ON st.id = 1
    WHERE c.id = v_company_id
  );
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_brand_stock(
  p_bucket text DEFAULT 'all',
  p_search text DEFAULT NULL,
  p_sub_group text DEFAULT NULL,
  p_cursor jsonb DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_key text := public.partner_search_key(p_search);
  v_searching boolean := v_key <> '';
  v_tokens text[];
BEGIN
  IF p_bucket IS NULL OR p_bucket NOT IN ('all', 'low', 'out') THEN
    RAISE EXCEPTION 'invalid_bucket';
  END IF;
  SELECT coalesce(array_agg('%' || t.k || '%'), '{}') INTO v_tokens
  FROM (
    SELECT public.partner_search_key(w) AS k
    FROM regexp_split_to_table(coalesce(p_search, ''), '\s+') w
  ) t
  WHERE t.k <> '';

  RETURN (
    WITH candidates AS (
      SELECT s.*,
             CASE WHEN v_searching THEN public.partner_search_key(s.alias) END AS a,
             CASE WHEN v_searching THEN public.partner_search_key(s.alias1) END AS a1,
             CASE WHEN v_searching THEN public.partner_search_key(s.name) END AS n
      FROM public.partner_shelf(v_company_id) s
      WHERE (p_bucket = 'all' OR s.status = p_bucket)
        AND (p_sub_group IS NULL OR s.sub_group = p_sub_group)
    ),
    keyed AS MATERIALIZED (
      SELECT c.*,
             CASE
               WHEN v_searching THEN CASE
                 WHEN c.a = v_key OR c.a1 = v_key THEN 0
                 WHEN starts_with(c.a, v_key) OR starts_with(c.a1, v_key) THEN 1
                 WHEN position(v_key IN c.a) > 0 OR position(v_key IN c.a1) > 0 THEN 2
                 WHEN c.n LIKE ALL (v_tokens) THEN 3
               END
               WHEN p_bucket = 'low' THEN 0
               WHEN p_bucket = 'out' THEN CASE WHEN c.pending_lines > 0 THEN 0 WHEN c.sold_90d > 0 THEN 1 ELSE 2 END
               ELSE CASE WHEN c.pending_lines > 0 THEN 0 ELSE 10 END
                  + CASE c.status WHEN 'out' THEN 0 WHEN 'low' THEN 1 ELSE 2 END
             END AS k1,
             CASE WHEN p_bucket = 'low' AND NOT v_searching THEN coalesce(c.cover_days, 1000000000) ELSE 0 END AS k2,
             lower(coalesce(c.part_no, c.name)) COLLATE "C" AS k3
      FROM candidates c
    ),
    matched AS (SELECT * FROM keyed WHERE k1 IS NOT NULL),
    page AS (
      SELECT * FROM matched
      WHERE p_cursor IS NULL
         OR (k1, k2, k3, item_id) > ((p_cursor->>0)::integer, (p_cursor->>1)::numeric,
                                     (p_cursor->>2) COLLATE "C", (p_cursor->>3)::bigint)
      ORDER BY k1, k2, k3, item_id
      LIMIT v_limit + 1
    ),
    numbered AS (SELECT page.*, row_number() OVER (ORDER BY k1, k2, k3, item_id) AS rn FROM page)
    SELECT jsonb_build_object(
      'total', (SELECT count(*) FROM matched),
      'rows', coalesce(
        jsonb_agg(to_jsonb(numbered) - ARRAY['a', 'a1', 'n', 'k1', 'k2', 'k3', 'rn'] ORDER BY rn)
          FILTER (WHERE rn <= v_limit), '[]'::jsonb),
      'next_cursor', CASE WHEN count(*) > v_limit THEN
        (SELECT jsonb_build_array(l.k1::text, l.k2::text, l.k3, l.item_id::text) FROM numbered l WHERE l.rn = v_limit)
      END
    )
    FROM numbered
  );
END;
$fn$;

CREATE OR REPLACE FUNCTION public.partner_part(
  p_item_id bigint,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
  SELECT to_jsonb(s)
  FROM public.partner_shelf(public.partner_resolve_company(p_company_id)) s
  WHERE s.item_id = p_item_id
$fn$;

CREATE OR REPLACE FUNCTION public.partner_pending_orders(
  p_item_id bigint DEFAULT NULL,
  p_cursor jsonb DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_company_id integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_company_id integer := public.partner_resolve_company(p_company_id);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
BEGIN
  RETURN (
    WITH page AS (
      SELECT w.id, w.item_id, s.part_no, w.item_name, w.customer_name, w.order_number,
             w.source, w.qty_pending, w.created_at
      FROM public.partner_waiting_lines w
      JOIN public.partner_shelf(v_company_id) s ON s.item_id = w.item_id
      WHERE (p_item_id IS NULL OR w.item_id = p_item_id)
        AND (p_cursor IS NULL
             OR (w.created_at, w.id) < ((p_cursor->>0)::timestamptz, (p_cursor->>1)::bigint))
      ORDER BY w.created_at DESC, w.id DESC
      LIMIT v_limit + 1
    ),
    numbered AS (SELECT page.*, row_number() OVER (ORDER BY created_at DESC, id DESC) AS rn FROM page)
    SELECT jsonb_build_object(
      'rows', coalesce(jsonb_agg(to_jsonb(numbered) - 'rn' ORDER BY rn) FILTER (WHERE rn <= v_limit), '[]'::jsonb),
      'next_cursor', CASE WHEN count(*) > v_limit THEN
        (SELECT jsonb_build_array(l.created_at, l.id::text) FROM numbered l WHERE l.rn = v_limit)
      END
    )
    FROM numbered
  );
END;
$fn$;

REVOKE ALL ON FUNCTION
  public.partner_stock_summary(integer),
  public.partner_brand_stock(text, text, text, jsonb, integer, integer),
  public.partner_part(bigint, integer),
  public.partner_pending_orders(bigint, jsonb, integer, integer)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.partner_stock_summary(integer),
  public.partner_brand_stock(text, text, text, jsonb, integer, integer),
  public.partner_part(bigint, integer),
  public.partner_pending_orders(bigint, jsonb, integer, integer)
TO authenticated, company_rep;

-- 7) First fill and schedules (UTC). Stock check: 08:30 to 23:29 IST, every minute.
SELECT public.refresh_partner_item_sales_90d();
SELECT cron.schedule('partner-stock-sync-heartbeat', '* 3-17 * * *',
                     $job$SELECT public.partner_record_stock_sync();$job$);
SELECT cron.schedule('partner-item-sales-90d', '50 20 * * *',
                     $job$SELECT public.refresh_partner_item_sales_90d();$job$);
```

## Appendix B. Verify script

`supabase/scripts/verify_partner_stock_home.sql`

```sql
-- Run after the migration, as postgres. Everything happens in one transaction
-- that is rolled back. Any failed check raises and stops the script.
BEGIN;

-- A. Structure and grants
DO $chk$
DECLARE
  v_bad text;
BEGIN
  SELECT string_agg(c.relname || ':' || a.privilege_type, ', ') INTO v_bad
  FROM pg_class c, aclexplode(c.relacl) a
  WHERE c.relnamespace = 'public'::regnamespace AND a.grantee = 'company_rep'::regrole;
  ASSERT v_bad IS NULL, 'company_rep has table level grants: ' || v_bad;

  SELECT string_agg(p.proname, ', ' ORDER BY p.proname) INTO v_bad
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND has_function_privilege('company_rep', p.oid, 'EXECUTE')
    AND p.proname NOT IN ('current_user_id', 'partner_stock_summary', 'partner_brand_stock',
                          'partner_part', 'partner_pending_orders');
  ASSERT v_bad IS NULL, 'company_rep can execute: ' || v_bad;

  SELECT string_agg(p.proname, ', ') INTO v_bad
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND p.proname IN ('partner_shelf', 'partner_resolve_company', 'partner_record_stock_sync',
                      'refresh_partner_item_sales_90d', 'sync_partner_auth_role')
    AND has_function_privilege('authenticated', p.oid, 'EXECUTE');
  ASSERT v_bad IS NULL, 'authenticated can execute internal: ' || v_bad;

  ASSERT NOT has_table_privilege('authenticated', 'public.partner_waiting_lines', 'SELECT'),
    'authenticated can read partner_waiting_lines';

  ASSERT (SELECT count(*) = 2 FROM cron.job
          WHERE jobname IN ('partner-stock-sync-heartbeat', 'partner-item-sales-90d')),
    'cron jobs missing';
  ASSERT (SELECT sales_refreshed_at IS NOT NULL FROM public.partner_sync_state), 'sales summary not filled';
  ASSERT EXISTS (SELECT 1 FROM public.partner_companies WHERE brand_keys = ARRAY['KSPG']), 'KSPG missing';
END
$chk$;

-- B. BUSY tables untouched. Run this same SELECT before the migration and compare;
--    all numbers must be identical.
SELECT c.oid::regclass AS busy_table,
       (SELECT count(*) FROM pg_trigger t WHERE t.tgrelid = c.oid) AS triggers,
       (SELECT count(*) FROM pg_index i WHERE i.indrelid = c.oid) AS indexes,
       (SELECT count(*) FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) AS columns
FROM pg_class c
WHERE c.relnamespace = 'public'::regnamespace
  AND c.relname IN ('sales', 'ledger', 'customersos', 'stock_mrpnwise', 'stock_locationwise', 'items')
ORDER BY 1;

-- C. Counts per company. Expect, near Dec 30, 2026 values:
--    TAFE all 2273 low 117 out 658 negative 48; KSPG all 645 low 35 out 248 negative 16.
SELECT c.display_name, count(*) AS all_parts,
       count(*) FILTER (WHERE s.status = 'low') AS low,
       count(*) FILTER (WHERE s.status = 'out') AS out_of_stock,
       count(*) FILTER (WHERE s.total_qty < 0) AS negative,
       sum(s.pending_lines) AS waiting_lines
FROM public.partner_companies c, LATERAL public.partner_shelf(c.id) s
GROUP BY 1 ORDER BY 1;

-- D. Isolation, as a real rep session for TAFE.
INSERT INTO auth.users (id, email) VALUES ('00000000-0000-0000-0000-0000000000aa', 'verify-rep@paspl.local');
WITH u AS (
  INSERT INTO public.users (full_name, role, stock_location_code, is_active, auth_id)
  VALUES ('Verify Rep', 'partner', 'main_store', true, '00000000-0000-0000-0000-0000000000aa')
  RETURNING id
)
INSERT INTO public.partner_company_users (user_id, partner_company_id)
SELECT u.id, c.id FROM u, public.partner_companies c WHERE c.display_name = 'TAFE';

DO $chk$
BEGIN
  ASSERT (SELECT role = 'company_rep' FROM auth.users WHERE id = '00000000-0000-0000-0000-0000000000aa'),
    'trigger did not set the auth role';
END
$chk$;

GRANT company_rep TO postgres WITH SET TRUE, INHERIT FALSE;
SELECT set_config('request.jwt.claims',
  '{"sub":"00000000-0000-0000-0000-0000000000aa","role":"company_rep"}', true);
SELECT set_config('verify.kspg', (SELECT id::text FROM public.partner_companies WHERE display_name = 'KSPG'), true);
SET LOCAL ROLE company_rep;

DO $chk$
DECLARE
  t text;
  r jsonb;
BEGIN
  FOREACH t IN ARRAY ARRAY['items', 'stock_locationwise', 'sales', 'pending_items', 'orders', 'customers',
                           'partner_companies', 'partner_company_users', 'partner_item_sales_90d'] LOOP
    BEGIN
      EXECUTE format('SELECT 1 FROM public.%I LIMIT 1', t);
      RAISE EXCEPTION 'rep can read %', t;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
  END LOOP;
  ASSERT (SELECT count(*) = 1 FROM public.users), 'rep can see other users';

  -- Asking for another company must still return the linked one.
  r := public.partner_stock_summary(current_setting('verify.kspg')::integer);
  ASSERT r->>'company_name' = 'TAFE', 'rep escaped to ' || (r->>'company_name');
  ASSERT (r->'buckets'->>'all')::integer > 0, 'rep sees no parts';
END
$chk$;

RESET ROLE;
DELETE FROM public.partner_company_users
WHERE user_id = (SELECT id FROM public.users WHERE auth_id = '00000000-0000-0000-0000-0000000000aa');
SET LOCAL ROLE company_rep;
DO $chk$
BEGIN
  PERFORM public.partner_stock_summary();
  RAISE EXCEPTION 'unlinked rep got data';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'no_company_linked' THEN RAISE; END IF;
END
$chk$;
RESET ROLE;

ROLLBACK;
SELECT 'verify_partner_stock_home: all checks passed' AS result;
```

## Appendix C. Rollback script

`supabase/scripts/rollback_partner_stock_home.sql`

```sql
-- Order matters: stop access first, then remove objects. BUSY tables are not involved.
-- Deliberately kept: role company_rep, the users grant/policy, the auth role trigger and
-- 'partner' in users_role_check. Resetting a rep's auth role to "authenticated" would hand
-- that login the staff grants, so reps are deactivated instead.
BEGIN;
UPDATE public.users SET is_active = false WHERE role = 'partner';

SELECT cron.unschedule(jobname) FROM cron.job
WHERE jobname IN ('partner-stock-sync-heartbeat', 'partner-item-sales-90d');

DROP FUNCTION IF EXISTS public.partner_pending_orders(bigint, jsonb, integer, integer);
DROP FUNCTION IF EXISTS public.partner_part(bigint, integer);
DROP FUNCTION IF EXISTS public.partner_brand_stock(text, text, text, jsonb, integer, integer);
DROP FUNCTION IF EXISTS public.partner_stock_summary(integer);
DROP FUNCTION IF EXISTS public.partner_shelf(integer);
DROP FUNCTION IF EXISTS public.partner_resolve_company(integer);
DROP FUNCTION IF EXISTS public.partner_search_key(text);
DROP VIEW IF EXISTS public.partner_waiting_lines;
DROP FUNCTION IF EXISTS public.refresh_partner_item_sales_90d();
DROP FUNCTION IF EXISTS public.partner_record_stock_sync();
DROP FUNCTION IF EXISTS public.admin_create_partner_user(text, integer);
DROP TABLE IF EXISTS public.partner_item_sales_90d;
DROP TABLE IF EXISTS public.partner_sync_state;
COMMIT;
-- Kept as data: partner_company_users, partner_companies.low_threshold_qty, the KSPG row.
```
