-- ============================================================
-- ikaf-loyalty : helpers, business functions, RLS policies, grants
-- ============================================================

-- ---------- helpers (private schema, not exposed by the API) ----------
create or replace function private.my_staff()
returns public.staff language sql stable security definer set search_path = '' as $$
  select s.* from public.staff s where s.user_id = auth.uid() and s.active
$$;

create or replace function private.is_super()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active and s.role = 'super_admin')
$$;

-- reviewers: auditor / company_admin of that company, or super_admin
create or replace function private.can_review(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active
                 and (s.role = 'super_admin' or (s.company_id = p_company and s.role in ('auditor','company_admin'))))
$$;

create or replace function private.my_customer_id()
returns uuid language sql stable security definer set search_path = '' as $$
  select c.id from public.customers c where c.user_id = auth.uid()
$$;

-- 05XXXXXXXX / 5XXXXXXXX / +9665XXXXXXXX / 009665XXXXXXXX  ->  9665XXXXXXXX
create or replace function private.normalize_phone(p text)
returns text language plpgsql immutable set search_path = '' as $$
declare d text := regexp_replace(coalesce(p,''), '\D', '', 'g');
begin
  if d like '00966%' then d := substr(d, 3); end if;
  if d ~ '^05\d{8}$' then d := '966' || substr(d, 2); end if;
  if d ~ '^5\d{8}$'  then d := '966' || d; end if;
  if d !~ '^9665\d{8}$' then
    raise exception 'رقم الجوال غير صحيح، اكتبه بالشكل 05XXXXXXXX' using errcode = 'P0001';
  end if;
  return d;
end $$;

create or replace function private.audit(p_action text, p_company uuid, p_entity text, p_entity_id text, p_data jsonb)
returns void language sql security definer set search_path = '' as $$
  insert into public.audit_log (actor, action, company_id, entity, entity_id, data)
  values (auth.uid(), p_action, p_company, p_entity, p_entity_id, p_data);
$$;

-- unused codes past their time go back to the customer
create or replace function private.expire_stale_codes(p_customer uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select id from public.redemptions
           where customer_id = p_customer and status = 'issued' and expires_at < now() for update
  loop
    update public.redemptions set status = 'expired' where id = r.id;
    update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
  end loop;
end $$;

-- confirmed + reserved(negative pending) = available ; positive pending = waiting for reconciliation
create or replace function private.balance(p_customer uuid, p_company uuid)
returns table (available integer, pending integer, confirmed_total integer)
language sql stable security definer set search_path = '' as $$
  select
    coalesce(sum(points) filter (where status = 'confirmed' or (status = 'pending' and points < 0)), 0)::int,
    coalesce(sum(points) filter (where status = 'pending' and points > 0), 0)::int,
    coalesce(sum(points) filter (where status = 'confirmed'), 0)::int
  from public.points_ledger where customer_id = p_customer and company_id = p_company
$$;

create or replace function private.new_code()
returns text language plpgsql volatile set search_path = '' as $$
declare a text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; c text := 'R-'; i int;
begin
  for i in 1..6 loop c := c || substr(a, 1 + floor(random() * length(a))::int, 1); end loop;
  return c;
end $$;

-- ============================================================
-- CASHIER
-- ============================================================

-- profile for the cashier / admin screens
create or replace function public.my_staff_profile()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'role', s.role, 'full_name', s.full_name,
    'company', jsonb_build_object('id', c.id, 'code', c.code, 'name', c.name, 'active', c.active),
    'branch',  case when b.id is null then null else jsonb_build_object('id', b.id, 'code', b.code, 'name', b.name) end)
  from public.staff s
  left join public.companies c on c.id = s.company_id
  left join public.branches  b on b.id = s.branch_id
  where s.user_id = auth.uid() and s.active
$$;

create or replace function public.cashier_register_invoice(
  p_phone text, p_pos_no text, p_invoice_no text, p_invoice_date date, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.staff; co public.companies; ph text; cust uuid; inv uuid; pts int;
  v_pos text := nullif(trim(p_pos_no), ''); v_no text := nullif(trim(p_invoice_no), '');
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  select * into co from public.companies where id = s.company_id;
  if not co.active then raise exception 'برنامج النقاط مش مفعّل للشركة دي' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.branches where id = s.branch_id and active) then
    raise exception 'الفرع ده موقوف' using errcode = 'P0001';
  end if;

  if v_pos is null or v_no is null then raise exception 'اكتب رقم نقطة البيع ورقم الفاتورة' using errcode = 'P0001'; end if;
  if v_no !~ '^\d{1,12}$' or v_pos !~ '^\d{1,4}$' then
    raise exception 'رقم الفاتورة ونقطة البيع أرقام بس' using errcode = 'P0001';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000 then
    raise exception 'المبلغ غير صحيح' using errcode = 'P0001';
  end if;
  if p_invoice_date is null or p_invoice_date > (now() at time zone 'Asia/Riyadh')::date
     or p_invoice_date < (now() at time zone 'Asia/Riyadh')::date - 2 then
    raise exception 'تاريخ الفاتورة لازم يكون النهاردة أو آخر يومين' using errcode = 'P0001';
  end if;

  ph := private.normalize_phone(p_phone);
  if exists (select 1 from public.blocked_phones where company_id = co.id and phone = ph)
     or exists (select 1 from public.staff st where st.company_id = co.id and st.phone = ph) then
    perform private.audit('blocked_phone_attempt', co.id, 'phone', ph,
      jsonb_build_object('branch', s.branch_id, 'invoice_no', v_no));
    raise exception 'الرقم ده ممنوع من تجميع النقاط' using errcode = 'P0001';
  end if;

  if exists (select 1 from public.invoices where company_id = co.id and branch_id = s.branch_id
             and pos_no = v_pos and invoice_no = v_no) then
    raise exception 'الفاتورة دي اتسجلت قبل كده' using errcode = '23505';
  end if;

  insert into public.customers (phone) values (ph) on conflict (phone) do nothing;
  select id into cust from public.customers where phone = ph;

  pts := floor(p_amount / co.sar_per_point)::int;

  insert into public.invoices (company_id, branch_id, pos_no, invoice_no, invoice_date, amount, customer_id, cashier_id)
  values (co.id, s.branch_id, v_pos, v_no, p_invoice_date, round(p_amount, 2), cust, auth.uid())
  returning id into inv;

  if pts > 0 then
    insert into public.points_ledger (company_id, customer_id, type, points, status, invoice_id, created_by, note)
    values (co.id, cust, 'earn', pts, 'pending', inv, auth.uid(), 'فاتورة ' || v_no);
  end if;

  perform private.audit('invoice_registered', co.id, 'invoice', inv::text,
    jsonb_build_object('branch', s.branch_id, 'pos', v_pos, 'no', v_no, 'amount', p_amount, 'phone', ph, 'points', pts));

  return jsonb_build_object('invoice_id', inv, 'points', pts, 'status', 'pending',
    'customer_has_app', exists (select 1 from public.customers where id = cust and user_id is not null));
end $$;

-- what the cashier sees after typing the customer's code (nothing personal beyond last 3 digits)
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
    'expires_at', r.expires_at, 'phone_last3', right(ph, 3));
end $$;

-- cashier confirms the redemption against the invoice total shown on the POS screen
create or replace function public.cashier_use_redemption(p_code text, p_invoice_total numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.staff; r public.redemptions; pct numeric;
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  select * into r from public.redemptions where code = upper(trim(p_code)) and company_id = s.company_id for update;
  if r.id is null then raise exception 'الكود غير صحيح' using errcode = 'P0001'; end if;
  if r.status <> 'issued' or r.expires_at < now() then
    perform private.expire_stale_codes(r.customer_id);
    raise exception 'الكود ده مش صالح، خلي العميل يطلّع كود جديد' using errcode = 'P0001';
  end if;
  if p_invoice_total is null or p_invoice_total < r.value_sar then
    raise exception 'قيمة الخصم (% ريال) أكبر من إجمالي الفاتورة', r.value_sar using errcode = 'P0001';
  end if;

  pct := round(r.value_sar / p_invoice_total * 100, 2);

  update public.redemptions set status = 'used', used_by = auth.uid(), used_at = now(),
         branch_id = s.branch_id, invoice_total = round(p_invoice_total, 2), discount_pct = pct
   where id = r.id;
  update public.points_ledger set status = 'confirmed' where redemption_id = r.id and status = 'pending';

  perform private.audit('redemption_used', s.company_id, 'redemption', r.id::text,
    jsonb_build_object('code', r.code, 'value', r.value_sar, 'total', p_invoice_total, 'pct', pct, 'branch', s.branch_id));

  return jsonb_build_object('code', r.code, 'value_sar', r.value_sar, 'discount_pct', pct,
    'note_text', r.code, 'instruction', 'اكتب نسبة الخصم في خانة الخصم، واكتب الكود في الملاحظات');
end $$;

-- ============================================================
-- CUSTOMER
-- ============================================================

-- after sign-up the customer links the account to the phone the cashier uses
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
  perform private.audit('customer_linked', null, 'customer', c.id::text, jsonb_build_object('phone', ph));
  return jsonb_build_object('customer_id', c.id, 'phone', c.phone);
end $$;

-- everything the customer app needs in one call
create or replace function public.get_my_wallet()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; res jsonb := '[]'::jsonb; co record; b record;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then return jsonb_build_object('linked', false); end if;
  perform private.expire_stale_codes(cust.id);

  for co in select * from public.companies where active order by name loop
    select * into b from private.balance(cust.id, co.id);
    res := res || jsonb_build_object(
      'company', jsonb_build_object('code', co.code, 'name', co.name,
                 'sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar,
                 'min_redeem_points', co.min_redeem_points),
      'available', b.available, 'pending', b.pending,
      'available_sar', round(b.available / co.points_per_sar, 2),
      'active_code', (select jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at)
                        from public.redemptions r where r.customer_id = cust.id and r.company_id = co.id
                         and r.status = 'issued' order by r.created_at desc limit 1),
      'history', coalesce((select jsonb_agg(h order by h.created_at desc) from (
                   select l.created_at, l.type, l.points, l.status, l.note, br.name as branch
                     from public.points_ledger l
                     left join public.invoices i on i.id = l.invoice_id
                     left join public.branches br on br.id = i.branch_id
                    where l.customer_id = cust.id and l.company_id = co.id
                    order by l.created_at desc limit 50) h), '[]'::jsonb));
  end loop;

  return jsonb_build_object('linked', true, 'phone', cust.phone, 'full_name', cust.full_name, 'companies', res);
end $$;

create or replace function public.customer_create_redemption(p_company_code text, p_points integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust uuid; co public.companies; b record; r public.redemptions; v_code text; tries int := 0;
begin
  cust := private.my_customer_id();
  if cust is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  select * into co from public.companies where code = upper(trim(p_company_code)) and active;
  if co.id is null then raise exception 'الشركة غير موجودة' using errcode = 'P0001'; end if;

  -- one live code at a time: cancel any previous unused code first
  perform private.expire_stale_codes(cust);
  for r in select * from public.redemptions where customer_id = cust and company_id = co.id and status = 'issued' for update loop
    update public.redemptions set status = 'cancelled' where id = r.id;
    update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
  end loop;

  if p_points is null or p_points < co.min_redeem_points then
    raise exception 'أقل استبدال % نقطة', co.min_redeem_points using errcode = 'P0001';
  end if;
  select * into b from private.balance(cust, co.id);
  if p_points > b.available then
    raise exception 'رصيدك المتاح % نقطة بس', b.available using errcode = 'P0001';
  end if;

  loop
    v_code := private.new_code(); tries := tries + 1;
    exit when not exists (select 1 from public.redemptions where code = v_code) or tries > 10;
  end loop;

  insert into public.redemptions (company_id, customer_id, code, points, value_sar, expires_at)
  values (co.id, cust, v_code, p_points, round(p_points / co.points_per_sar, 2),
          now() + make_interval(mins => co.redeem_code_minutes))
  returning * into r;

  insert into public.points_ledger (company_id, customer_id, type, points, status, redemption_id, note)
  values (co.id, cust, 'redeem', -p_points, 'pending', r.id, 'استبدال ' || v_code);

  perform private.audit('redemption_issued', co.id, 'redemption', r.id::text, jsonb_build_object('points', p_points));
  return jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at);
end $$;

create or replace function public.customer_cancel_redemption(p_code text)
returns void language plpgsql security definer set search_path = '' as $$
declare r public.redemptions;
begin
  select * into r from public.redemptions where code = upper(trim(p_code))
    and customer_id = private.my_customer_id() and status = 'issued' for update;
  if r.id is null then return; end if;
  update public.redemptions set status = 'cancelled' where id = r.id;
  update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
end $$;

-- ============================================================
-- REVIEW (auditor / company admin) — used by reconciliation later
-- ============================================================
create or replace function public.review_invoice(p_invoice uuid, p_confirm boolean, p_matched_amount numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null or not private.can_review(i.company_id) then
    raise exception 'مش مسموحلك' using errcode = '42501';
  end if;
  if i.status <> 'pending' then raise exception 'الفاتورة اتراجعت قبل كده' using errcode = 'P0001'; end if;
  update public.invoices set status = case when p_confirm then 'confirmed' else 'rejected' end::public.invoice_status,
         matched_amount = p_matched_amount, status_reason = p_reason, reviewed_at = now()
   where id = i.id;
  update public.points_ledger set status = case when p_confirm then 'confirmed' else 'void' end::public.ledger_status
   where invoice_id = i.id and status = 'pending';
  perform private.audit(case when p_confirm then 'invoice_confirmed' else 'invoice_rejected' end,
    i.company_id, 'invoice', i.id::text, jsonb_build_object('matched', p_matched_amount, 'reason', p_reason));
end $$;

-- ============================================================
-- RLS policies (read only — all writes go through the functions above)
-- ============================================================
create policy companies_read on public.companies for select to authenticated using (true);
create policy branches_read  on public.branches  for select to authenticated using (true);

create policy staff_read on public.staff for select to authenticated
  using (user_id = auth.uid() or private.can_review(company_id));

create policy blocked_read on public.blocked_phones for select to authenticated
  using (private.can_review(company_id));

create policy customers_read on public.customers for select to authenticated
  using (user_id = auth.uid() or private.is_super());

create policy invoices_read on public.invoices for select to authenticated
  using (customer_id = private.my_customer_id() or cashier_id = auth.uid() or private.can_review(company_id));

create policy redemptions_read on public.redemptions for select to authenticated
  using (customer_id = private.my_customer_id() or used_by = auth.uid() or private.can_review(company_id));

create policy ledger_read on public.points_ledger for select to authenticated
  using (customer_id = private.my_customer_id() or private.can_review(company_id));

create policy audit_read on public.audit_log for select to authenticated
  using (private.can_review(company_id) or private.is_super());

-- ============================================================
-- grants
-- ============================================================
revoke all on all tables in schema public from anon, authenticated;
grant select on public.companies, public.branches, public.staff, public.blocked_phones, public.customers,
                public.invoices, public.redemptions, public.points_ledger, public.audit_log to authenticated;

revoke execute on all functions in schema public from public, anon;
revoke execute on all functions in schema private from public, anon, authenticated;
grant usage on schema private to authenticated;   -- policies call private helpers
grant execute on function private.my_customer_id(), private.can_review(uuid), private.is_super() to authenticated;

grant execute on function
  public.my_staff_profile(),
  public.cashier_register_invoice(text, text, text, date, numeric),
  public.cashier_check_redemption(text),
  public.cashier_use_redemption(text, numeric),
  public.customer_link_phone(text, text),
  public.get_my_wallet(),
  public.customer_create_redemption(text, integer),
  public.customer_cancel_redemption(text),
  public.review_invoice(uuid, boolean, numeric, text)
to authenticated;

-- staff phones are stored normalized so the employee-number block works
create or replace function private.staff_phone_norm() returns trigger language plpgsql set search_path = '' as $$
begin
  if new.phone is not null and new.phone <> '' then new.phone := private.normalize_phone(new.phone); else new.phone := null; end if;
  return new;
end $$;
create trigger staff_phone_norm before insert or update of phone on public.staff
  for each row execute function private.staff_phone_norm();

-- first company (off until pilot starts)
insert into public.companies (code, name) values ('ADLAST', 'ادلاست');
