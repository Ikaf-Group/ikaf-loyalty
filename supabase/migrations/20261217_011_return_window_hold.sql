-- Earned points become spendable only after the return window (companies.hold_days, default 14,
-- counted from the invoice date). Welcome points follow the customer's first confirmed invoice.
-- private.release_date(ledger row) gives the unlock day; private.balance() now returns
-- (available, pending, confirmed_total, held, next_release); get_my_wallet() exposes held,
-- next_release, hold_days and each history row's release_date. Applied as "return_window_hold".
alter table public.companies add column if not exists hold_days integer not null default 14 check (hold_days between 0 and 60);
update public.companies set hold_days = 0 where code = 'TEST';
