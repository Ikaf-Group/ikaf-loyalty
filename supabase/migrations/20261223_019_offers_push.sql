-- 019: offers inside the app + web push notifications, for customers who agreed to receive offers.
-- The VAPID private key is stored in private.app_secrets (not reachable through the API) and is read
-- only by the send-offer-push Edge Function with the service role.

create table if not exists private.app_secrets (name text primary key, value text not null, updated_at timestamptz not null default now());
revoke all on private.app_secrets from public, anon, authenticated;

create table if not exists public.offers (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id),
  title text not null, title_en text,
  body text, body_en text,
  image_url text,
  starts_on date not null default ((now() at time zone 'Asia/Riyadh')::date),
  ends_on date,
  audience text not null default 'company' check (audience in ('company', 'group')),
  active boolean not null default true,
  pushed_at timestamptz, push_sent integer not null default 0,
  created_by uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create index if not exists offers_company_idx on public.offers (company_id, active);
alter table public.offers enable row level security;

create table if not exists public.push_subscriptions (
  id bigint generated always as identity primary key,
  customer_id uuid not null references public.customers(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null, auth text not null,
  user_agent text,
  created_at timestamptz not null default now(), last_ok_at timestamptz
);
create index if not exists push_subscriptions_customer_idx on public.push_subscriptions (customer_id);
alter table public.push_subscriptions enable row level security;

-- offers a customer may see: company offers for that company's customers, group offers for everyone
create or replace function private.offer_visible_to(o public.offers, p_customer uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select o.active
     and o.starts_on <= (now() at time zone 'Asia/Riyadh')::date
     and (o.ends_on is null or o.ends_on >= (now() at time zone 'Asia/Riyadh')::date)
     and exists (select 1 from public.companies c where c.id = o.company_id and c.active)
     and (o.audience = 'group' or exists (select 1 from public.points_ledger l where l.customer_id = p_customer and l.company_id = o.company_id))
     and not exists (select 1 from public.blocked_phones b join public.customers cu on cu.phone = b.phone
                      where cu.id = p_customer and b.company_id = o.company_id)
$$;

-- ---------- customer ----------
create or replace function public.customer_offers()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare c public.customers;
begin
  select * into c from public.customers where user_id = auth.uid();
  if c.id is null then return jsonb_build_object('linked', false); end if;
  return jsonb_build_object('linked', true, 'marketing', c.marketing_opt_in,
    'push_devices', (select count(*) from public.push_subscriptions where customer_id = c.id),
    'offers', case when not c.marketing_opt_in then '[]'::jsonb else coalesce((
      select jsonb_agg(jsonb_build_object('id', o.id, 'title', o.title, 'title_en', coalesce(o.title_en, o.title),
               'body', o.body, 'body_en', coalesce(o.body_en, o.body), 'image_url', o.image_url, 'ends_on', o.ends_on,
               'company', co.name, 'company_en', coalesce(co.name_en, co.name), 'company_code', co.code) order by o.starts_on desc, o.created_at desc)
        from public.offers o join public.companies co on co.id = o.company_id
       where private.offer_visible_to(o, c.id)), '[]'::jsonb) end);
end $$;

create or replace function public.customer_push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_ua text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.customers;
begin
  select * into c from public.customers where user_id = auth.uid();
  if c.id is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  if not c.marketing_opt_in then raise exception 'فعّل استقبال العروض الأول' using errcode = 'P0001'; end if;
  if coalesce(p_endpoint, '') !~ '^https://' or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then
    raise exception 'بيانات الإشعارات ناقصة' using errcode = 'P0001';
  end if;
  insert into public.push_subscriptions (customer_id, endpoint, p256dh, auth, user_agent)
  values (c.id, p_endpoint, p_p256dh, p_auth, left(p_ua, 300))
  on conflict (endpoint) do update set customer_id = excluded.customer_id, p256dh = excluded.p256dh, auth = excluded.auth,
                                       user_agent = excluded.user_agent;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.customer_push_unsubscribe(p_endpoint text)
returns void language sql security definer set search_path = '' as $$
  delete from public.push_subscriptions s using public.customers c
   where s.customer_id = c.id and c.user_id = auth.uid() and (p_endpoint is null or s.endpoint = p_endpoint)
$$;

-- turning offers off also removes every device from notifications
create or replace function public.customer_set_marketing(p_on boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.customers;
begin
  select * into c from public.customers where user_id = auth.uid();
  if c.id is null then raise exception 'اربط حسابك برقم جوالك الأول' using errcode = 'P0001'; end if;
  update public.customers set marketing_opt_in = coalesce(p_on, false), marketing_updated_at = now() where id = c.id;
  if not coalesce(p_on, false) then delete from public.push_subscriptions where customer_id = c.id; end if;
  perform private.audit(case when p_on then 'marketing_opt_in' else 'marketing_opt_out' end, null, 'customer', c.id::text, '{}'::jsonb);
  return jsonb_build_object('ok', true, 'marketing', coalesce(p_on, false));
end $$;

-- ---------- admin ----------
create or replace function public.admin_offers(p_company_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code);
begin
  return jsonb_build_object(
    'opted_in', (select count(distinct c.id) from public.customers c join public.points_ledger l on l.customer_id = c.id
                  where l.company_id = co.id and c.marketing_opt_in),
    'opted_in_group', (select count(*) from public.customers where marketing_opt_in),
    'devices', (select count(*) from public.push_subscriptions s join public.customers c on c.id = s.customer_id
                 where c.marketing_opt_in and exists (select 1 from public.points_ledger l where l.customer_id = c.id and l.company_id = co.id)),
    'devices_group', (select count(*) from public.push_subscriptions s join public.customers c on c.id = s.customer_id where c.marketing_opt_in),
    'offers', coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc) from public.offers o where o.company_id = co.id), '[]'::jsonb));
end $$;

create or replace function public.admin_save_offer(p_company_code text, p_o jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code); v_id uuid := nullif(p_o->>'id', '')::uuid;
begin
  if coalesce(trim(p_o->>'title'), '') = '' then raise exception 'اكتب عنوان العرض' using errcode = 'P0001'; end if;
  if nullif(p_o->>'ends_on', '') is not null and nullif(p_o->>'starts_on', '') is not null
     and (p_o->>'ends_on')::date < (p_o->>'starts_on')::date then
    raise exception 'تاريخ النهاية قبل تاريخ البداية' using errcode = 'P0001';
  end if;
  if v_id is null then
    insert into public.offers (company_id, title, title_en, body, body_en, image_url, starts_on, ends_on, audience, active, created_by)
    values (co.id, trim(p_o->>'title'), nullif(trim(p_o->>'title_en'), ''), nullif(trim(p_o->>'body'), ''), nullif(trim(p_o->>'body_en'), ''),
            nullif(p_o->>'image_url', ''), coalesce(nullif(p_o->>'starts_on', '')::date, (now() at time zone 'Asia/Riyadh')::date),
            nullif(p_o->>'ends_on', '')::date, coalesce(nullif(p_o->>'audience', ''), 'company'), coalesce((p_o->>'active')::boolean, true), auth.uid())
    returning id into v_id;
  else
    update public.offers set title = trim(p_o->>'title'), title_en = nullif(trim(p_o->>'title_en'), ''),
           body = nullif(trim(p_o->>'body'), ''), body_en = nullif(trim(p_o->>'body_en'), ''), image_url = nullif(p_o->>'image_url', ''),
           starts_on = coalesce(nullif(p_o->>'starts_on', '')::date, starts_on), ends_on = nullif(p_o->>'ends_on', '')::date,
           audience = coalesce(nullif(p_o->>'audience', ''), audience), active = coalesce((p_o->>'active')::boolean, active), updated_at = now()
     where id = v_id and company_id = co.id;
    if not found then raise exception 'العرض مش موجود' using errcode = 'P0001'; end if;
  end if;
  perform private.audit('offer_saved', co.id, 'offer', v_id::text, p_o - 'body' - 'body_en');
  return v_id;
end $$;

-- called by the Edge Function with the admin's own token: checks the admin, returns who to notify
create or replace function public.admin_push_targets(p_company_code text, p_offer uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code); o public.offers;
begin
  select * into o from public.offers where id = p_offer and company_id = co.id;
  if o.id is null then raise exception 'العرض مش موجود' using errcode = 'P0001'; end if;
  if not (o.active and o.starts_on <= (now() at time zone 'Asia/Riyadh')::date
          and (o.ends_on is null or o.ends_on >= (now() at time zone 'Asia/Riyadh')::date)) then
    raise exception 'العرض مش شغال النهارده، فعّله أو عدّل تواريخه الأول' using errcode = 'P0001';
  end if;
  perform private.audit('offer_push', co.id, 'offer', o.id::text, '{}'::jsonb);
  return jsonb_build_object('offer', jsonb_build_object('id', o.id, 'title', o.title, 'title_en', coalesce(o.title_en, o.title),
             'body', coalesce(o.body, ''), 'body_en', coalesce(o.body_en, o.body, ''), 'image', o.image_url),
    'targets', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth))
        from public.push_subscriptions s join public.customers c on c.id = s.customer_id
       where c.marketing_opt_in and private.offer_visible_to(o, c.id)), '[]'::jsonb));
end $$;

create or replace function public.admin_push_report(p_company_code text, p_offer uuid, p_ok bigint[], p_gone bigint[])
returns void language plpgsql security definer set search_path = '' as $$
declare co public.companies := private.admin_company(p_company_code);
begin
  update public.push_subscriptions set last_ok_at = now() where id = any(coalesce(p_ok, '{}'));
  delete from public.push_subscriptions where id = any(coalesce(p_gone, '{}'));
  update public.offers set pushed_at = now(), push_sent = push_sent + coalesce(array_length(p_ok, 1), 0)
   where id = p_offer and company_id = co.id;
end $$;

-- only the Edge Function (service role) can read the VAPID private key
create or replace function public.push_vapid_private()
returns text language sql stable security definer set search_path = '' as $$
  select value from private.app_secrets where name = 'vapid_private'
$$;

revoke all on function public.customer_offers(), public.customer_push_subscribe(text, text, text, text), public.customer_push_unsubscribe(text),
  public.admin_offers(text), public.admin_save_offer(text, jsonb), public.admin_push_targets(text, uuid),
  public.admin_push_report(text, uuid, bigint[], bigint[]) from public, anon;
grant execute on function public.customer_offers(), public.customer_push_subscribe(text, text, text, text), public.customer_push_unsubscribe(text),
  public.admin_offers(text), public.admin_save_offer(text, jsonb), public.admin_push_targets(text, uuid),
  public.admin_push_report(text, uuid, bigint[], bigint[]) to authenticated;
revoke all on function public.push_vapid_private() from public, anon, authenticated;
grant execute on function public.push_vapid_private() to service_role;

-- images for offers: public to read, only company admins can upload
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('offers', 'offers', true, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists "offers images admin insert" on storage.objects;
create policy "offers images admin insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'offers' and exists (select 1 from public.staff s where s.user_id = (select auth.uid()) and s.active
                                                and s.role in ('company_admin', 'super_admin')));
drop policy if exists "offers images admin delete" on storage.objects;
create policy "offers images admin delete" on storage.objects for delete to authenticated
  using (bucket_id = 'offers' and exists (select 1 from public.staff s where s.user_id = (select auth.uid()) and s.active
                                           and s.role in ('company_admin', 'super_admin')));
