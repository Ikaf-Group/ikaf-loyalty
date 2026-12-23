-- 018: separate, optional marketing consent (opt-in) with timestamp, opt-out from the app, and a list for campaigns.
alter table public.customers
  add column if not exists marketing_opt_in boolean not null default false,
  add column if not exists marketing_updated_at timestamptz;

create or replace function public.customer_set_marketing(p_on boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.customers;
begin
  select * into c from public.customers where user_id = auth.uid();
  if c.id is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  update public.customers set marketing_opt_in = coalesce(p_on, false), marketing_updated_at = now() where id = c.id;
  perform private.audit(case when p_on then 'marketing_opt_in' else 'marketing_opt_out' end, null, 'customer', c.id::text, '{}'::jsonb);
  return jsonb_build_object('ok', true, 'marketing', coalesce(p_on, false));
end $$;
revoke all on function public.customer_set_marketing(boolean) from public, anon;
grant execute on function public.customer_set_marketing(boolean) to authenticated;

-- customers of this company who agreed to receive offers (for campaigns)
create or replace function public.admin_marketing_list(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code);
begin
  return jsonb_build_object(
    'total', (select count(distinct l.customer_id) from public.points_ledger l where l.company_id = co.id),
    'rows', coalesce((select jsonb_agg(x order by x.since desc) from (
      select c.full_name as name, c.phone, u.email, c.marketing_updated_at as since
        from public.customers c left join auth.users u on u.id = c.user_id
       where c.marketing_opt_in
         and exists (select 1 from public.points_ledger l where l.customer_id = c.id and l.company_id = co.id)
         and not exists (select 1 from public.blocked_phones b where b.company_id = co.id and b.phone = c.phone)) x), '[]'::jsonb));
end $$;
revoke all on function public.admin_marketing_list(text) from public, anon;
grant execute on function public.admin_marketing_list(text) to authenticated;

create or replace function public.get_my_wallet()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cust public.customers; res jsonb := '[]'::jsonb; co record; b record; cb record;
begin
  select * into cust from public.customers where user_id = auth.uid();
  if cust.id is null then return jsonb_build_object('linked', false); end if;
  perform private.expire_stale_codes(cust.id);

  for co in select * from public.companies where active order by (code = 'TEST'), name loop
    select * into b from private.balance(cust.id, co.id);
    select * into cb from private.credit_balance(cust.id, co.id);
    res := res || jsonb_build_object(
      'company', jsonb_build_object('code', co.code, 'name', co.name, 'name_en', coalesce(co.name_en, co.name),
                 'sar_per_point', co.sar_per_point, 'points_per_sar', co.points_per_sar,
                 'min_redeem_points', co.min_redeem_points, 'welcome_points', co.welcome_points, 'ref_enabled', co.ref_enabled),
      'available', b.available, 'pending', b.pending, 'held', b.held, 'next_release', b.next_release, 'hold_days', co.hold_days,
      'available_sar', round(b.available / co.points_per_sar, 2),
      'credit_available', cb.available,
      'rewards', coalesce((select jsonb_agg(jsonb_build_object('id', w.id, 'name', w.name, 'name_en', coalesce(w.name_en, w.name), 'points', w.points)
                                            order by w.sort_order, w.points)
                             from public.rewards w where w.company_id = co.id and w.active), '[]'::jsonb),
      'active_code', (select jsonb_build_object('code', r.code, 'points', r.points, 'value_sar', r.value_sar, 'expires_at', r.expires_at,
                                                'reward_name', r.reward_name, 'reward_name_en', r.reward_name_en, 'kind', r.kind)
                        from public.redemptions r where r.customer_id = cust.id and r.company_id = co.id
                         and r.status = 'issued' order by r.created_at desc limit 1),
      'history', coalesce((select jsonb_agg(h order by h.created_at desc) from (
                   select l.created_at, l.type, l.points, l.status, l.note, br.name as branch, br.code as branch_code,
                          coalesce(i.invoice_no, rr.code) as ref, rr.reward_name as gift,
                          rr.reward_name_en as gift_en, private.release_date(l) as release_date
                     from public.points_ledger l
                     left join public.invoices i on i.id = l.invoice_id
                     left join public.redemptions rr on rr.id = l.redemption_id
                     left join public.branches br on br.id = coalesce(i.branch_id, rr.branch_id)
                    where l.customer_id = cust.id and l.company_id = co.id
                    order by l.created_at desc limit 50) h), '[]'::jsonb));
  end loop;

  return jsonb_build_object('linked', true, 'phone', cust.phone, 'full_name', cust.full_name, 'companies', res,
                            'privacy_version', cust.privacy_version, 'marketing', cust.marketing_opt_in);
end $$;
