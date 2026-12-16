-- ============================================================
-- ikaf-loyalty : nightly reconciliation against the POS sales report
-- report = "يومية المبيعات والمرتجعات - نشاط" from Al-Motakamel
-- key   = book number (رقم الدفتر, printed next to the invoice no) + document number
-- ============================================================

-- branch <-> report mapping
alter table public.branches add column if not exists book_no text;               -- رقم الدفتر
alter table public.branches add column if not exists report_customer_code text;  -- كود العميل in the report

-- the cashier types the invoice number when applying a redemption (the report has no notes column)
alter table public.redemptions add column if not exists invoice_no text;
alter table public.redemptions add column if not exists match_note text;

-- uploaded report lines (one row per document)
create table if not exists public.sales_report_rows (
  company_id    uuid not null references public.companies(id),
  doc_type      text not null default 'sale' check (doc_type in ('sale','return')),
  book_no       text not null,
  doc_no        text not null,
  doc_date      date not null,
  customer_code text,
  customer_name text,
  gross         numeric(12,2),
  vat           numeric(12,2),
  discount      numeric(12,2) not null default 0,
  net           numeric(12,2) not null,
  uploaded_by   uuid references auth.users(id),
  uploaded_at   timestamptz not null default now(),
  primary key (company_id, doc_type, book_no, doc_no)
);

create table if not exists public.report_uploads (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid not null references public.companies(id),
  from_date   date not null,
  to_date     date not null,
  rows_count  integer not null default 0,
  result      jsonb,
  uploaded_by uuid references auth.users(id),
  created_at  timestamptz not null default now()
);

alter table public.sales_report_rows enable row level security;
alter table public.report_uploads    enable row level security;
create policy report_rows_read on public.sales_report_rows for select to authenticated using (private.can_review(company_id));
create policy uploads_read     on public.report_uploads    for select to authenticated using (private.can_review(company_id));
grant select on public.sales_report_rows, public.report_uploads to authenticated;

-- ---------- one place that confirms / rejects an invoice ----------
create or replace function private.decide_invoice(p_invoice uuid, p_confirm boolean, p_matched numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices;
begin
  select * into i from public.invoices where id = p_invoice for update;
  if i.id is null or i.status <> 'pending' then return; end if;
  update public.invoices set status = case when p_confirm then 'confirmed' else 'rejected' end::public.invoice_status,
         matched_amount = p_matched, status_reason = p_reason, reviewed_at = now()
   where id = i.id;
  update public.points_ledger set status = case when p_confirm then 'confirmed' else 'void' end::public.ledger_status
   where invoice_id = i.id and status = 'pending';
  perform private.audit(case when p_confirm then 'invoice_confirmed' else 'invoice_rejected' end,
    i.company_id, 'invoice', i.id::text, jsonb_build_object('matched', p_matched, 'reason', p_reason));
end $$;

create or replace function public.review_invoice(p_invoice uuid, p_confirm boolean, p_matched_amount numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices;
begin
  select * into i from public.invoices where id = p_invoice;
  if i.id is null or not private.can_review(i.company_id) then
    raise exception 'مش مسموحلك' using errcode = '42501';
  end if;
  if i.status <> 'pending' then raise exception 'الفاتورة اتراجعت قبل كده' using errcode = 'P0001'; end if;
  perform private.decide_invoice(i.id, p_confirm, p_matched_amount,
    coalesce(nullif(trim(p_reason), ''), case when p_confirm then 'تأكيد يدوي' else 'رفض يدوي' end));
end $$;

-- ---------- cashier: book number comes from the branch, not from the cashier ----------
create or replace function public.cashier_register_invoice(
  p_phone text, p_pos_no text, p_invoice_no text, p_invoice_date date, p_amount numeric)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.staff; co public.companies; br public.branches; ph text; cust uuid; inv uuid; pts int;
  v_pos text; v_no text := nullif(trim(p_invoice_no), '');
begin
  select * into s from private.my_staff();
  if s.user_id is null or s.role not in ('cashier','branch_manager') then
    raise exception 'الحساب ده مش حساب كاشير' using errcode = '42501';
  end if;
  select * into co from public.companies where id = s.company_id;
  if not co.active then raise exception 'برنامج النقاط مش مفعّل للشركة دي' using errcode = 'P0001'; end if;
  select * into br from public.branches where id = s.branch_id;
  if not br.active then raise exception 'الفرع ده موقوف' using errcode = 'P0001'; end if;

  v_pos := coalesce(br.book_no, nullif(trim(p_pos_no), ''));
  if v_pos is null or v_no is null then raise exception 'اكتب رقم الفاتورة' using errcode = 'P0001'; end if;
  if v_no !~ '^\d{1,12}$' or v_pos !~ '^\d{1,4}$' then
    raise exception 'رقم الفاتورة أرقام بس' using errcode = 'P0001';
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

-- ---------- cashier: redemption now records the invoice number ----------
drop function if exists public.cashier_use_redemption(text, numeric);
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

-- ---------- reviewer: upload report lines (in chunks) ----------
create or replace function public.import_sales_report(p_company_code text, p_from date, p_to date, p_rows jsonb, p_final boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; n int; res jsonb; up_id uuid;
begin
  select * into co from public.companies where code = upper(trim(p_company_code));
  if co.id is null or not private.can_review(co.id) then raise exception 'مش مسموحلك' using errcode = '42501'; end if;
  if p_from is null or p_to is null or p_from > p_to then raise exception 'فترة التقرير غير صحيحة' using errcode = 'P0001'; end if;

  insert into public.sales_report_rows as t (company_id, doc_type, book_no, doc_no, doc_date, customer_code, customer_name,
                                             gross, vat, discount, net, uploaded_by)
  select co.id, coalesce(x->>'type', 'sale'), x->>'book', x->>'no', (x->>'date')::date, x->>'cust', x->>'name',
         (x->>'gross')::numeric, (x->>'vat')::numeric, coalesce((x->>'disc')::numeric, 0), (x->>'net')::numeric, auth.uid()
    from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) x
   where x->>'book' ~ '^\d+$' and x->>'no' ~ '^\d+$' and (x->>'date') is not null and (x->>'net') is not null
  on conflict (company_id, doc_type, book_no, doc_no) do update
    set doc_date = excluded.doc_date, customer_code = excluded.customer_code, customer_name = excluded.customer_name,
        gross = excluded.gross, vat = excluded.vat, discount = excluded.discount, net = excluded.net,
        uploaded_by = excluded.uploaded_by, uploaded_at = now();
  get diagnostics n = row_count;

  if not p_final then return jsonb_build_object('rows', n); end if;

  -- record the covered period first: reconcile only decides invoices on days the report covers
  insert into public.report_uploads (company_id, from_date, to_date, rows_count, uploaded_by)
  values (co.id, p_from, p_to, (select count(*) from public.sales_report_rows where company_id = co.id and doc_date between p_from and p_to),
          auth.uid())
  returning id into up_id;
  res := private.reconcile(co.id);
  update public.report_uploads set result = res where id = up_id;
  perform private.audit('report_uploaded', co.id, 'report', p_from::text || '..' || p_to::text, res);
  return res || jsonb_build_object('rows', n);
end $$;

-- ---------- the matching itself ----------
create or replace function private.reconcile(p_company uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  i record; r public.sales_report_rows; br public.branches; rd record;
  n_ok int := 0; n_bad int := 0; n_wait int := 0; red_ok int := 0; red_bad int := 0; reason text;
begin
  -- invoices
  for i in select inv.* from public.invoices inv where inv.company_id = p_company and inv.status = 'pending' order by inv.created_at loop
    if not exists (select 1 from public.report_uploads u where u.company_id = p_company and i.invoice_date between u.from_date and u.to_date)
       and not exists (select 1 from public.sales_report_rows x where x.company_id = p_company and x.doc_type = 'sale'
                         and x.book_no = i.pos_no and x.doc_no = i.invoice_no) then
      n_wait := n_wait + 1; continue;                     -- the report doesn't cover this day yet
    end if;
    select * into br from public.branches where id = i.branch_id;
    r := null;
    select * into r from public.sales_report_rows x
     where x.company_id = p_company and x.doc_type = 'sale' and x.book_no = i.pos_no and x.doc_no = i.invoice_no;
    reason := null;
    if r.doc_no is null then
      reason := 'الفاتورة مش موجودة في تقرير المبيعات';
    elsif br.report_customer_code is not null and r.customer_code is distinct from br.report_customer_code then
      reason := 'الفاتورة في التقرير مش مبيعات الفرع ده (' || coalesce(r.customer_name, r.customer_code, '') || ')';
    elsif r.doc_date <> i.invoice_date then
      reason := 'تاريخ الفاتورة في التقرير ' || to_char(r.doc_date, 'YYYY-MM-DD') || ' مش زي اللي اتسجل';
    elsif i.amount > r.net + 1 then
      reason := 'المبلغ اللي اتسجل ' || i.amount || ' أكبر من صافي الفاتورة في التقرير ' || r.net;
    end if;

    if reason is null then
      perform private.decide_invoice(i.id, true, r.net, 'مطابقة مع التقرير');
      n_ok := n_ok + 1;
    else
      perform private.decide_invoice(i.id, false, r.net, reason);
      n_bad := n_bad + 1;
    end if;
  end loop;

  -- redemptions: the discount must appear on the invoice the cashier named
  for rd in select red.*, b.book_no from public.redemptions red join public.branches b on b.id = red.branch_id
             where red.company_id = p_company and red.status = 'used' and red.matched is null loop
    r := null;
    select * into r from public.sales_report_rows x
     where x.company_id = p_company and x.doc_type = 'sale' and x.book_no = rd.book_no and x.doc_no = rd.invoice_no;
    if r.doc_no is null then
      if exists (select 1 from public.report_uploads u where u.company_id = p_company
                 and (rd.used_at at time zone 'Asia/Riyadh')::date between u.from_date and u.to_date) then
        update public.redemptions set matched = false, match_note = 'رقم الفاتورة مش موجود في التقرير' where id = rd.id;
        red_bad := red_bad + 1;
      end if;
    elsif r.discount + 0.5 < rd.value_sar then
      update public.redemptions set matched = false,
             match_note = 'الخصم في التقرير ' || r.discount || ' أقل من قيمة الاستبدال ' || rd.value_sar where id = rd.id;
      red_bad := red_bad + 1;
    else
      update public.redemptions set matched = true, match_note = 'الخصم موجود في الفاتورة' where id = rd.id;
      red_ok := red_ok + 1;
    end if;
  end loop;

  return jsonb_build_object('confirmed', n_ok, 'rejected', n_bad, 'waiting', n_wait,
                            'redemptions_ok', red_ok, 'redemptions_flagged', red_bad);
end $$;

revoke execute on function private.decide_invoice(uuid, boolean, numeric, text), private.reconcile(uuid) from public, anon, authenticated;
revoke execute on function public.import_sales_report(text, date, date, jsonb, boolean) from public, anon;
revoke execute on function public.cashier_use_redemption(text, numeric, text) from public, anon;
grant execute on function public.import_sales_report(text, date, date, jsonb, boolean),
                          public.cashier_use_redemption(text, numeric, text) to authenticated;

-- ADLAST branches as they appear in the report
update public.branches b set book_no = '1', report_customer_code = '2000001'
  from public.companies c where c.id = b.company_id and c.code = 'ADLAST' and b.code = 'KAB';
update public.branches b set book_no = '3', report_customer_code = '2000003'
  from public.companies c where c.id = b.company_id and c.code = 'ADLAST' and b.code = 'DAB';
