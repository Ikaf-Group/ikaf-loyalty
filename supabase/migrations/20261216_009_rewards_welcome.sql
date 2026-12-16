-- Gifts catalogue + welcome points.
-- (20261216_008: alter type ledger_type add value 'bonus')

-- ---------- welcome points ----------
alter table public.companies add column if not exists welcome_points integer not null default 0
  check (welcome_points between 0 and 1000);

-- Welcome points are given once per customer per company when the account is linked.
-- They stay pending (not spendable) until the customer's first invoice in that company is confirmed,
-- so a made-up mobile number earns nothing without a real purchase.
create or replace function private.grant_welcome(p_customer uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare co record;
begin
  for co in select * from public.companies where active and welcome_points > 0 loop
    if not exists (select 1 from public.points_ledger where customer_id = p_customer and company_id = co.id and type = 'bonus')
       and not exists (select 1 from public.blocked_phones bp join public.customers c on c.phone = bp.phone
                        where c.id = p_customer and bp.company_id = co.id) then
      insert into public.points_ledger (company_id, customer_id, type, points, status, note)
      values (co.id, p_customer, 'bonus', co.welcome_points,
              case when exists (select 1 from public.invoices where customer_id = p_customer and company_id = co.id and status = 'confirmed')
                   then 'confirmed'::public.ledger_status else 'pending'::public.ledger_status end,
              'هدية الترحيب');
    end if;
  end loop;
end $$;

create or replace function public.customer_link_phone(p_phone text, p_full_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare ph text; c public.customers;
begin
  if auth.uid() is null then raise exception 'سجّل دخول الأول' using errcode = '42501'; end if;
  if exists (select 1 from public.staff where user_id = auth.uid()) then
    raise exception 'حسابات الموظفين مش بتجمع نقاط' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.customers where user_id = auth.uid()) then
    raise exception 'حسابك مربوط برقم جوال بالفعل' using errcode = 'P0001';
  end if;
  ph := private.normalize_phone(p_phone);
  select * into c from public.customers where phone = ph for update;
  if c.id is not null and c.user_id is not null then
    raise exception 'الرقم ده مربوط بحساب تاني، كلّم خدمة العملاء' using errcode = 'P0001';
  end if;
  if c.id is null then
    insert into public.customers (phone, user_id, full_name) values (ph, auth.uid(), nullif(trim(p_full_name), ''))
    returning * into c;
  else
    update public.customers set user_id = auth.uid(), full_name = coalesce(nullif(trim(p_full_name), ''), full_name)
     where id = c.id returning * into c;
  end if;
  perform private.grant_welcome(c.id);
  perform private.audit('customer_linked', null, 'customer', c.id::text, jsonb_build_object('phone', ph));
  return jsonb_build_object('customer_id', c.id, 'phone', c.phone);
end $$;

-- confirming an invoice also releases that customer's pending welcome points
create or replace function private.decide_invoice(p_invoice uuid, p_confirm boolean, p_matched numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices; co public.companies; base numeric; pts int; cur int; reason text := p_reason;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null or i.status <> 'pending' then return; end if;
  select * into co from public.companies where id = i.company_id;

  if not p_confirm then
    update public.invoices set status = 'rejected', matched_amount = p_matched, status_reason = reason, reviewed_at = now() where id = i.id;
    update public.points_ledger set status = 'void' where invoice_id = i.id and status = 'pending';
  else
    base := coalesce(p_matched, i.amount);
    if base is null then raise exception 'لازم مبلغ الفاتورة علشان النقاط تتحسب' using errcode = 'P0001'; end if;
    pts := floor(base / co.sar_per_point)::int;
    select coalesce(sum(points), 0) into cur from public.points_ledger where invoice_id = i.id and status = 'pending';

    if i.amount is not null and p_matched is not null and abs(i.amount - p_matched) > 1 then
      reason := 'اتعدل المبلغ من ' || i.amount || ' إلى ' || p_matched || ' حسب التقرير';
    elsif i.amount is null and p_matched is not null then
      reason := coalesce(reason, 'مطابقة مع التقرير') || ' (المبلغ من التقرير)';
    end if;

    if cur = pts and exists (select 1 from public.points_ledger where invoice_id = i.id and status = 'pending') then
      update public.points_ledger set status = 'confirmed' where invoice_id = i.id and status = 'pending';
    else
      update public.points_ledger set status = 'void' where invoice_id = i.id and status = 'pending';
      if pts > 0 then
        insert into public.points_ledger (company_id, customer_id, type, points, status, invoice_id, note)
        values (i.company_id, i.customer_id, 'earn', pts, 'confirmed', i.id, 'فاتورة ' || i.invoice_no);
      end if;
    end if;

    update public.invoices set status = 'confirmed', matched_amount = coalesce(p_matched, i.amount),
           status_reason = reason, reviewed_at = now() where id = i.id;

    update public.points_ledger set status = 'confirmed'
     where customer_id = i.customer_id and company_id = i.company_id and type = 'bonus' and status = 'pending';
  end if;

  perform private.audit(case when p_confirm then 'invoice_confirmed' else 'invoice_rejected' end,
    i.company_id, 'invoice', i.id::text,
    jsonb_build_object('entered', i.amount, 'matched', p_matched, 'reason', reason));
end $$;

-- ---------- gifts ----------
create table if not exists public.rewards (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id),
  name text not null,
  name_en text,
  points integer not null check (points > 0),
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);
alter table public.rewards enable row level security;
drop policy if exists rewards_read on public.rewards;
create policy rewards_read on public.rewards for select to authenticated using (true);
grant select on public.rewards to authenticated;

alter table public.redemptions add column if not exists reward_id uuid references public.rewards(id);
alter table public.redemptions add column if not exists reward_name text;
alter table public.redemptions add column if not exists gift_note text;

create or replace function public.customer_create_gift(p_reward_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust uuid; rw public.rewards; co public.companies; b record; r public.redemptions; v_code text; tries int := 0;
begin
  cust := private.my_customer_id();
  if cust is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  select * into rw from public.rewards where id = p_reward_id and active;
  if rw.id is null then raise exception 'الهدية دي مش متاحة حالياً' using errcode = 'P0001'; end if;
  select * into co from public.companies where id = rw.company_id and active;
  if co.id is null then raise exception 'الشركة غير موجودة' using errcode = 'P0001'; end if;

  perform private.expire_stale_codes(cust);
  for r in select * from public.redemptions where customer_id = cust and company_id = co.id and status = 'issued' for update loop
    update public.redemptions set status = 'cancelled' where id = r.id;
    update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
  end loop;

  select * into b from private.balance(cust, co.id);
  if rw.points > b.available then
    raise exception 'رصيدك المتاح % نقطة بس', b.available using errcode = 'P0001';
  end if;

  loop
    v_code := private.new_code(); tries := tries + 1;
    exit when not exists (select 1 from public.redemptions where code = v_code) or tries > 10;
  end loop;

  -- gifts get a little longer than discounts: the customer picks size and colour at the counter
  insert into public.redemptions (company_id, customer_id, code, points, value_sar, expires_at, reward_id, reward_name)
  values (co.id, cust, v_code, rw.points, round(rw.points / co.points_per_sar, 2),
          now() + make_interval(mins => greatest(co.redeem_code_minutes, 5)), rw.id, rw.name)
  returning * into r;

  insert into public.points_ledger (company_id, customer_id, type, points, status, redemption_id, note)
  values (co.id, cust, 'redeem', -rw.points, 'pending', r.id, 'هدية ' || rw.name || ' ' || v_code);

  perform private.audit('gift_issued', co.id, 'redemption', r.id::text, jsonb_build_object('reward', rw.name, 'points', rw.points));
  return jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at,
                            'reward_name', rw.name, 'reward_name_en', rw.name_en);
end $$;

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
  return jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar,
    'expires_at', r.expires_at, 'phone_last3', right(ph, 3), 'reward_name', r.reward_name);
end $$;

create or replace function public.cashier_use_redemption(p_code text, p_invoice_total numeric, p_invoice_no text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.staff; r public.redemptions; v_no text := nullif(trim(p_invoice_no), '');
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  if v_no is null or v_no !~ '^\d{1,12}$' then raise exception 'اكتب رقم الفاتورة اللي اتعمل عليها الخصم' using errcode = 'P0001'; end if;
  select * into r from public.redemptions where code = upper(trim(p_code)) and company_id = s.company_id for update;
  if r.id is null then raise exception 'الكود غير صحيح' using errcode = 'P0001'; end if;
  if r.reward_id is not null then raise exception 'الكود ده كود هدية مش خصم' using errcode = 'P0001'; end if;
  if r.status <> 'issued' or r.expires_at < now() then
    perform private.expire_stale_codes(r.customer_id);
    raise exception 'الكود ده مش صالح، خلي العميل يطلّع كود جديد' using errcode = 'P0001';
  end if;
  if p_invoice_total is null or p_invoice_total < r.value_sar then
    raise exception 'قيمة الخصم (% ريال) أكبر من إجمالي الفاتورة', r.value_sar using errcode = 'P0001';
  end if;

  update public.redemptions set status = 'used', used_by = auth.uid(), used_at = now(), branch_id = s.branch_id,
         invoice_total = round(p_invoice_total, 2), discount_pct = round(r.value_sar / p_invoice_total * 100, 2),
         invoice_no = v_no
   where id = r.id returning * into r;
  update public.points_ledger set status = 'confirmed' where redemption_id = r.id and status = 'pending';

  perform private.audit('redemption_used', s.company_id, 'redemption', r.id::text,
    jsonb_build_object('code', r.code, 'value', r.value_sar, 'total', p_invoice_total, 'invoice_no', v_no, 'branch', s.branch_id));
  return jsonb_build_object('code', r.code, 'value_sar', r.value_sar, 'discount_pct', r.discount_pct, 'invoice_no', v_no);
end $$;

-- cashier hands over the gift; the document number on Al-Motakamel is optional, the size/colour note is required
create or replace function public.cashier_use_gift(p_code text, p_note text, p_invoice_no text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.staff; r public.redemptions; v_no text := nullif(trim(p_invoice_no), ''); v_note text := nullif(trim(p_note), '');
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  if v_note is null then raise exception 'اكتب الهدية اللي اتسلمت (المقاس واللون)' using errcode = 'P0001'; end if;
  if v_no is not null and v_no !~ '^\d{1,12}$' then raise exception 'رقم المستند أرقام بس' using errcode = 'P0001'; end if;
  select * into r from public.redemptions where code = upper(trim(p_code)) and company_id = s.company_id for update;
  if r.id is null then raise exception 'الكود غير صحيح' using errcode = 'P0001'; end if;
  if r.reward_id is null then raise exception 'الكود ده كود خصم مش هدية' using errcode = 'P0001'; end if;
  if r.status <> 'issued' or r.expires_at < now() then
    perform private.expire_stale_codes(r.customer_id);
    raise exception 'الكود ده مش صالح، خلي العميل يطلّع كود جديد' using errcode = 'P0001';
  end if;

  update public.redemptions set status = 'used', used_by = auth.uid(), used_at = now(), branch_id = s.branch_id,
         invoice_no = v_no, gift_note = left(v_note, 200)
   where id = r.id returning * into r;
  update public.points_ledger set status = 'confirmed' where redemption_id = r.id and status = 'pending';

  perform private.audit('gift_given', s.company_id, 'redemption', r.id::text,
    jsonb_build_object('code', r.code, 'reward', r.reward_name, 'note', v_note, 'invoice_no', v_no, 'branch', s.branch_id));
  return jsonb_build_object('code', r.code, 'reward_name', r.reward_name, 'note', r.gift_note, 'invoice_no', v_no);
end $$;

revoke all on function public.customer_create_gift(uuid) from public, anon;
revoke all on function public.cashier_use_gift(text, text, text) from public, anon;
grant execute on function public.customer_create_gift(uuid) to authenticated;
grant execute on function public.cashier_use_gift(text, text, text) to authenticated;
revoke all on function private.grant_welcome(uuid) from public, anon, authenticated;

-- gift codes are skipped by the discount check in reconcile; the reviewer sees them in the list
do $$
declare d text;
begin
  select pg_get_functiondef('private.reconcile(uuid)'::regprocedure) into d;
  if position('red.reward_id is null' in d) = 0 then
    d := replace(d, 'where red.company_id = p_company and red.status = ''used'' and red.matched is null',
                    'where red.company_id = p_company and red.status = ''used'' and red.matched is null and red.reward_id is null');
    execute d;
  end if;
end $$;

create or replace function public.get_my_wallet()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; res jsonb := '[]'::jsonb; co record; b record;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then return jsonb_build_object('linked', false); end if;
  perform private.expire_stale_codes(cust.id);

  for co in select * from public.companies where active order by (code = 'TEST'), name loop
    select * into b from private.balance(cust.id, co.id);
    res := res || jsonb_build_object(
      'company', jsonb_build_object('code', co.code, 'name', co.name, 'name_en', coalesce(co.name_en, co.name),
                 'sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar,
                 'min_redeem_points', co.min_redeem_points, 'welcome_points', co.welcome_points),
      'available', b.available, 'pending', b.pending,
      'available_sar', round(b.available / co.points_per_sar, 2),
      'rewards', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', w.name, 'name_en', coalesce(w.name_en, w.name), 'points', w.points)
                                            order by w.sort_order, w.points)
                             from public.rewards w where w.company_id = co.id and w.active), '[]'::jsonb),
      'active_code', (select jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at,
                                                'reward_name', r.reward_name, 'reward_name_en', (select coalesce(w.name_en, w.name) from public.rewards w where w.id = r.reward_id))
                        from public.redemptions r where r.customer_id = cust.id and r.company_id = co.id
                         and r.status = 'issued' order by r.created_at desc limit 1),
      'history', coalesce((select jsonb_agg(h order by h.created_at desc) from (
                   select l.created_at, l.type, l.points, l.status, l.note, br.name as branch, br.code as branch_code,
                          coalesce(i.invoice_no, rr.code) as ref, rr.reward_name as gift,
                          (select coalesce(w.name_en, w.name) from public.rewards w where w.id = rr.reward_id) as gift_en
                     from public.points_ledger l
                     left join public.invoices i on i.id = l.invoice_id
                     left join public.redemptions rr on rr.id = l.redemption_id
                     left join public.branches br on br.id = coalesce(i.branch_id, rr.branch_id)
                    where l.customer_id = cust.id and l.company_id = co.id
                    order by l.created_at desc limit 50) h), '[]'::jsonb));
  end loop;

  return jsonb_build_object('linked', true, 'phone', cust.phone, 'full_name', cust.full_name, 'companies', res);
end $$;

-- ADLAST gifts and welcome points (the demo company gets the same so the team demo shows them)
update public.companies set welcome_points = 100 where code in ('ADLAST', 'TEST');
insert into public.rewards (company_id, name, name_en, points, sort_order)
select c.id, v.name, v.name_en, v.points, v.ord
  from public.companies c
  cross join (values ('طقم سكراب', 'Scrub set', 1000, 1), ('لاب كوت', 'Lab coat', 750, 2),
                     ('بدي', 'Undershirt', 300, 3), ('باندانا', 'Bandana', 250, 4)) v(name, name_en, points, ord)
 where c.code in ('ADLAST', 'TEST')
   and not exists (select 1 from public.rewards r where r.company_id = c.id and r.name = v.name);
