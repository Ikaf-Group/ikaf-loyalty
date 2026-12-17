-- Returns: the cashier records a return against the original invoice and its points come off at once.
-- The returns report from Al-Motakamel has no column for the original invoice, so a return that the
-- cashier did not record is caught from the report and the reviewer links it to the invoice.

-- uploads remember which kind of report they were, so a returns file never counts as sales coverage
alter table public.report_uploads add column if not exists doc_type text not null default 'sale' check (doc_type in ('sale', 'return'));

create table if not exists public.returns (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id),
  branch_id uuid references public.branches(id),
  return_book text not null,
  return_no text not null,
  return_date date,
  amount numeric(12,2),
  invoice_id uuid references public.invoices(id),
  customer_id uuid references public.customers(id),
  points integer not null default 0,
  source text not null check (source in ('cashier', 'reviewer')),
  status text not null default 'recorded' check (status in ('recorded', 'matched', 'flagged', 'no_points')),
  match_note text,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  unique (company_id, return_book, return_no)
);
alter table public.returns enable row level security;
drop policy if exists returns_staff_read on public.returns;
create policy returns_staff_read on public.returns for select to authenticated
  using (private.can_review(company_id)
         or exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active and s.branch_id = returns.branch_id));
grant select on public.returns to authenticated;

-- a return's points (and any adjustment tied to an invoice) follow the invoice's unlock day
create or replace function private.release_date(p_ledger public.points_ledger) returns date
language sql stable security definer set search_path = '' as $$
  select case
    when p_ledger.type in ('earn', 'reverse', 'adjust') and p_ledger.invoice_id is not null then
      (select i.invoice_date + c.hold_days from public.invoices i join public.companies c on c.id = i.company_id where i.id = p_ledger.invoice_id)
    when p_ledger.type = 'bonus' then
      (select min(i.invoice_date) + max(c.hold_days) from public.invoices i join public.companies c on c.id = i.company_id
        where i.customer_id = p_ledger.customer_id and i.company_id = p_ledger.company_id and i.status = 'confirmed')
    else null end
$$;

-- held = points tied to an invoice still inside its return window (a return inside the window only lowers held)
create or replace function private.balance(p_customer uuid, p_company uuid)
returns table(available integer, pending integer, confirmed_total integer, held integer, next_release date)
language sql stable security definer set search_path = '' as $$
  with l as (
    select x.points, x.status, private.release_date(x) as rel
      from public.points_ledger x where x.customer_id = p_customer and x.company_id = p_company
  ), today as (select (now() at time zone 'Asia/Riyadh')::date as d)
  select
    coalesce(sum(points) filter (where (status = 'confirmed' and (rel is null or rel <= (select d from today)))
                                    or (status = 'pending' and points < 0)), 0)::int,
    coalesce(sum(points) filter (where status = 'pending' and points > 0), 0)::int,
    coalesce(sum(points) filter (where status = 'confirmed'), 0)::int,
    greatest(coalesce(sum(points) filter (where status = 'confirmed' and rel > (select d from today)), 0), 0)::int,
    min(rel) filter (where status = 'confirmed' and points > 0 and rel > (select d from today))
  from l
$$;
revoke all on function private.balance(uuid, uuid) from public, anon, authenticated;

-- points that a return of p_amount on this invoice takes back, never more than the invoice still holds
create or replace function private.apply_return(p_invoice uuid, p_amount numeric, p_ret uuid, p_note text) returns integer
language plpgsql security definer set search_path = '' as $$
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
  return pts;
end $$;
revoke all on function private.apply_return(uuid, numeric, uuid, text) from public, anon, authenticated;

-- cashier: original invoice number + return document number + returned amount (net, with VAT)
create or replace function public.cashier_register_return(p_invoice_no text, p_return_no text, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.staff; br public.branches; i public.invoices; r public.returns; pts int; ph text;
        v_no text := nullif(trim(p_invoice_no), ''); v_ret text := nullif(trim(p_return_no), '');
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  select * into br from public.branches where id = s.branch_id;
  if br.book_no is null then raise exception 'الفرع ده مالوش رقم دفتر' using errcode = 'P0001'; end if;
  if v_no is null or v_no !~ '^\d{1,12}$' then raise exception 'اكتب رقم الفاتورة الأصلية' using errcode = 'P0001'; end if;
  if v_ret is null or v_ret !~ '^\d{1,12}$' then raise exception 'اكتب رقم مستند المرتجع' using errcode = 'P0001'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000 then raise exception 'مبلغ المرتجع غير صحيح' using errcode = 'P0001'; end if;
  if exists (select 1 from public.returns where company_id = s.company_id and return_book = br.book_no and return_no = v_ret) then
    raise exception 'المرتجع ده متسجل قبل كده' using errcode = 'P0001';
  end if;

  select * into i from public.invoices where company_id = s.company_id and pos_no = br.book_no and invoice_no = v_no;
  if i.id is null then
    insert into public.returns (company_id, branch_id, return_book, return_no, return_date, amount, source, status, match_note, created_by)
    values (s.company_id, s.branch_id, br.book_no, v_ret, (now() at time zone 'Asia/Riyadh')::date, round(p_amount, 2), 'cashier', 'no_points',
            'الفاتورة ' || v_no || ' مش مسجلة على نقاط', auth.uid());
    return jsonb_build_object('registered', false, 'invoice_no', v_no);
  end if;
  if p_amount > coalesce(i.matched_amount, i.amount, p_amount) + 1 then
    raise exception 'مبلغ المرتجع أكبر من مبلغ الفاتورة (%)', coalesce(i.matched_amount, i.amount) using errcode = 'P0001';
  end if;

  insert into public.returns (company_id, branch_id, return_book, return_no, return_date, amount, invoice_id, customer_id, source, created_by)
  values (s.company_id, s.branch_id, br.book_no, v_ret, (now() at time zone 'Asia/Riyadh')::date, round(p_amount, 2), i.id, i.customer_id, 'cashier', auth.uid())
  returning * into r;
  pts := private.apply_return(i.id, p_amount, r.id, 'مرتجع ' || v_ret || ' على فاتورة ' || v_no);
  select phone into ph from public.customers where id = i.customer_id;
  perform private.audit('return_registered', s.company_id, 'return', r.id::text,
    jsonb_build_object('invoice_no', v_no, 'return_no', v_ret, 'amount', p_amount, 'points', pts, 'branch', s.branch_id));
  return jsonb_build_object('registered', true, 'invoice_no', v_no, 'return_no', v_ret, 'points', pts, 'phone_last3', right(ph, 3));
end $$;

-- if an invoice is rejected after a return was taken off it, give those points back
create or replace function private.decide_invoice(p_invoice uuid, p_confirm boolean, p_matched numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices; co public.companies; base numeric; pts int; cur int; reason text := p_reason; taken int;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null or i.status <> 'pending' then return; end if;
  select * into co from public.companies where id = i.company_id;

  if not p_confirm then
    update public.invoices set status = 'rejected', matched_amount = p_matched, status_reason = reason, reviewed_at = now() where id = i.id;
    update public.points_ledger set status = 'void' where invoice_id = i.id and status = 'pending';
    select coalesce(-sum(points), 0) into taken from public.points_ledger where invoice_id = i.id and type = 'reverse' and status = 'confirmed';
    if taken > 0 then
      insert into public.points_ledger (company_id, customer_id, type, points, status, invoice_id, note)
      values (i.company_id, i.customer_id, 'adjust', taken, 'confirmed', i.id, 'إلغاء خصم مرتجع لأن الفاتورة اترفضت');
    end if;
  else
    base := coalesce(p_matched, i.amount);
    if base is null then raise exception 'لازم مبلغ الفاتورة علشان النقاط تتحسب' using errcode = 'P0001'; end if;
    pts := floor(base / co.sar_per_point)::int;
    select coalesce(sum(points), 0) into cur from public.points_ledger where invoice_id = i.id and status = 'pending' and type = 'earn';

    if i.amount is not null and p_matched is not null and abs(i.amount - p_matched) > 1 then
      reason := 'اتعدل المبلغ من ' || i.amount || ' إلى ' || p_matched || ' حسب التقرير';
    elsif i.amount is null and p_matched is not null then
      reason := coalesce(reason, 'مطابقة مع التقرير') || ' (المبلغ من التقرير)';
    end if;

    if cur = pts and exists (select 1 from public.points_ledger where invoice_id = i.id and status = 'pending' and type = 'earn') then
      update public.points_ledger set status = 'confirmed' where invoice_id = i.id and status = 'pending' and type = 'earn';
    else
      update public.points_ledger set status = 'void' where invoice_id = i.id and status = 'pending' and type = 'earn';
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

-- match recorded returns with the returns report; called after each upload
create or replace function private.reconcile_returns(p_company uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r record; x public.sales_report_rows; ok int := 0; bad int := 0; open int;
begin
  for r in select * from public.returns where company_id = p_company and status = 'recorded' loop
    x := null;
    select * into x from public.sales_report_rows where company_id = p_company and doc_type = 'return'
       and book_no = r.return_book and doc_no = r.return_no;
    if x.doc_no is not null then
      update public.returns set status = 'matched', return_date = x.doc_date,
             match_note = case when abs(x.net - r.amount) > 1 then 'المبلغ في التقرير ' || x.net || ' والكاشير كتب ' || r.amount else 'موجود في تقرير المرتجعات' end
       where id = r.id;
      ok := ok + 1;
    elsif exists (select 1 from public.report_uploads u where u.company_id = p_company and u.doc_type = 'return'
                   and r.created_at::date between u.from_date and u.to_date + 1) then
      update public.returns set status = 'flagged', match_note = 'رقم المرتجع مش موجود في تقرير المرتجعات' where id = r.id;
      bad := bad + 1;
    end if;
  end loop;
  select count(*) into open from private.unlinked_returns(p_company);
  return jsonb_build_object('returns_matched', ok, 'returns_flagged', bad, 'returns_unlinked', open);
end $$;

-- returns in the report that nobody recorded, from the day the program started, with likely invoices
create or replace function private.unlinked_returns(p_company uuid)
returns table(book_no text, doc_no text, doc_date date, net numeric, customer_name text, suggestions jsonb)
language sql stable security definer set search_path = '' as $$
  select x.book_no, x.doc_no, x.doc_date, x.net, x.customer_name,
         coalesce((select jsonb_agg(jsonb_build_object('invoice_id', i.id, 'invoice_no', i.invoice_no, 'invoice_date', i.invoice_date,
                                                       'amount', coalesce(i.matched_amount, i.amount), 'phone_last3', right(c.phone, 3))
                                    order by abs(coalesce(i.matched_amount, i.amount, 0) - x.net), i.invoice_date desc)
                     from public.invoices i join public.customers c on c.id = i.customer_id
                    where i.company_id = p_company and i.pos_no = x.book_no and i.status in ('pending', 'confirmed')
                      and i.invoice_date between x.doc_date - 30 and x.doc_date
                      and coalesce(i.matched_amount, i.amount, x.net) >= x.net - 1), '[]'::jsonb)
    from public.sales_report_rows x
   where x.company_id = p_company and x.doc_type = 'return'
     and x.doc_date >= coalesce((select min(invoice_date) from public.invoices where company_id = p_company), 'infinity'::date)
     and not exists (select 1 from public.returns t where t.company_id = p_company and t.return_book = x.book_no and t.return_no = x.doc_no)
$$;
revoke all on function private.unlinked_returns(uuid) from public, anon, authenticated;
revoke all on function private.reconcile_returns(uuid) from public, anon, authenticated;

create or replace function public.review_returns(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies;
begin
  select * into co from public.companies where code = upper(trim(p_company_code));
  if co.id is null or not private.can_review(co.id) then raise exception 'مش مسموحلك' using errcode = '42501'; end if;
  return jsonb_build_object(
    'unlinked', coalesce((select jsonb_agg(to_jsonb(u) order by u.doc_date desc) from private.unlinked_returns(co.id) u), '[]'::jsonb),
    'recorded', coalesce((select jsonb_agg(jsonb_build_object('return_no', t.return_no, 'return_date', t.return_date, 'amount', t.amount,
                              'points', t.points, 'status', t.status, 'note', t.match_note, 'source', t.source, 'branch', b.name,
                              'invoice_no', i.invoice_no, 'created_at', t.created_at) order by t.created_at desc)
                           from (select * from public.returns where company_id = co.id order by created_at desc limit 200) t
                           left join public.branches b on b.id = t.branch_id left join public.invoices i on i.id = t.invoice_id), '[]'::jsonb));
end $$;

-- reviewer links a report return to an invoice (points come off), or marks it as not on the program
create or replace function public.review_link_return(p_company_code text, p_book text, p_doc_no text, p_invoice_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; x public.sales_report_rows; i public.invoices; r public.returns; pts int := 0;
begin
  select * into co from public.companies where code = upper(trim(p_company_code));
  if co.id is null or not private.can_review(co.id) then raise exception 'مش مسموحلك' using errcode = '42501'; end if;
  select * into x from public.sales_report_rows where company_id = co.id and doc_type = 'return' and book_no = p_book and doc_no = p_doc_no;
  if x.doc_no is null then raise exception 'المرتجع مش موجود في التقرير' using errcode = 'P0001'; end if;
  if exists (select 1 from public.returns where company_id = co.id and return_book = p_book and return_no = p_doc_no) then
    raise exception 'المرتجع ده متسجل قبل كده' using errcode = 'P0001';
  end if;
  if p_invoice_id is not null then
    select * into i from public.invoices where id = p_invoice_id and company_id = co.id and pos_no = p_book;
    if i.id is null then raise exception 'الفاتورة مش من نفس الفرع' using errcode = 'P0001'; end if;
  end if;
  insert into public.returns (company_id, branch_id, return_book, return_no, return_date, amount, invoice_id, customer_id, source, status, match_note, created_by)
  values (co.id, (select id from public.branches where company_id = co.id and book_no = p_book limit 1), p_book, p_doc_no, x.doc_date, x.net,
          i.id, i.customer_id, 'reviewer', case when i.id is null then 'no_points' else 'matched' end,
          case when i.id is null then 'المراجع: مش على فاتورة عليها نقاط' else 'المراجع ربطه بفاتورة ' || i.invoice_no end, auth.uid())
  returning * into r;
  if i.id is not null then
    pts := private.apply_return(i.id, x.net, r.id, 'مرتجع ' || p_doc_no || ' على فاتورة ' || i.invoice_no);
  end if;
  perform private.audit('return_linked', co.id, 'return', r.id::text, jsonb_build_object('return_no', p_doc_no, 'invoice', i.invoice_no, 'points', pts));
  return jsonb_build_object('points', pts);
end $$;

-- the import keeps the kind of report (sales, returns, or a combined file with both), and runs the returns check.
-- rows carry "type"; the final call may carry [{"kinds": ["sale","return"]}] to say which kinds this file held.
create or replace function public.import_sales_report(p_company_code text, p_from date, p_to date, p_rows jsonb, p_final boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; n int; res jsonb; up_id uuid; v_kinds text[]; k text;
begin
  select * into co from public.companies where code = upper(trim(p_company_code));
  if co.id is null or not private.can_review(co.id) then raise exception 'مش مسموحلك' using errcode = '42501'; end if;
  if p_from is null or p_to is null or p_from > p_to then raise exception 'فترة التقرير غير صحيحة' using errcode = 'P0001'; end if;

  insert into public.sales_report_rows as t (company_id, doc_type, book_no, doc_no, doc_date, customer_code, customer_name,
                                             gross, vat, discount, net, uploaded_by)
  select co.id, case when x->>'type' = 'return' then 'return' else 'sale' end, x->>'book', x->>'no', (x->>'date')::date, x->>'cust', x->>'name',
         (x->>'gross')::numeric, (x->>'vat')::numeric, coalesce((x->>'disc')::numeric, 0), (x->>'net')::numeric, auth.uid()
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) x
   where x->>'book' ~ '^\d+$' and x->>'no' ~ '^\d+$' and (x->>'date') is not null and (x->>'net') is not null
  on conflict (company_id, doc_type, book_no, doc_no) do update
    set doc_date = excluded.doc_date, customer_code = excluded.customer_code, customer_name = excluded.customer_name,
        gross = excluded.gross, vat = excluded.vat, discount = excluded.discount, net = excluded.net,
        uploaded_by = excluded.uploaded_by, uploaded_at = now();
  get diagnostics n = row_count;

  if not p_final then return jsonb_build_object('rows', n); end if;

  select array_agg(distinct v) into v_kinds from (
    select jsonb_array_elements_text(x->'kinds') as v from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) x where x ? 'kinds'
    union all
    select case when x->>'type' = 'return' then 'return' else 'sale' end from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) x where x ? 'book'
  ) q where v in ('sale', 'return');
  if v_kinds is null then v_kinds := array['sale']; end if;

  foreach k in array v_kinds loop
    insert into public.report_uploads (company_id, from_date, to_date, rows_count, uploaded_by, doc_type)
    values (co.id, p_from, p_to, (select count(*) from public.sales_report_rows where company_id = co.id and doc_type = k and doc_date between p_from and p_to),
            auth.uid(), k)
    returning id into up_id;
  end loop;
  res := private.reconcile(co.id) || private.reconcile_returns(co.id);
  update public.report_uploads set result = res where company_id = co.id and uploaded_by = auth.uid() and result is null and created_at > now() - interval '1 minute';
  perform private.audit('report_uploaded', co.id, 'report', array_to_string(v_kinds, '+') || ' ' || p_from::text || '..' || p_to::text, res);
  return res || jsonb_build_object('rows', n, 'kinds', to_jsonb(v_kinds));
end $$;

-- sales coverage only counts sales uploads
do $$
declare d text;
begin
  select pg_get_functiondef('private.reconcile(uuid)'::regprocedure) into d;
  d := replace(d, 'from public.report_uploads u where u.company_id = p_company and', 'from public.report_uploads u where u.company_id = p_company and u.doc_type = ''sale'' and');
  d := replace(d, 'from public.report_uploads u where u.company_id = p_company' || chr(10), 'from public.report_uploads u where u.company_id = p_company and u.doc_type = ''sale''' || chr(10));
  execute d;
end $$;

revoke all on function public.cashier_register_return(text, text, numeric) from public, anon;
revoke all on function public.review_returns(text) from public, anon;
revoke all on function public.review_link_return(text, text, text, uuid) from public, anon;
grant execute on function public.cashier_register_return(text, text, numeric) to authenticated;
grant execute on function public.review_returns(text) to authenticated;
grant execute on function public.review_link_return(text, text, text, uuid) to authenticated;
