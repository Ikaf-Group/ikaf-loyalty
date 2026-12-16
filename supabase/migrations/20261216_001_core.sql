-- ============================================================
-- ikaf-loyalty : core schema (companies, branches, staff, customers,
-- invoices, points ledger, redemptions, audit log)
-- Rule: no client can write tables directly. All writes go through
-- SECURITY DEFINER functions that check the caller's role.
-- ============================================================

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

-- ---------- enums ----------
create type public.staff_role as enum ('cashier','branch_manager','auditor','company_admin','super_admin');
create type public.invoice_status as enum ('pending','confirmed','rejected','reversed');
create type public.ledger_type as enum ('earn','redeem','reverse','expire','adjust');
create type public.ledger_status as enum ('pending','confirmed','void');
create type public.redemption_status as enum ('issued','used','expired','cancelled');

-- ---------- companies & branches ----------
create table public.companies (
  id           uuid primary key default gen_random_uuid(),
  code         text not null unique,              -- ADLAST, IKAF, ...
  name         text not null,
  active       boolean not null default false,    -- turned on per company
  sar_per_point        numeric(10,2) not null default 10,   -- 10 SAR spent = 1 point
  points_per_sar       numeric(10,2) not null default 10,   -- 10 points = 1 SAR discount
  min_redeem_points    integer not null default 100,
  expiry_months        integer not null default 12,         -- from last purchase
  redeem_code_minutes  integer not null default 2,
  created_at   timestamptz not null default now()
);

create table public.branches (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid not null references public.companies(id),
  code        text not null,
  name        text not null,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  unique (company_id, code)
);

-- ---------- staff (linked to auth users) ----------
create table public.staff (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  company_id  uuid references public.companies(id),     -- null only for super_admin
  branch_id   uuid references public.branches(id),      -- required for cashier / branch_manager
  role        public.staff_role not null,
  full_name   text not null,
  phone       text,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  check (role = 'super_admin' or company_id is not null),
  check (role not in ('cashier','branch_manager') or branch_id is not null)
);

-- phones that may not collect points (employees, relatives, flagged numbers)
create table public.blocked_phones (
  company_id  uuid not null references public.companies(id),
  phone       text not null,
  reason      text not null,
  created_by  uuid references auth.users(id),
  created_at  timestamptz not null default now(),
  primary key (company_id, phone)
);

-- ---------- customers ----------
create table public.customers (
  id          uuid primary key default gen_random_uuid(),
  phone       text not null unique,                 -- normalized 9665XXXXXXXX
  user_id     uuid unique references auth.users(id) on delete set null,
  full_name   text,
  phone_verified boolean not null default false,    -- true once SMS verification is on
  created_at  timestamptz not null default now()
);

-- ---------- invoices (one row per receipt that earned points) ----------
create table public.invoices (
  id            uuid primary key default gen_random_uuid(),
  company_id    uuid not null references public.companies(id),
  branch_id     uuid not null references public.branches(id),
  pos_no        text not null,
  invoice_no    text not null,
  invoice_date  date not null,
  amount        numeric(12,2) not null check (amount > 0),   -- net after VAT, as entered
  customer_id   uuid not null references public.customers(id),
  cashier_id    uuid not null references auth.users(id),
  status        public.invoice_status not null default 'pending',
  matched_amount numeric(12,2),                               -- from the sales report
  status_reason text,
  created_at    timestamptz not null default now(),
  reviewed_at   timestamptz,
  unique (company_id, branch_id, pos_no, invoice_no)
);
create index on public.invoices (company_id, status);
create index on public.invoices (customer_id);

-- ---------- redemptions ----------
create table public.redemptions (
  id            uuid primary key default gen_random_uuid(),
  company_id    uuid not null references public.companies(id),
  customer_id   uuid not null references public.customers(id),
  code          text not null unique,
  points        integer not null check (points > 0),
  value_sar     numeric(12,2) not null,
  status        public.redemption_status not null default 'issued',
  expires_at    timestamptz not null,
  used_by       uuid references auth.users(id),
  used_at       timestamptz,
  branch_id     uuid references public.branches(id),
  invoice_total numeric(12,2),
  discount_pct  numeric(7,4),
  matched       boolean,               -- set by nightly reconciliation
  created_at    timestamptz not null default now()
);
create index on public.redemptions (customer_id, status);

-- ---------- points ledger (append-only) ----------
create table public.points_ledger (
  id            bigint generated always as identity primary key,
  company_id    uuid not null references public.companies(id),
  customer_id   uuid not null references public.customers(id),
  type          public.ledger_type not null,
  points        integer not null,      -- + for earn/adjust up, - for redeem/expire/reverse
  status        public.ledger_status not null,
  invoice_id    uuid references public.invoices(id),
  redemption_id uuid references public.redemptions(id),
  note          text,
  created_by    uuid references auth.users(id),
  created_at    timestamptz not null default now()
);
create index on public.points_ledger (customer_id, company_id);

-- ---------- audit log (append-only) ----------
create table public.audit_log (
  id         bigint generated always as identity primary key,
  actor      uuid,
  action     text not null,
  company_id uuid,
  entity     text,
  entity_id  text,
  data       jsonb,
  at         timestamptz not null default now()
);
create index on public.audit_log (company_id, at desc);

-- append-only protection: nobody (even definer functions) may delete ledger / audit rows,
-- and ledger rows may only change status (pending -> confirmed/void).
create or replace function private.block_delete() returns trigger language plpgsql as $$
begin raise exception 'هذا السجل لا يمكن حذفه'; end $$;

create or replace function private.ledger_guard() returns trigger language plpgsql as $$
begin
  if new.points <> old.points or new.type <> old.type or new.customer_id <> old.customer_id
     or new.company_id <> old.company_id or old.status <> 'pending' then
    raise exception 'سجل النقاط لا يمكن تعديله';
  end if;
  return new;
end $$;

create trigger ledger_no_delete before delete on public.points_ledger for each row execute function private.block_delete();
create trigger ledger_guard before update on public.points_ledger for each row execute function private.ledger_guard();
create trigger audit_no_delete before delete on public.audit_log for each row execute function private.block_delete();
create trigger audit_no_update before update on public.audit_log for each row execute function private.block_delete();

-- ---------- RLS on everything ----------
alter table public.companies     enable row level security;
alter table public.branches      enable row level security;
alter table public.staff         enable row level security;
alter table public.blocked_phones enable row level security;
alter table public.customers     enable row level security;
alter table public.invoices      enable row level security;
alter table public.redemptions   enable row level security;
alter table public.points_ledger enable row level security;
alter table public.audit_log     enable row level security;
