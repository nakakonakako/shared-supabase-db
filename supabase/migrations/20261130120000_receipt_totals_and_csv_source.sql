-- receipt-manager: per-receipt "count in totals" choice and CSV import names.
-- Both columns are nullable with no default and no backfill, so adding them
-- only changes metadata and leaves existing rows and the running app as is.
begin;

set local lock_timeout = '5s';
set local statement_timeout = '15s';

-- NULL: automatic. A receipt counts in spending totals unless it was paid
-- cashless, because cashless spending is imported from statement CSVs.
-- true/false: the user's explicit choice, kept even if payment_method changes.
alter table public.receipts
  add column include_in_totals boolean;

comment on column public.receipts.include_in_totals is
  'NULL = automatic (counted unless payment_method = ''cashless''); true/false = explicit user choice';

-- Name of the statement a CSV row was imported from (the extraction rule name,
-- or a name entered at import). It is a copy, not a reference, so renaming or
-- deleting a rule does not change past rows. NULL = imported before naming.
alter table public.csv_transactions
  add column source_name text,
  add constraint csv_transactions_source_name_shape check (
    source_name is null
    or (pg_catalog.char_length(source_name) between 1 and 50
      and source_name = pg_catalog.btrim(source_name))
  );

comment on column public.csv_transactions.source_name is
  'Statement name at import time (1-50 chars, trimmed); NULL = imported before names were recorded';

notify pgrst, 'reload schema';

commit;
