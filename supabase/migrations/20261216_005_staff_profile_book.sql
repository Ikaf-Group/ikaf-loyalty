create or replace function public.my_staff_profile()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'role', s.role, 'full_name', s.full_name,
    'company', jsonb_build_object('id', c.id, 'code', c.code, 'name', c.name, 'active', c.active),
    'branch',  case when b.id is null then null else jsonb_build_object('id', b.id, 'code', b.code, 'name', b.name, 'book_no', b.book_no) end)
  from public.staff s
  left join public.companies c on c.id = s.company_id
  left join public.branches  b on b.id = s.branch_id
  where s.user_id = auth.uid() and s.active
$$;
