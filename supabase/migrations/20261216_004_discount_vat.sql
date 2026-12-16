-- discount in the report is before VAT; a 10 SAR reward shows as ~8.70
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
    -- the POS takes the discount before VAT: compare it with VAT added back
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

  return jsonb_build_object('confirmed', n_ok, 'rejected', n_bad, 'waiting', n_wait,
                            'redemptions_ok', red_ok, 'redemptions_flagged', red_bad);
end $$;
