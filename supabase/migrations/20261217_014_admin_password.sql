-- The admin sets a new password for a staff member of the company (not another admin) or for a customer.
-- Staff do not change their own passwords; the admin does it for them. Every change is logged, and the
-- person's open sessions are signed out so an old device stops working.
create or replace function public.admin_set_password(p_company_code text, p_email text, p_phone text, p_password text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies; uid uuid; s public.staff; c public.customers; who text;
begin
  co := private.admin_company(p_company_code);
  if p_password is null or length(p_password) < 8 then raise exception 'كلمة السر لازم 8 حروف أو أرقام على الأقل' using errcode = 'P0001'; end if;

  if nullif(trim(p_email), '') is not null then
    select s2.* into s from public.staff s2 join auth.users u on u.id = s2.user_id where lower(u.email) = lower(trim(p_email));
    if s.user_id is null or s.company_id <> co.id then raise exception 'الموظف ده مش تبع الشركة' using errcode = 'P0001'; end if;
    if s.role in ('company_admin', 'super_admin') then raise exception 'مينفعش تغيّر كلمة سر أدمن' using errcode = 'P0001'; end if;
    uid := s.user_id; who := lower(trim(p_email));
  else
    select * into c from public.customers where phone = private.normalize_phone(p_phone);
    if c.id is null then raise exception 'مفيش عميل بالرقم ده' using errcode = 'P0001'; end if;
    if c.user_id is null then raise exception 'العميل ده لسه ما عملش حساب في التطبيق' using errcode = 'P0001'; end if;
    if not exists (select 1 from public.points_ledger where customer_id = c.id and company_id = co.id) then
      raise exception 'العميل ده مالوش حركة في الشركة' using errcode = 'P0001';
    end if;
    uid := c.user_id; who := c.phone;
  end if;

  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now() where id = uid;
  delete from auth.sessions where user_id = uid;
  perform private.audit('password_reset', co.id, case when c.id is null then 'staff' else 'customer' end, uid::text, jsonb_build_object('who', who));
  return jsonb_build_object('ok', true, 'who', who);
end $$;
revoke all on function public.admin_set_password(text, text, text, text) from public, anon;
grant execute on function public.admin_set_password(text, text, text, text) to authenticated;

-- Staff may change their own password after logging in (screens check the current one first).
-- Turning a staff account off also signs out its open sessions (patched into admin_set_staff).
-- Applied as "password_change_log": trigger on auth.users logs 'password_changed_self' for staff;
-- admin_set_password sets loyalty.admin_reset so its own change is logged once as 'password_reset';
-- admin_staff returns last_pw {at, by: admin|self}.
