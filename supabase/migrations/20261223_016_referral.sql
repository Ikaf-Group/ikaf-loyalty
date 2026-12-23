-- 016: referral programme ("ادعُ زملاءك")
-- The referrer earns a % of each referred customer's first N confirmed invoices as SAR store credit.
-- Credit follows the same hold window as points, big rewards wait for admin approval,
-- returns take the credit back, and credit is spent with the same one-time code at the cashier.

-- ---------- settings ----------
alter table public.companies
  add column if not exists ref_enabled boolean not null default true,
  add column if not exists ref_rate numeric(5,2) not null default 5,
  add column if not exists ref_invoices integer not null default 3,
  add column if not exists ref_tier_amount numeric(12,2) not null default 20000,
  add column if not exists ref_tier_rate numeric(5,2) not null default 7,
  add column if not exists ref_approval_over numeric(10,2) not null default 200,
  add column if not exists ref_apply_days integer not null default 7;

-- ---------- tables ----------
create table if not exists public.referral_codes (
  company_id uuid not null references public.companies(id),
  customer_id uuid not null references public.customers(id),
  code text not null unique,
  created_at timestamptz not null default now(),
  primary key (company_id, customer_id)
);

create table if not exists public.referrals (
  company_id uuid not null references public.companies(id),
  referred_id uuid not null references public.customers(id),
  referrer_id uuid not null references public.customers(id),
  code text not null,
  created_at timestamptz not null default now(),
  primary key (company_id, referred_id),
  check (referred_id <> referrer_id)
);
create index if not exists referrals_referrer_idx on public.referrals (company_id, referrer_id);

create table if not exists public.referral_credits (
  id bigint generated always as identity primary key,
  company_id uuid not null references public.companies(id),
  referrer_id uuid not null references public.customers(id),
  referred_id uuid references public.customers(id),
  invoice_id uuid references public.invoices(id),
  redemption_id uuid references public.redemptions(id),
  kind text not null check (kind in ('earn', 'reverse', 'spend', 'adjust')),
  seq integer,
  base numeric(12,2),
  rate numeric(5,2),
  amount numeric(12,2) not null,
  status text not null check (status in ('pending', 'awaiting_approval', 'confirmed', 'rejected', 'void')),
  note text,
  decided_by uuid,
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists referral_credits_one_earn on public.referral_credits (invoice_id) where kind = 'earn';
create index if not exists referral_credits_referrer_idx on public.referral_credits (company_id, referrer_id);
create index if not exists referral_credits_redemption_idx on public.referral_credits (redemption_id) where redemption_id is not null;

alter table public.referral_codes enable row level security;
alter table public.referrals enable row level security;
alter table public.referral_credits enable row level security;
-- no policies: reached only through the functions below

drop trigger if exists referral_credits_no_delete on public.referral_credits;
create trigger referral_credits_no_delete before delete on public.referral_credits
  for each row execute function private.block_delete();

-- credit codes reuse the redemptions table
alter table public.redemptions add column if not exists kind text not null default 'points';
alter table public.redemptions drop constraint if exists redemptions_points_check;
alter table public.redemptions add constraint redemptions_points_check check (points > 0 or kind = 'credit');

-- ---------- helpers ----------
create or replace function private.credit_release(p_row public.referral_credits)
returns date language sql stable security definer set search_path = '' as $$
  select case when p_row.kind in ('earn', 'reverse') and p_row.invoice_id is not null then
    (select i.invoice_date + c.hold_days from public.invoices i join public.companies c on c.id = i.company_id where i.id = p_row.invoice_id)
  else null end
$$;

create or replace function private.credit_balance(p_customer uuid, p_company uuid)
returns table(available numeric, held numeric, next_release date, awaiting numeric)
language sql stable security definer set search_path = '' as $$
  with l as (
    select x.amount, x.status, x.kind, private.credit_release(x) as rel
      from public.referral_credits x where x.referrer_id = p_customer and x.company_id = p_company
  ), today as (select (now() at time zone 'Asia/Riyadh')::date as d)
  select
    greatest(coalesce(sum(amount) filter (where (status = 'confirmed' and (rel is null or rel <= (select d from today)))
                                            or (status = 'pending' and amount < 0)), 0), 0)::numeric(12,2),
    greatest(coalesce(sum(amount) filter (where status = 'confirmed' and rel > (select d from today)), 0), 0)::numeric(12,2),
    min(rel) filter (where status = 'confirmed' and kind = 'earn' and rel > (select d from today)),
    coalesce(sum(amount) filter (where status = 'awaiting_approval'), 0)::numeric(12,2)
  from l
$$;

create or replace function private.new_ref_code(p_company uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare pfx text; c text; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; i int; tries int := 0;
begin
  select left(upper(regexp_replace(code, '[^A-Za-z]', '', 'g')), 3) into pfx from public.companies where id = p_company;
  if coalesce(pfx, '') = '' then pfx := 'REF'; end if;
  loop
    c := pfx || '-';
    for i in 1..4 loop c := c || substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1); end loop;
    tries := tries + 1;
    exit when not exists (select 1 from public.referral_codes where code = c) or tries > 20;
  end loop;
  return c;
end $$;

create or replace function private.mask_name(p text)
returns text language sql immutable set search_path = '' as $$
  select case when coalesce(trim(p), '') = '' then '—'
    else split_part(trim(p), ' ', 1) || coalesce(' ' || nullif(left(split_part(trim(p), ' ', 2), 1), '') || '.', '') end
$$;

create or replace function private.is_blocked_phone(p_company uuid, p_customer uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.blocked_phones b join public.customers c on c.phone = b.phone
                  where b.company_id = p_company and c.id = p_customer)
      or exists (select 1 from public.staff s join public.customers c on right(regexp_replace(s.phone, '\D', '', 'g'), 9) = right(c.phone, 9)
                  where s.company_id = p_company and c.id = p_customer and s.phone is not null)
$$;

-- ---------- earn on confirmed invoice ----------
create or replace function private.referral_earn(p_invoice uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices; co public.companies; rf public.referrals; n int; cum numeric; v_rate numeric; v_base numeric; v_amt numeric; v_status text; v_id bigint;
begin
  select * into i from public.invoices where id = p_invoice;
  if i.id is null or i.status <> 'confirmed' or i.customer_id is null then return; end if;
  select * into co from public.companies where id = i.company_id;
  if not co.ref_enabled then return; end if;
  select * into rf from public.referrals where company_id = i.company_id and referred_id = i.customer_id;
  if rf.referrer_id is null or i.created_at < rf.created_at then return; end if;
  if exists (select 1 from public.referral_credits where invoice_id = i.id and kind = 'earn') then return; end if;
  if private.is_blocked_phone(co.id, rf.referrer_id) then return; end if;

  select count(*) into n from public.referral_credits
   where company_id = co.id and referred_id = i.customer_id and kind = 'earn' and status not in ('void', 'rejected');
  if n >= co.ref_invoices then return; end if;

  v_base := coalesce(i.matched_amount, i.amount);
  if v_base is null or v_base <= 0 then return; end if;

  select coalesce(sum(base), 0) into cum from public.referral_credits
   where company_id = co.id and referrer_id = rf.referrer_id and kind = 'earn' and status in ('confirmed', 'awaiting_approval');
  v_rate := case when cum >= co.ref_tier_amount then co.ref_tier_rate else co.ref_rate end;
  v_amt := round(v_base * v_rate / 100, 2);
  if v_amt <= 0 then return; end if;
  v_status := case when v_amt > co.ref_approval_over then 'awaiting_approval' else 'confirmed' end;

  insert into public.referral_credits (company_id, referrer_id, referred_id, invoice_id, kind, seq, base, rate, amount, status, note)
  values (co.id, rf.referrer_id, i.customer_id, i.id, 'earn', n + 1, v_base, v_rate, v_amt, v_status, 'إحالة · فاتورة ' || i.invoice_no)
  returning id into v_id;

  perform private.audit('referral_earned', co.id, 'referral_credit', v_id::text,
    jsonb_build_object('invoice', i.invoice_no, 'base', v_base, 'rate', v_rate, 'amount', v_amt, 'status', v_status));
end $$;

create or replace function private.referral_invoice_trg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'confirmed' and old.status is distinct from 'confirmed' then
    perform private.referral_earn(new.id);
  elsif new.status in ('rejected', 'reversed') and old.status is distinct from new.status then
    update public.referral_credits set status = 'void', note = coalesce(note, '') || ' · الفاتورة اتلغت'
     where invoice_id = new.id and kind = 'earn' and status in ('confirmed', 'awaiting_approval');
  end if;
  return null;
end $$;

drop trigger if exists referral_on_invoice on public.invoices;
create trigger referral_on_invoice after update of status on public.invoices
  for each row execute function private.referral_invoice_trg();

-- ---------- returns take the credit back ----------
create or replace function private.referral_on_return(p_invoice uuid, p_amount numeric)
returns void language plpgsql security definer set search_path = '' as $$
declare e public.referral_credits; back numeric; already numeric; v_amt numeric;
begin
  select * into e from public.referral_credits where invoice_id = p_invoice and kind = 'earn' for update;
  if e.id is null or e.status not in ('confirmed', 'awaiting_approval') or coalesce(p_amount, 0) <= 0 then return; end if;
  v_amt := round(p_amount * e.rate / 100, 2);
  if e.status = 'awaiting_approval' then
    update public.referral_credits set base = greatest(base - p_amount, 0), amount = greatest(amount - v_amt, 0),
           note = coalesce(note, '') || ' · مرتجع ' || p_amount
     where id = e.id;
    return;
  end if;
  select coalesce(-sum(amount), 0) into already from public.referral_credits
   where invoice_id = p_invoice and kind = 'reverse' and status = 'confirmed';
  back := least(v_amt, greatest(e.amount - already, 0));
  if back > 0 then
    insert into public.referral_credits (company_id, referrer_id, referred_id, invoice_id, kind, rate, base, amount, status, note)
    values (e.company_id, e.referrer_id, e.referred_id, p_invoice, 'reverse', e.rate, p_amount, -back, 'confirmed', 'مرتجع على فاتورة زميل');
  end if;
end $$;

-- same body as before, plus the referral hook at the end
create or replace function private.apply_return(p_invoice uuid, p_amount numeric, p_ret uuid, p_note text)
returns integer language plpgsql security definer set search_path = '' as $$
declare i public.invoices; co public.companies; base numeric; pts int; given int; taken int;
begin
  select * into i from public.invoices where id = p_invoice for update;
  select * into co from public.companies where id = i.company_id;
  if i.status in ('rejected', 'reversed') then return 0; end if;
  base := coalesce(i.matched_amount, i.amount);
  pts := floor(p_amount / co.sar_per_point)::int;
  select coalesce(sum(points), 0) into given from public.points_ledger
   where invoice_id = i.id and type = 'earn' and status <> 'void';
  select coalesce(-sum(points), 0) into taken from public.points_ledger
   where invoice_id = i.id and type = 'reverse' and status <> 'void';
  if base is not null then given := greatest(given, floor(base / co.sar_per_point)::int); end if;
  if base is not null or given > 0 then pts := least(pts, greatest(given - taken, 0)); end if;
  if pts > 0 then
    insert into public.points_ledger (company_id, customer_id, type, points, status, invoice_id, note)
    values (i.company_id, i.customer_id, 'reverse', -pts, 'confirmed', i.id, p_note);
  end if;
  update public.returns set points = pts where id = p_ret;
  perform private.referral_on_return(p_invoice, p_amount);
  return pts;
end $$;

-- ---------- credit codes follow the redemption's status ----------
create or replace function private.referral_redemption_trg()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.kind = 'credit' and new.status is distinct from old.status then
    if new.status = 'used' then
      update public.referral_credits set status = 'confirmed' where redemption_id = new.id and status = 'pending';
    elsif new.status in ('cancelled', 'expired') then
      update public.referral_credits set status = 'void' where redemption_id = new.id and status = 'pending';
    end if;
  end if;
  return null;
end $$;

drop trigger if exists referral_on_redemption on public.redemptions;
create trigger referral_on_redemption after update of status on public.redemptions
  for each row execute function private.referral_redemption_trg();

-- ---------- customer ----------
create or replace function public.customer_referral(p_company_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; co public.companies; v_code text; b record; cum numeric; rf public.referrals; v_ref_name text;
        can_apply boolean; first_inv boolean;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  select * into co from public.companies where code = upper(trim(p_company_code)) and active;
  if co.id is null then raise exception 'الشركة غير موجودة' using errcode = 'P0001'; end if;
  perform private.expire_stale_codes(cust.id);

  if co.ref_enabled and not private.is_blocked_phone(co.id, cust.id) then
    select code into v_code from public.referral_codes where company_id = co.id and customer_id = cust.id;
    if v_code is null then
      v_code := private.new_ref_code(co.id);
      insert into public.referral_codes (company_id, customer_id, code) values (co.id, cust.id, v_code)
      on conflict (company_id, customer_id) do nothing;
      select code into v_code from public.referral_codes where company_id = co.id and customer_id = cust.id;
    end if;
  end if;

  select * into b from private.credit_balance(cust.id, co.id);
  select coalesce(sum(base), 0) into cum from public.referral_credits
   where company_id = co.id and referrer_id = cust.id and kind = 'earn' and status in ('confirmed', 'awaiting_approval');
  select * into rf from public.referrals where company_id = co.id and referred_id = cust.id;
  if rf.referrer_id is not null then select full_name into v_ref_name from public.customers where id = rf.referrer_id; end if;
  first_inv := not exists (select 1 from public.invoices where company_id = co.id and customer_id = cust.id);
  can_apply := co.ref_enabled and rf.referrer_id is null and first_inv
               and cust.created_at > now() - make_interval(days => co.ref_apply_days);

  return jsonb_build_object(
    'enabled', co.ref_enabled, 'code', v_code,
    'rate', co.ref_rate, 'invoices', co.ref_invoices, 'tier_amount', co.ref_tier_amount, 'tier_rate', co.ref_tier_rate,
    'current_rate', case when cum >= co.ref_tier_amount then co.ref_tier_rate else co.ref_rate end,
    'tier_progress', cum,
    'available', b.available, 'held', b.held, 'next_release', b.next_release, 'awaiting', b.awaiting,
    'referred_by', case when v_ref_name is null then null else private.mask_name(v_ref_name) end, 'can_apply', can_apply,
    'friends', coalesce((select jsonb_agg(f order by f.created_at desc) from (
        select r.created_at, private.mask_name(c.full_name) as name,
               (select count(*) from public.referral_credits x where x.referred_id = r.referred_id and x.company_id = co.id
                   and x.kind = 'earn' and x.status not in ('void', 'rejected')) as used,
               (select coalesce(sum(x.amount), 0) from public.referral_credits x where x.referred_id = r.referred_id and x.company_id = co.id
                   and x.referrer_id = cust.id and x.kind in ('earn', 'reverse') and x.status = 'confirmed') as earned,
               (select coalesce(sum(x.amount), 0) from public.referral_credits x where x.referred_id = r.referred_id and x.company_id = co.id
                   and x.referrer_id = cust.id and x.kind in ('earn', 'reverse') and x.status = 'confirmed'
                   and private.credit_release(x) > (now() at time zone 'Asia/Riyadh')::date) as held,
               (select min(private.credit_release(x)) from public.referral_credits x where x.referred_id = r.referred_id and x.company_id = co.id
                   and x.kind = 'earn' and x.status = 'confirmed' and private.credit_release(x) > (now() at time zone 'Asia/Riyadh')::date) as release_date,
               exists (select 1 from public.referral_credits x where x.referred_id = r.referred_id and x.company_id = co.id
                   and x.kind = 'earn' and x.status = 'awaiting_approval') as awaiting
          from public.referrals r join public.customers c on c.id = r.referred_id
         where r.company_id = co.id and r.referrer_id = cust.id
         order by r.created_at desc limit 100) f), '[]'::jsonb));
end $$;

create or replace function public.customer_apply_referral(p_company_code text, p_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; co public.companies; rc public.referral_codes; v_name text;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  select * into co from public.companies where code = upper(trim(p_company_code)) and active;
  if co.id is null or not co.ref_enabled then raise exception 'برنامج الدعوة مش متاح دلوقتي' using errcode = 'P0001'; end if;
  select * into rc from public.referral_codes where code = upper(trim(p_code)) and company_id = co.id;
  if rc.code is null then raise exception 'كود الدعوة غير صحيح' using errcode = 'P0001'; end if;
  if rc.customer_id = cust.id then raise exception 'مينفعش تستخدم كودك انت' using errcode = 'P0001'; end if;
  if exists (select 1 from public.referrals where company_id = co.id and referred_id = cust.id) then
    raise exception 'حسابك مسجل عليه كود دعوة قبل كده' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.invoices where company_id = co.id and customer_id = cust.id) then
    raise exception 'كود الدعوة بيتكتب قبل أول فاتورة بس' using errcode = 'P0001';
  end if;
  if cust.created_at < now() - make_interval(days => co.ref_apply_days) then
    raise exception 'كود الدعوة بيتكتب خلال % أيام من التسجيل بس', co.ref_apply_days using errcode = 'P0001';
  end if;
  if exists (select 1 from public.referrals where company_id = co.id and referred_id = rc.customer_id and referrer_id = cust.id) then
    raise exception 'مينفعش تتبادلوا الدعوة' using errcode = 'P0001';
  end if;
  if private.is_blocked_phone(co.id, cust.id) or private.is_blocked_phone(co.id, rc.customer_id) then
    raise exception 'الرقم ده مش مسموح له في برنامج الدعوة' using errcode = 'P0001';
  end if;

  insert into public.referrals (company_id, referred_id, referrer_id, code) values (co.id, cust.id, rc.customer_id, rc.code);
  select full_name into v_name from public.customers where id = rc.customer_id;
  perform private.audit('referral_applied', co.id, 'customer', cust.id::text, jsonb_build_object('code', rc.code));
  return jsonb_build_object('ok', true, 'referred_by', private.mask_name(v_name));
end $$;

-- anyone (even before sign-in) can see whose invitation a code is, masked
create or replace function public.referral_code_info(p_code text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('valid', true, 'company', co.code, 'name', private.mask_name(c.full_name))
    from public.referral_codes rc join public.customers c on c.id = rc.customer_id join public.companies co on co.id = rc.company_id
   where rc.code = upper(trim(p_code)) and co.active and co.ref_enabled
$$;

create or replace function public.customer_create_credit_redemption(p_company_code text, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust uuid; co public.companies; b record; r public.redemptions; v_code text; tries int := 0; v_amt numeric := round(p_amount, 2);
begin
  cust := private.my_customer_id();
  if cust is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  select * into co from public.companies where code = upper(trim(p_company_code)) and active;
  if co.id is null then raise exception 'الشركة غير موجودة' using errcode = 'P0001'; end if;
  perform private.assert_not_frozen(cust, co.id);
  perform private.expire_stale_codes(cust);
  for r in select * from public.redemptions where customer_id = cust and company_id = co.id and status = 'issued' for update loop
    update public.redemptions set status = 'cancelled' where id = r.id;
    update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
  end loop;

  if v_amt is null or v_amt < 1 then raise exception 'اكتب المبلغ اللي عاوز تستخدمه' using errcode = 'P0001'; end if;
  select * into b from private.credit_balance(cust, co.id);
  if v_amt > b.available then raise exception 'رصيدك المتاح % ريال بس', b.available using errcode = 'P0001'; end if;

  loop
    v_code := private.new_code(); tries := tries + 1;
    exit when not exists (select 1 from public.redemptions where code = v_code) or tries > 10;
  end loop;

  insert into public.redemptions (company_id, customer_id, code, points, value_sar, expires_at, kind)
  values (co.id, cust, v_code, 0, v_amt, now() + make_interval(mins => co.redeem_code_minutes), 'credit')
  returning * into r;
  insert into public.referral_credits (company_id, referrer_id, redemption_id, kind, amount, status, note)
  values (co.id, cust, r.id, 'spend', -v_amt, 'pending', 'استخدام رصيد ' || v_code);

  perform private.audit('credit_code_issued', co.id, 'redemption', r.id::text, jsonb_build_object('amount', v_amt));
  return jsonb_build_object('code', r.code, 'points', 0, 'value_sar', r.value_sar, 'expires_at', r.expires_at, 'kind', 'credit');
end $$;

-- wallet: active code now says whether it is points or credit
create or replace function public.get_my_wallet()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; res jsonb := '[]'::jsonb; co record; b record; cb record;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then return jsonb_build_object('linked', false); end if;
  perform private.expire_stale_codes(cust.id);

  for co in select * from public.companies where active order by (code = 'TEST'), name loop
    select * into b from private.balance(cust.id, co.id);
    select * into cb from private.credit_balance(cust.id, co.id);
    res := res || jsonb_build_object(
      'company', jsonb_build_object('code', co.code, 'name', co.name, 'name_en', coalesce(co.name_en, co.name),
                 'sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar,
                 'min_redeem_points', co.min_redeem_points, 'welcome_points', co.welcome_points, 'ref_enabled', co.ref_enabled),
      'available', b.available, 'pending', b.pending, 'held', b.held, 'next_release', b.next_release, 'hold_days', co.hold_days,
      'available_sar', round(b.available / co.points_per_sar, 2),
      'credit_available', cb.available,
      'rewards', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', w.name, 'name_en', coalesce(w.name_en, w.name), 'points', w.points)
                                            order by w.sort_order, w.points)
                             from public.rewards w where w.company_id = co.id and w.active), '[]'::jsonb),
      'active_code', (select jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at,
                                                'reward_name', r.reward_name, 'reward_name_en', r.reward_name_en, 'kind', r.kind)
                        from public.redemptions r where r.customer_id = cust.id and r.company_id = co.id
                         and r.status = 'issued' order by r.created_at desc limit 1),
      'history', coalesce((select jsonb_agg(h order by h.created_at desc) from (
                   select l.created_at, l.type, l.points, l.status, l.note, br.name as branch, br.code as branch_code,
                          coalesce(i.invoice_no, rr.code) as ref, rr.reward_name as gift,
                          rr.reward_name_en as gift_en, private.release_date(l) as release_date
                     from public.points_ledger l
                     left join public.invoices i on i.id = l.invoice_id
                     left join public.redemptions rr on rr.id = l.redemption_id
                     left join public.branches br on br.id = coalesce(i.branch_id, rr.branch_id)
                    where l.customer_id = cust.id and l.company_id = co.id
                    order by l.created_at desc limit 50) h), '[]'::jsonb));
  end loop;

  return jsonb_build_object('linked', true, 'phone', cust.phone, 'full_name', cust.full_name, 'companies', res);
end $$;

-- ---------- cashier ----------
create or replace function public.cashier_check_redemption(p_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.staff; r public.redemptions; ph text;
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  select * into r from public.redemptions where code = upper(trim(p_code)) and company_id = s.company_id;
  if r.id is null then raise exception 'الكود غير صحيح' using errcode = 'P0001'; end if;
  perform private.expire_stale_codes(r.customer_id);
  select * into r from public.redemptions where id = r.id;
  if r.status <> 'issued' then
    raise exception 'الكود ده %', case r.status when 'used' then 'اتستخدم قبل كده' when 'expired' then 'انتهت صلاحيته' else 'اتلغى' end
      using errcode = 'P0001';
  end if;
  select phone into ph from public.customers where id = r.customer_id;
  return jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'kind', r.kind,
    'expires_at', r.expires_at, 'phone_last3', right(ph, 3), 'reward_name', r.reward_name, 'gift_items', r.gift_items);
end $$;

-- tells the cashier, without names, that this phone was invited and which of the counted invoices this is
create or replace function public.cashier_referral_hint(p_phone text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.staff; co public.companies; c public.customers; n int;
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then return null; end if;
  select * into co from public.companies where id = s.company_id;
  if not co.ref_enabled then return null; end if;
  select * into c from public.customers where phone = private.normalize_phone(p_phone);
  if c.id is null or not exists (select 1 from public.referrals where company_id = co.id and referred_id = c.id) then return null; end if;
  select count(*) into n from public.referral_credits where company_id = co.id and referred_id = c.id and kind = 'earn' and status not in ('void', 'rejected');
  if n >= co.ref_invoices then return null; end if;
  return jsonb_build_object('referred', true, 'next', n + 1, 'of', co.ref_invoices);
end $$;

-- ---------- reviewer ----------
create or replace function public.review_referrals(p_company_code text, p_days integer default 60)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  select * into co from public.companies where code = upper(trim(p_company_code));
  if co.id is null or not private.can_review(co.id) then raise exception 'مش مسموح' using errcode = '42501'; end if;
  return jsonb_build_object(
    'rows', coalesce((select jsonb_agg(x order by x.created_at desc) from (
      select rc.id, rc.created_at, rc.kind, rc.seq, rc.base, rc.rate, rc.amount, rc.status, rc.note,
             i.invoice_no, i.invoice_date, b.name as branch, b.code as branch_code,
             private.mask_name(cr.full_name) as referrer, right(cr.phone, 4) as referrer_phone4,
             private.mask_name(cd.full_name) as referred, right(cd.phone, 4) as referred_phone4,
             private.credit_release(rc) as release_date
        from public.referral_credits rc
        left join public.invoices i on i.id = rc.invoice_id
        left join public.branches b on b.id = i.branch_id
        join public.customers cr on cr.id = rc.referrer_id
        left join public.customers cd on cd.id = rc.referred_id
       where rc.company_id = co.id and rc.kind in ('earn', 'reverse')
         and rc.created_at > now() - make_interval(days => greatest(coalesce(p_days, 60), 1))
       order by rc.created_at desc limit 500) x), '[]'::jsonb));
end $$;

-- ---------- admin ----------
create or replace function public.admin_referrals(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code);
begin
  return jsonb_build_object(
    'settings', jsonb_build_object('enabled', co.ref_enabled, 'rate', co.ref_rate, 'invoices', co.ref_invoices,
       'tier_amount', co.ref_tier_amount, 'tier_rate', co.ref_tier_rate, 'approval_over', co.ref_approval_over,
       'apply_days', co.ref_apply_days, 'hold_days', co.hold_days),
    'kpi', jsonb_build_object(
       'referred_customers', (select count(*) from public.referrals where company_id = co.id),
       'buying_customers', (select count(distinct referred_id) from public.referral_credits where company_id = co.id and kind = 'earn' and status = 'confirmed'),
       'sales', (select coalesce(sum(base), 0) from public.referral_credits where company_id = co.id and kind = 'earn' and status = 'confirmed'),
       'earned', (select coalesce(sum(amount), 0) from public.referral_credits where company_id = co.id and kind in ('earn', 'reverse', 'adjust') and status = 'confirmed'),
       'spent', (select coalesce(-sum(amount), 0) from public.referral_credits where company_id = co.id and kind = 'spend' and status = 'confirmed'),
       'awaiting', (select count(*) from public.referral_credits where company_id = co.id and status = 'awaiting_approval')),
    'top', coalesce((select jsonb_agg(t order by t.sales desc) from (
       select c.full_name as name, c.phone,
              (select count(*) from public.referrals r where r.company_id = co.id and r.referrer_id = c.id) as invited,
              count(distinct x.referred_id) filter (where x.kind = 'earn' and x.status = 'confirmed') as buyers,
              coalesce(sum(x.base) filter (where x.kind = 'earn' and x.status in ('confirmed', 'awaiting_approval')), 0) as sales,
              coalesce(sum(x.amount) filter (where x.status = 'confirmed' and x.kind <> 'spend'), 0) as earned,
              (select available from private.credit_balance(c.id, co.id)) as balance
         from public.referral_credits x join public.customers c on c.id = x.referrer_id
        where x.company_id = co.id
        group by c.id order by 5 desc limit 30) t), '[]'::jsonb),
    'pending', coalesce((select jsonb_agg(p order by p.created_at) from (
       select x.id, x.created_at, x.amount, x.base, x.rate, x.seq, i.invoice_no, b.name as branch,
              cr.full_name as referrer, cr.phone as referrer_phone, cd.full_name as referred, cd.phone as referred_phone
         from public.referral_credits x
         join public.customers cr on cr.id = x.referrer_id
         left join public.customers cd on cd.id = x.referred_id
         left join public.invoices i on i.id = x.invoice_id
         left join public.branches b on b.id = i.branch_id
        where x.company_id = co.id and x.status = 'awaiting_approval') p), '[]'::jsonb),
    -- same cashier registering 3+ first invoices for friends of one referrer on the same day
    'alerts', coalesce((select jsonb_agg(a) from (
       select cr.full_name as referrer, right(cr.phone, 4) as referrer_phone4, st.full_name as cashier, b.name as branch,
              i.invoice_date as day, count(*) as invoices
         from public.referral_credits x
         join public.invoices i on i.id = x.invoice_id
         join public.customers cr on cr.id = x.referrer_id
         left join public.staff st on st.user_id = i.cashier_id
         left join public.branches b on b.id = i.branch_id
        where x.company_id = co.id and x.kind = 'earn' and x.status <> 'void' and i.invoice_date > current_date - 60
        group by cr.id, cr.full_name, cr.phone, st.full_name, b.name, i.cashier_id, i.invoice_date
       having count(*) >= 3) a), '[]'::jsonb));
end $$;

create or replace function public.admin_referral_decide(p_company_code text, p_id bigint, p_approve boolean, p_amount numeric default null)
returns void language plpgsql security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code); x public.referral_credits;
begin
  select * into x from public.referral_credits where id = p_id and company_id = co.id for update;
  if x.id is null or x.status <> 'awaiting_approval' then raise exception 'المكافأة دي اتقرر فيها قبل كده' using errcode = 'P0001'; end if;
  if p_approve then
    if p_amount is not null and (p_amount < 0 or p_amount > x.amount) then
      raise exception 'المبلغ لازم يكون بين 0 و %', x.amount using errcode = 'P0001';
    end if;
    update public.referral_credits set status = 'confirmed', amount = round(coalesce(p_amount, x.amount), 2),
           note = coalesce(note, '') || case when p_amount is not null and p_amount <> x.amount then ' · اتعدلت من ' || x.amount else '' end,
           decided_by = auth.uid(), decided_at = now()
     where id = x.id;
  else
    update public.referral_credits set status = 'rejected', decided_by = auth.uid(), decided_at = now() where id = x.id;
  end if;
  perform private.audit(case when p_approve then 'referral_approved' else 'referral_rejected' end, co.id, 'referral_credit', x.id::text,
    jsonb_build_object('original', x.amount, 'amount', p_amount));
end $$;

create or replace function public.admin_referral_settings(p_company_code text, p_s jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code);
begin
  update public.companies set
    ref_enabled = coalesce((p_s->>'enabled')::boolean, ref_enabled),
    ref_rate = coalesce((p_s->>'rate')::numeric, ref_rate),
    ref_invoices = coalesce((p_s->>'invoices')::int, ref_invoices),
    ref_tier_amount = coalesce((p_s->>'tier_amount')::numeric, ref_tier_amount),
    ref_tier_rate = coalesce((p_s->>'tier_rate')::numeric, ref_tier_rate),
    ref_approval_over = coalesce((p_s->>'approval_over')::numeric, ref_approval_over),
    ref_apply_days = coalesce((p_s->>'apply_days')::int, ref_apply_days)
   where id = co.id;
  if exists (select 1 from public.companies where id = co.id and
      (ref_rate < 0 or ref_rate > 50 or ref_tier_rate < 0 or ref_tier_rate > 50 or ref_invoices < 1 or ref_invoices > 50
       or ref_tier_amount < 0 or ref_approval_over < 0 or ref_apply_days < 0)) then
    raise exception 'قيمة غير منطقية في الإعدادات' using errcode = 'P0001';
  end if;
  perform private.audit('referral_settings', co.id, 'company', co.id::text, p_s);
end $$;

-- ---------- grants ----------
revoke all on function private.referral_invoice_trg() from public, anon, authenticated;
revoke all on function private.referral_redemption_trg() from public, anon, authenticated;
revoke all on function public.customer_referral(text), public.customer_apply_referral(text, text),
  public.customer_create_credit_redemption(text, numeric), public.cashier_referral_hint(text),
  public.review_referrals(text, integer), public.admin_referrals(text),
  public.admin_referral_decide(text, bigint, boolean, numeric), public.admin_referral_settings(text, jsonb) from public, anon;
grant execute on function public.customer_referral(text), public.customer_apply_referral(text, text),
  public.customer_create_credit_redemption(text, numeric), public.cashier_referral_hint(text),
  public.review_referrals(text, integer), public.admin_referrals(text),
  public.admin_referral_decide(text, bigint, boolean, numeric), public.admin_referral_settings(text, jsonb) to authenticated;
grant execute on function public.referral_code_info(text) to anon, authenticated;
