-- receipt-manager: per-row "count in spending totals" choice for receipts and
-- card statement rows. Both columns are nullable with no default and no
-- backfill, so adding them only changes metadata and leaves existing rows and
-- the running app as is.
begin;

set local lock_timeout = '5s';
set local statement_timeout = '15s';

-- NULL: automatic. The app decides (card receipts and statement rows contain
-- the same purchases, so it counts only the larger monthly sum of the two).
-- true: always counted on its own. false: never counted.
-- The app sets a receipt back to NULL when its payment method changes.
alter table public.receipts
  add column include_in_totals boolean;

comment on column public.receipts.include_in_totals is
  'NULL = automatic; true = always counted in spending totals; false = never counted';

alter table public.csv_transactions
  add column include_in_totals boolean;

comment on column public.csv_transactions.include_in_totals is
  'NULL = automatic; true = always counted in spending totals; false = never counted (e.g. an e-money top-up)';

notify pgrst, 'reload schema';

commit;
