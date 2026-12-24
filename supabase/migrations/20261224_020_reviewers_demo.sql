-- 020: any active reviewer or company admin can also open the demo company (TEST) in the review screen.
-- Data changes made the same day (not part of the schema): test points data reset on ADLAST and TEST,
-- TEST.demo_auto_confirm = false (demo invoices now wait for a sales report), branch T01 book_no = '9'.
create or replace function private.can_review(p_company uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active
                 and (s.role = 'super_admin' or (s.company_id = p_company and s.role in ('auditor','company_admin'))))
      or (exists (select 1 from public.companies c where c.id = p_company and c.code = 'TEST')
          and exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active and s.role in ('auditor','company_admin')))
$$;
