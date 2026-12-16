-- ============================================================
-- The sales report is the source of truth for the amount.
-- * The cashier may type the amount or leave it empty (rush hours).
-- * At reconciliation the points are always recalculated from the report's net:
--   a wrong or missing amount is corrected, not rejected.
-- * Corrections are kept visible to the reviewer (status_reason starts with 'اتعدل').
-- ============================================================

alter table public.invoices alter column amount drop not null;
alter table public.invoices drop constraint if exists invoices_amount_check;
alter table public.invoices add constraint invoices_amount_check check (amount is null or amount > 0);

-- ---------- confirm / reject, with points recalculated from the report ----------
drop function if exists private.decide_invoice(uuid, boolean, numeric, text);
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
  end if;

  perform private.audit(case when p_confirm then 'invoice_confirmed' else 'invoice_rejected' end,
    i.company_id, 'invoice', i.id::text,
    jsonb_build_object('entered', i.amount, 'matched', p_matched, 'reason', reason));
end $$;
revoke execute on function private.decide_invoice(uuid, boolean, numeric, text) from public, anon, authenticated;

-- ---------- cashier: amount is optional ----------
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
  if p_amount is not null and (p_amount <= 0 or p_amount > 100000) then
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

  pts := case when p_amount is null then 0 else floor(p_amount / co.sar_per_point)::int end;

  insert into public.invoices (company_id, branch_id, pos_no, invoice_no, invoice_date, amount, customer_id, cashier_id)
  values (co.id, s.branch_id, v_pos, v_no, p_invoice_date, round(p_amount, 2), cust, auth.uid())
  returning id into inv;

  -- always one pending line, so the customer sees the invoice right away (0 = "points after review")
  insert into public.points_ledger (company_id, customer_id, type, points, status, invoice_id, created_by, note)
  values (co.id, cust, 'earn', pts, 'pending', inv, auth.uid(), 'فاتورة ' || v_no);

  perform private.audit('invoice_registered', co.id, 'invoice', inv::text,
    jsonb_build_object('branch', s.branch_id, 'pos', v_pos, 'no', v_no, 'amount', p_amount, 'phone', ph, 'points', pts));

  return jsonb_build_object('invoice_id', inv, 'points', case when p_amount is null then null else pts end, 'status', 'pending',
    'customer_has_app', exists (select 1 from public.customers where id = cust and user_id is not null));
end $$;

-- ---------- reconciliation: wrong/missing amounts are corrected, not rejected ----------
create or replace function private.reconcile(p_company uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  i record; r public.sales_report_rows; br public.branches; rd record;
  n_ok int := 0; n_fix int := 0; n_bad int := 0; n_wait int := 0; red_ok int := 0; red_bad int := 0; reason text;
begin
  for i in select inv.* from public.invoices inv where inv.company_id = p_company and inv.status = 'pending' order by inv.created_at loop
    if not exists (select 1 from public.report_uploads u where u.company_id = p_company and i.invoice_date between u.from_date and u.to_date)
       and not exists (select 1 from public.sales_report_rows x where x.company_id = p_company and x.doc_type = 'sale'
                         and x.book_no = i.pos_no and x.doc_no = i.invoice_no) then
      n_wait := n_wait + 1; continue;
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
    elsif r.doc_date < (i.created_at at time zone 'Asia/Riyadh')::date - 3 then
      reason := 'فاتورة قديمة: تاريخها في التقرير ' || to_char(r.doc_date, 'YYYY-MM-DD') || ' واتسجلت ' || to_char(i.created_at at time zone 'Asia/Riyadh', 'YYYY-MM-DD');
    elsif r.net <= 0 then
      reason := 'صافي الفاتورة في التقرير صفر';
    end if;

    if reason is null then
      perform private.decide_invoice(i.id, true, r.net, 'مطابقة مع التقرير');
      if i.amount is not null and abs(i.amount - r.net) > 1 then n_fix := n_fix + 1; else n_ok := n_ok + 1; end if;
    else
      perform private.decide_invoice(i.id, false, r.net, reason);
      n_bad := n_bad + 1;
    end if;
  end loop;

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
    elsif round(r.discount * (1 + case when coalesce(r.gross, 0) - r.discount > 0
                                       then coalesce(r.vat, 0) / (r.gross - r.discount) else 0.15 end), 2) + 0.5 < rd.value_sar then
      update public.redemptions set matched = false,
             match_note = 'الخصم في التقرير ' || r.discount || ' (قبل الضريبة) أقل من قيمة الاستبدال ' || rd.value_sar where id = rd.id;
      red_bad := red_bad + 1;
    else
      update public.redemptions set matched = true, match_note = 'الخصم موجود في الفاتورة' where id = rd.id;
      red_ok := red_ok + 1;
    end if;
  end loop;

  return jsonb_build_object('confirmed', n_ok + n_fix, 'corrected', n_fix, 'rejected', n_bad, 'waiting', n_wait,
                            'redemptions_ok', red_ok, 'redemptions_flagged', red_bad);
end $$;
revoke execute on function private.reconcile(uuid) from public, anon, authenticated;

-- manual confirm of an invoice with no amount needs the amount from the reviewer
create or replace function public.review_invoice(p_invoice uuid, p_confirm boolean, p_matched_amount numeric, p_reason text)
returns void language plpgsql security definer set search_path = '' as $$
declare i public.invoices;
begin
  select * into i from public.invoices where id = p_invoice;
  if i.id is null or not private.can_review(i.company_id) then
    raise exception 'مش مسموحلك' using errcode = '42501';
  end if;
  if i.status <> 'pending' then raise exception 'الفاتورة اتراجعت قبل كده' using errcode = 'P0001'; end if;
  if p_confirm and i.amount is null and p_matched_amount is null then
    raise exception 'الفاتورة دي اتسجلت من غير مبلغ، اكتب الصافي علشان النقاط تتحسب' using errcode = 'P0001';
  end if;
  perform private.decide_invoice(i.id, p_confirm, p_matched_amount,
    coalesce(nullif(trim(p_reason), ''), case when p_confirm then 'تأكيد يدوي' else 'رفض يدوي' end));
end $$;
