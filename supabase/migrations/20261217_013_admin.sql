-- Admin screen (role company_admin; super_admin sees every company).

create or replace function private.is_admin(p_company uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active
                 and (s.role = 'super_admin' or (s.company_id = p_company and s.role = 'company_admin')))
$$;
grant execute on function private.is_admin(uuid) to authenticated;

create or replace function private.admin_company(p_code text) returns public.companies
language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  select * into co from public.companies where code = upper(trim(p_code));
  if co.id is null or not private.is_admin(co.id) then raise exception 'الشاشة دي للأدمن بس' using errcode = '42501'; end if;
  return co;
end $$;

-- frozen customers cannot redeem until the admin releases them
create table if not exists public.customer_flags (
  company_id uuid not null references public.companies(id),
  customer_id uuid not null references public.customers(id),
  frozen boolean not null default false,
  reason text,
  updated_by uuid references auth.users(id),
  updated_at timestamptz not null default now(),
  primary key (company_id, customer_id)
);
alter table public.customer_flags enable row level security;
drop policy if exists flags_admin_read on public.customer_flags;
create policy flags_admin_read on public.customer_flags for select to authenticated using (private.can_review(company_id));
grant select on public.customer_flags to authenticated;

create or replace function private.assert_not_frozen(p_customer uuid, p_company uuid) returns void
language plpgsql stable security definer set search_path = '' as $$
begin
  if exists (select 1 from public.customer_flags where customer_id = p_customer and company_id = p_company and frozen) then
    raise exception 'الحساب موقوف مؤقتاً، تواصل مع المعرض' using errcode = 'P0001';
  end if;
end $$;

do $$
declare d text;
begin
  select pg_get_functiondef('public.customer_create_redemption(text,integer)'::regprocedure) into d;
  if position('assert_not_frozen' in d) = 0 then
    d := replace(d, '  perform private.expire_stale_codes(cust);', '  perform private.assert_not_frozen(cust, co.id);' || chr(10) || '  perform private.expire_stale_codes(cust);');
    execute d;
  end if;
  select pg_get_functiondef('public.customer_create_gift(jsonb)'::regprocedure) into d;
  if position('assert_not_frozen' in d) = 0 then
    d := replace(d, '  perform private.expire_stale_codes(cust);', '  perform private.assert_not_frozen(cust, co.id);' || chr(10) || '  perform private.expire_stale_codes(cust);');
    execute d;
  end if;
end $$;

-- ---------- dashboard ----------
create or replace function public.admin_dashboard(p_company_code text, p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies; res jsonb;
begin
  co := private.admin_company(p_company_code);

  with sales as (
    select r.book_no, r.doc_no, r.doc_date, r.net, b.id as branch_id, b.name as branch,
           exists (select 1 from public.invoices i where i.company_id = co.id and i.pos_no = r.book_no and i.invoice_no = r.doc_no
                    and i.status in ('pending', 'confirmed')) as linked
      from public.sales_report_rows r
      join public.branches b on b.company_id = co.id and b.book_no = r.book_no and b.report_customer_code = r.customer_code
     where r.company_id = co.id and r.doc_type = 'sale' and r.doc_date between p_from and p_to and r.net > 0
  ), cash as (
    select i.cashier_id, i.branch_id, count(*) as n, count(*) filter (where i.status = 'confirmed') as ok,
           count(*) filter (where i.status = 'rejected') as bad, coalesce(sum(coalesce(i.matched_amount, i.amount)) filter (where i.status <> 'rejected'), 0) as amount
      from public.invoices i where i.company_id = co.id and i.invoice_date between p_from and p_to group by 1, 2
  ), members as (
    select distinct l.customer_id from public.points_ledger l where l.company_id = co.id
  ), bal as (
    select b.* from members m, lateral private.balance(m.customer_id, co.id) b
  )
  select jsonb_build_object(
    'coverage', jsonb_build_object(
      'invoices', (select count(*) from sales), 'linked', (select count(*) from sales where linked),
      'amount', (select coalesce(sum(net), 0) from sales), 'linked_amount', (select coalesce(sum(net), 0) from sales where linked),
      'report_days', (select count(distinct doc_date) from sales)),
    'by_branch', coalesce((select jsonb_agg(x order by x->>'branch') from (
        select jsonb_build_object('branch', branch, 'invoices', count(*), 'linked', count(*) filter (where linked),
                                  'amount', sum(net), 'linked_amount', coalesce(sum(net) filter (where linked), 0)) x
          from sales group by branch) q), '[]'::jsonb),
    'by_day', coalesce((select jsonb_agg(x order by x->>'day') from (
        select jsonb_build_object('day', doc_date, 'invoices', count(*), 'linked', count(*) filter (where linked),
                                  'amount', sum(net), 'linked_amount', coalesce(sum(net) filter (where linked), 0)) x
          from sales group by doc_date) q), '[]'::jsonb),
    'cashiers', coalesce((select jsonb_agg(jsonb_build_object('email', u.email, 'name', st.full_name, 'branch', b.name, 'role', st.role,
                              'registered', c.n, 'confirmed', c.ok, 'rejected', c.bad, 'amount', c.amount,
                              'branch_sales', (select count(*) from sales s where s.branch_id = c.branch_id)) order by c.n desc)
                           from cash c left join auth.users u on u.id = c.cashier_id left join public.staff st on st.user_id = c.cashier_id
                           left join public.branches b on b.id = c.branch_id), '[]'::jsonb),
    'customers', jsonb_build_object(
      'total', (select count(*) from members),
      'new', (select count(*) from public.customers c where c.id in (select customer_id from members)
               and (c.created_at at time zone 'Asia/Riyadh')::date between p_from and p_to),
      'with_app', (select count(*) from public.customers c where c.id in (select customer_id from members) and c.user_id is not null),
      'new_by_day', coalesce((select jsonb_agg(x order by x->>'day') from (
          select jsonb_build_object('day', (c.created_at at time zone 'Asia/Riyadh')::date, 'n', count(*)) x
            from public.customers c where c.id in (select customer_id from members)
             and (c.created_at at time zone 'Asia/Riyadh')::date between p_from and p_to group by (c.created_at at time zone 'Asia/Riyadh')::date) q), '[]'::jsonb),
      'top', coalesce((select jsonb_agg(x) from (
          select jsonb_build_object('phone', c.phone, 'name', c.full_name, 'invoices', count(*), 'amount', sum(coalesce(i.matched_amount, i.amount, 0))) x
            from public.invoices i join public.customers c on c.id = i.customer_id
           where i.company_id = co.id and i.status in ('pending', 'confirmed') and i.invoice_date between p_from and p_to
           group by c.id order by sum(coalesce(i.matched_amount, i.amount, 0)) desc limit 10) q), '[]'::jsonb),
      'inactive', coalesce((select jsonb_agg(x) from (
          select jsonb_build_object('phone', c.phone, 'name', c.full_name, 'last', max(i.invoice_date), 'amount', sum(coalesce(i.matched_amount, i.amount, 0))) x
            from public.invoices i join public.customers c on c.id = i.customer_id
           where i.company_id = co.id and i.status = 'confirmed'
           group by c.id having max(i.invoice_date) < (now() at time zone 'Asia/Riyadh')::date - 60
           order by sum(coalesce(i.matched_amount, i.amount, 0)) desc limit 20) q), '[]'::jsonb)),
    'liability', jsonb_build_object(
      'available', (select coalesce(sum(greatest(available, 0)), 0) from bal),
      'held', (select coalesce(sum(held), 0) from bal), 'pending', (select coalesce(sum(pending), 0) from bal),
      'points_per_sar', co.points_per_sar),
    'activity', jsonb_build_object(
      'discounts', (select count(*) from public.redemptions where company_id = co.id and status = 'used' and gift_items is null
                     and (used_at at time zone 'Asia/Riyadh')::date between p_from and p_to),
      'discount_sar', (select coalesce(sum(value_sar), 0) from public.redemptions where company_id = co.id and status = 'used' and gift_items is null
                     and (used_at at time zone 'Asia/Riyadh')::date between p_from and p_to),
      'gifts', (select count(*) from public.redemptions where company_id = co.id and status = 'used' and gift_items is not null
                     and (used_at at time zone 'Asia/Riyadh')::date between p_from and p_to),
      'gift_points', (select coalesce(sum(points), 0) from public.redemptions where company_id = co.id and status = 'used' and gift_items is not null
                     and (used_at at time zone 'Asia/Riyadh')::date between p_from and p_to),
      'returns', (select count(*) from public.returns where company_id = co.id and coalesce(return_date, created_at::date) between p_from and p_to),
      'return_points', (select coalesce(sum(points), 0) from public.returns where company_id = co.id and coalesce(return_date, created_at::date) between p_from and p_to)),
    'last_upload', (select max(to_date) from public.report_uploads where company_id = co.id and doc_type = 'sale')
  ) into res;
  return res;
end $$;

-- ---------- customers ----------
create or replace function public.admin_customer(p_company_code text, p_phone text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies; c public.customers; b record;
begin
  co := private.admin_company(p_company_code);
  select * into c from public.customers where phone = private.normalize_phone(p_phone);
  if c.id is null then raise exception 'مفيش عميل بالرقم ده' using errcode = 'P0001'; end if;
  select * into b from private.balance(c.id, co.id);
  return jsonb_build_object(
    'phone', c.phone, 'name', c.full_name, 'created_at', c.created_at, 'has_app', c.user_id is not null,
    'frozen', coalesce((select frozen from public.customer_flags where company_id = co.id and customer_id = c.id), false),
    'frozen_reason', (select reason from public.customer_flags where company_id = co.id and customer_id = c.id),
    'available', b.available, 'held', b.held, 'pending', b.pending, 'next_release', b.next_release,
    'invoices', coalesce((select jsonb_agg(jsonb_build_object('no', i.invoice_no, 'date', i.invoice_date, 'amount', coalesce(i.matched_amount, i.amount),
                              'status', i.status, 'reason', i.status_reason, 'branch', br.name) order by i.created_at desc)
                           from (select * from public.invoices where company_id = co.id and customer_id = c.id order by created_at desc limit 50) i
                           left join public.branches br on br.id = i.branch_id), '[]'::jsonb),
    'ledger', coalesce((select jsonb_agg(jsonb_build_object('at', l.created_at, 'type', l.type, 'points', l.points, 'status', l.status, 'note', l.note,
                              'release', private.release_date(l)) order by l.created_at desc)
                         from (select * from public.points_ledger where company_id = co.id and customer_id = c.id order by created_at desc limit 100) l), '[]'::jsonb));
end $$;

create or replace function public.admin_adjust_points(p_company_code text, p_phone text, p_points integer, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; c public.customers; v_reason text := nullif(trim(p_reason), '');
begin
  co := private.admin_company(p_company_code);
  select * into c from public.customers where phone = private.normalize_phone(p_phone);
  if c.id is null then raise exception 'مفيش عميل بالرقم ده' using errcode = 'P0001'; end if;
  if p_points is null or p_points = 0 or abs(p_points) > 500 then raise exception 'التعديل لازم يكون من 1 لـ 500 نقطة (زيادة أو خصم)' using errcode = 'P0001'; end if;
  if v_reason is null or length(v_reason) < 5 then raise exception 'اكتب سبب التعديل' using errcode = 'P0001'; end if;
  insert into public.points_ledger (company_id, customer_id, type, points, status, note, created_by)
  values (co.id, c.id, 'adjust', p_points, 'confirmed', 'تعديل من الإدارة: ' || left(v_reason, 150), auth.uid());
  perform private.audit('points_adjusted', co.id, 'customer', c.id::text, jsonb_build_object('phone', c.phone, 'points', p_points, 'reason', v_reason));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_freeze_customer(p_company_code text, p_phone text, p_frozen boolean, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; c public.customers; v_reason text := nullif(trim(p_reason), ''); r public.redemptions;
begin
  co := private.admin_company(p_company_code);
  select * into c from public.customers where phone = private.normalize_phone(p_phone);
  if c.id is null then raise exception 'مفيش عميل بالرقم ده' using errcode = 'P0001'; end if;
  if p_frozen and v_reason is null then raise exception 'اكتب سبب الإيقاف' using errcode = 'P0001'; end if;
  insert into public.customer_flags (company_id, customer_id, frozen, reason, updated_by, updated_at)
  values (co.id, c.id, p_frozen, v_reason, auth.uid(), now())
  on conflict (company_id, customer_id) do update set frozen = excluded.frozen, reason = excluded.reason, updated_by = excluded.updated_by, updated_at = now();
  if p_frozen then
    for r in select * from public.redemptions where customer_id = c.id and company_id = co.id and status = 'issued' for update loop
      update public.redemptions set status = 'cancelled' where id = r.id;
      update public.points_ledger set status = 'void' where redemption_id = r.id and status = 'pending';
    end loop;
  end if;
  perform private.audit(case when p_frozen then 'customer_frozen' else 'customer_unfrozen' end, co.id, 'customer', c.id::text,
    jsonb_build_object('phone', c.phone, 'reason', v_reason));
  return jsonb_build_object('frozen', p_frozen);
end $$;

-- cashier cannot use a code of a frozen customer either
do $$
declare d text; f text;
begin
  foreach f in array array['public.cashier_use_redemption(text,numeric,text)', 'public.cashier_use_gift(text,jsonb,text)'] loop
    select pg_get_functiondef(f::regprocedure) into d;
    if position('assert_not_frozen' in d) = 0 then
      d := replace(d, '  if r.status <> ''issued'' or r.expires_at < now() then',
                      '  perform private.assert_not_frozen(r.customer_id, r.company_id);' || chr(10) || '  if r.status <> ''issued'' or r.expires_at < now() then');
      execute d;
    end if;
  end loop;
end $$;

-- ---------- rules, gifts, blocked phones ----------
create or replace function public.admin_settings(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  co := private.admin_company(p_company_code);
  return jsonb_build_object(
    'rules', jsonb_build_object('sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar, 'min_redeem_points', co.min_redeem_points,
                                'hold_days', co.hold_days, 'welcome_points', co.welcome_points, 'redeem_code_minutes', co.redeem_code_minutes),
    'rewards', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'name_en', name_en, 'points', points, 'active', active, 'sort_order', sort_order)
                           order by sort_order, points) from public.rewards where company_id = co.id), '[]'::jsonb),
    'blocked', coalesce((select jsonb_agg(jsonb_build_object('phone', phone, 'reason', reason, 'created_at', created_at) order by created_at)
                           from public.blocked_phones where company_id = co.id), '[]'::jsonb));
end $$;

create or replace function public.admin_update_rules(p_company_code text, p_rules jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; v jsonb := coalesce(p_rules, '{}'::jsonb);
        a numeric; b numeric; m int; h int; w int; cm int;
begin
  co := private.admin_company(p_company_code);
  a := coalesce((v->>'sar_per_point')::numeric, co.sar_per_point);
  b := coalesce((v->>'points_per_sar')::numeric, co.points_per_sar);
  m := coalesce((v->>'min_redeem_points')::int, co.min_redeem_points);
  h := coalesce((v->>'hold_days')::int, co.hold_days);
  w := coalesce((v->>'welcome_points')::int, co.welcome_points);
  cm := coalesce((v->>'redeem_code_minutes')::int, co.redeem_code_minutes);
  if a not between 1 and 100 or b not between 1 and 100 then raise exception 'نسب النقاط لازم بين 1 و100' using errcode = 'P0001'; end if;
  if m not between 10 and 5000 then raise exception 'أقل استبدال لازم بين 10 و5000 نقطة' using errcode = 'P0001'; end if;
  if h not between 0 and 60 then raise exception 'فترة الاسترجاع لازم بين 0 و60 يوم' using errcode = 'P0001'; end if;
  if w not between 0 and 1000 then raise exception 'هدية الترحيب لازم بين 0 و1000 نقطة' using errcode = 'P0001'; end if;
  if cm not between 1 and 15 then raise exception 'مدة الكود لازم بين 1 و15 دقيقة' using errcode = 'P0001'; end if;
  update public.companies set sar_per_point = a, points_per_sar = b, min_redeem_points = m, hold_days = h, welcome_points = w, redeem_code_minutes = cm
   where id = co.id;
  perform private.audit('rules_updated', co.id, 'company', co.code,
    jsonb_build_object('before', jsonb_build_object('sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar, 'min_redeem_points', co.min_redeem_points,
                         'hold_days', co.hold_days, 'welcome_points', co.welcome_points, 'redeem_code_minutes', co.redeem_code_minutes),
                       'after', jsonb_build_object('sar_per_point', a, 'points_per_sar', b, 'min_redeem_points', m, 'hold_days', h, 'welcome_points', w, 'redeem_code_minutes', cm)));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_save_reward(p_company_code text, p_id uuid, p_name text, p_name_en text, p_points integer, p_active boolean, p_sort integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; v_id uuid;
begin
  co := private.admin_company(p_company_code);
  if nullif(trim(p_name), '') is null then raise exception 'اكتب اسم الهدية' using errcode = 'P0001'; end if;
  if p_points is null or p_points not between 10 and 100000 then raise exception 'نقاط الهدية غير صحيحة' using errcode = 'P0001'; end if;
  if p_id is null then
    insert into public.rewards (company_id, name, name_en, points, active, sort_order)
    values (co.id, trim(p_name), nullif(trim(p_name_en), ''), p_points, coalesce(p_active, true), coalesce(p_sort, 0)) returning id into v_id;
  else
    update public.rewards set name = trim(p_name), name_en = nullif(trim(p_name_en), ''), points = p_points,
           active = coalesce(p_active, active), sort_order = coalesce(p_sort, sort_order)
     where id = p_id and company_id = co.id returning id into v_id;
    if v_id is null then raise exception 'الهدية مش موجودة' using errcode = 'P0001'; end if;
  end if;
  perform private.audit('reward_saved', co.id, 'reward', v_id::text, jsonb_build_object('name', p_name, 'points', p_points, 'active', p_active));
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.admin_blocked_phone(p_company_code text, p_phone text, p_reason text, p_add boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; ph text;
begin
  co := private.admin_company(p_company_code);
  ph := private.normalize_phone(p_phone);
  if p_add then
    insert into public.blocked_phones (company_id, phone, reason, created_by) values (co.id, ph, nullif(trim(p_reason), ''), auth.uid())
    on conflict do nothing;
  else
    delete from public.blocked_phones where company_id = co.id and phone = ph;
  end if;
  perform private.audit(case when p_add then 'phone_blocked' else 'phone_unblocked' end, co.id, 'phone', ph, jsonb_build_object('reason', p_reason));
  return jsonb_build_object('phone', ph);
end $$;

-- ---------- staff ----------
create or replace function public.admin_staff(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  co := private.admin_company(p_company_code);
  return jsonb_build_object(
    'staff', coalesce((select jsonb_agg(jsonb_build_object('user_id', s.user_id, 'email', u.email, 'name', s.full_name, 'role', s.role, 'active', s.active,
                         'branch_code', b.code, 'branch', b.name, 'last_sign_in', u.last_sign_in_at) order by s.role, b.code)
                       from public.staff s join auth.users u on u.id = s.user_id left join public.branches b on b.id = s.branch_id
                      where s.company_id = co.id), '[]'::jsonb),
    'branches', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'name', name) order by code) from public.branches where company_id = co.id and active), '[]'::jsonb));
end $$;

-- link an existing login (made in Supabase Authentication) as staff, or change an existing staff member
create or replace function public.admin_set_staff(p_company_code text, p_email text, p_role text, p_branch_code text, p_active boolean, p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; uid uuid; br public.branches; cur public.staff;
begin
  co := private.admin_company(p_company_code);
  if p_role not in ('cashier', 'branch_manager', 'auditor') then raise exception 'الدور لازم كاشير أو مشرف فرع أو مراجع' using errcode = 'P0001'; end if;
  select id into uid from auth.users where lower(email) = lower(trim(p_email));
  if uid is null then raise exception 'الإيميل ده مالوش حساب. اعمله الأول من Supabase (Authentication)' using errcode = 'P0001'; end if;
  if uid = auth.uid() then raise exception 'مينفعش تعدّل حسابك انت' using errcode = 'P0001'; end if;
  if exists (select 1 from public.customers where user_id = uid) then raise exception 'الإيميل ده حساب عميل، مينفعش يبقى موظف' using errcode = 'P0001'; end if;
  select * into cur from public.staff where user_id = uid;
  if cur.user_id is not null and (cur.company_id <> co.id or cur.role in ('company_admin', 'super_admin')) then
    raise exception 'الحساب ده تبع شركة تانية أو أدمن' using errcode = 'P0001';
  end if;
  if p_role in ('cashier', 'branch_manager') then
    select * into br from public.branches where company_id = co.id and code = upper(trim(p_branch_code));
    if br.id is null then raise exception 'اختار الفرع' using errcode = 'P0001'; end if;
  end if;
  insert into public.staff (user_id, company_id, branch_id, role, full_name, active)
  values (uid, co.id, br.id, p_role::public.staff_role, nullif(trim(p_name), ''), coalesce(p_active, true))
  on conflict (user_id) do update set branch_id = excluded.branch_id, role = excluded.role,
         full_name = coalesce(excluded.full_name, public.staff.full_name), active = excluded.active;
  perform private.audit('staff_saved', co.id, 'staff', uid::text,
    jsonb_build_object('email', p_email, 'role', p_role, 'branch', p_branch_code, 'active', p_active));
  return jsonb_build_object('ok', true);
end $$;

-- ---------- audit ----------
create or replace function public.admin_audit(p_company_code text, p_limit integer)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  co := private.admin_company(p_company_code);
  return coalesce((select jsonb_agg(jsonb_build_object('at', a.at, 'action', a.action, 'who', u.email, 'entity', a.entity, 'data', a.data) order by a.at desc)
                     from (select * from public.audit_log where company_id = co.id order by at desc limit least(coalesce(p_limit, 200), 1000)) a
                     left join auth.users u on u.id = a.actor), '[]'::jsonb);
end $$;

do $$
declare f text;
begin
  foreach f in array array['public.admin_dashboard(text,date,date)', 'public.admin_customer(text,text)', 'public.admin_adjust_points(text,text,integer,text)',
                           'public.admin_freeze_customer(text,text,boolean,text)', 'public.admin_settings(text)', 'public.admin_update_rules(text,jsonb)',
                           'public.admin_save_reward(text,uuid,text,text,integer,boolean,integer)', 'public.admin_blocked_phone(text,text,text,boolean)',
                           'public.admin_staff(text)', 'public.admin_set_staff(text,text,text,text,boolean,text)', 'public.admin_audit(text,integer)'] loop
    execute 'revoke all on function ' || f || ' from public, anon';
    execute 'grant execute on function ' || f || ' to authenticated';
  end loop;
end $$;
revoke all on function private.admin_company(text) from public, anon, authenticated;
revoke all on function private.assert_not_frozen(uuid, uuid) from public, anon, authenticated;

-- the Addlast admin login
insert into public.staff (user_id, company_id, branch_id, role, full_name, active)
select u.id, c.id, null, 'company_admin', 'أدمن ادلاست', true
  from auth.users u, public.companies c
 where u.email = 'addlast.admin@ikaf.net' and c.code = 'ADLAST'
on conflict (user_id) do update set role = 'company_admin', company_id = excluded.company_id, branch_id = null, active = true;
