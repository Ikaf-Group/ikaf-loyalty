-- Smoke test for the whole loyalty programme.
-- Run it in the Supabase SQL editor (or any SQL client) BEFORE and AFTER every change.
-- It works only on the demo company (TEST) with throw-away users, and it ALWAYS ends with an
-- exception so that everything it did is rolled back. Nothing stays in the database.
--   * Success: the error message starts with  "SMOKE TEST PASSED"
--   * Failure: the error message starts with  "SMOKE TEST FAILED" and names the step.
-- Needs: demo company TEST (auto-confirm, hold 0) with an active cashier add.test@ikaf.net.

do $$
declare
  u_ref uuid := gen_random_uuid();   -- referrer (customer)
  u_new uuid := gen_random_uuid();   -- invited customer
  u_adm uuid := gen_random_uuid();   -- temporary admin of TEST
  cash uuid; tco uuid; step text := 'start';
  r jsonb; code text; rcode text; bal0 numeric; bal1 numeric; cr numeric;
  ph_ref text := '0599' || lpad((floor(random() * 1e6))::int::text, 6, '0');
  ph_new text := '0598' || lpad((floor(random() * 1e6))::int::text, 6, '0');
  ph_blk text := '0597' || lpad((floor(random() * 1e6))::int::text, 6, '0');
  inv1 text := (9000000 + floor(random() * 99999))::int::text;
  as_user constant text := 'select set_config(''request.jwt.claims'', json_build_object(''sub'', %L, ''role'', ''authenticated'')::text, true)';
  wallet_pts numeric;
begin
  set constraints all immediate;

  step := 'setup';
  select s.user_id, s.company_id into cash, tco from public.staff s join auth.users u on u.id = s.user_id
   where u.email = 'add.test@ikaf.net' and s.active;
  if cash is null then raise exception 'no active TEST cashier add.test@ikaf.net'; end if;
  insert into auth.users (id, email, aud, role) values
    (u_ref, 'smoke.ref@example.test', 'authenticated', 'authenticated'),
    (u_new, 'smoke.new@example.test', 'authenticated', 'authenticated'),
    (u_adm, 'smoke.adm@example.test', 'authenticated', 'authenticated');
  insert into public.staff (user_id, company_id, role, full_name, active) values (u_adm, tco, 'company_admin', 'smoke admin', true);

  step := '1 customers link their phones (welcome points, privacy)';
  execute format(as_user, u_ref);
  perform public.customer_link_phone(ph_ref, 'Smoke Referrer');
  perform public.customer_accept_privacy('v1');
  assert (public.get_my_wallet()->>'privacy_version') = 'v1', 'privacy version not saved';
  execute format(as_user, u_new);
  perform public.customer_link_phone(ph_new, 'Smoke New');

  step := '2 referral code and invitation';
  execute format(as_user, u_ref);
  code := public.customer_referral('TEST')->>'code';
  assert code is not null, 'referrer got no code';
  begin perform public.customer_apply_referral('TEST', code); assert false, 'own code was accepted';
  exception when assert_failure then raise; when others then null; end;
  execute format(as_user, u_new);
  perform public.customer_apply_referral('TEST', code);
  begin perform public.customer_apply_referral('TEST', code); assert false, 'second invitation was accepted';
  exception when assert_failure then raise; when others then null; end;

  step := '3 cashier registers an invoice (demo auto-confirm)';
  execute format(as_user, cash);
  assert (public.cashier_referral_hint(ph_new)->>'next') = '1', 'cashier hint missing';
  perform public.cashier_register_invoice(ph_new, '1', inv1, current_date, 2000);
  begin perform public.cashier_register_invoice(ph_new, '1', inv1, current_date, 2000); assert false, 'duplicate invoice was accepted';
  exception when assert_failure then raise; when others then null; end;
  assert (select status from public.invoices where company_id = tco and invoice_no = inv1 order by created_at desc limit 1) = 'confirmed',
    'demo invoice not confirmed';

  step := '4 points on the invited customer''s wallet';
  execute format(as_user, u_new);
  select (x->>'available')::numeric into bal0 from jsonb_array_elements(public.get_my_wallet()->'companies') x where x->'company'->>'code' = 'TEST';
  assert bal0 >= 200, format('expected at least 200 points, got %s', bal0);

  step := '5 redeem points with a code at the cashier';
  r := public.customer_create_redemption('TEST', 100); rcode := r->>'code';
  execute format(as_user, cash);
  perform public.cashier_check_redemption(rcode);
  perform public.cashier_use_redemption(rcode, 500, (9100000 + floor(random() * 99999))::int::text);
  execute format(as_user, u_new);
  select (x->>'available')::numeric into bal1 from jsonb_array_elements(public.get_my_wallet()->'companies') x where x->'company'->>'code' = 'TEST';
  assert bal1 = bal0 - 100, format('after redeeming 100: expected %s, got %s', bal0 - 100, bal1);

  step := '6 referral credit (5% of 2000 = 100 SAR)';
  execute format(as_user, u_ref);
  cr := (public.customer_referral('TEST')->>'available')::numeric;
  assert cr = 100, format('expected 100 SAR credit, got %s', cr);

  step := '7 return takes points and credit back';
  perform private.apply_return((select id from public.invoices where company_id = tco and invoice_no = inv1 order by created_at desc limit 1), 500, null, 'smoke return');
  execute format(as_user, u_new);
  select (x->>'available')::numeric into bal0 from jsonb_array_elements(public.get_my_wallet()->'companies') x where x->'company'->>'code' = 'TEST';
  assert bal0 = bal1 - 50, format('after returning 500: expected %s points, got %s', bal1 - 50, bal0);
  execute format(as_user, u_ref);
  cr := (public.customer_referral('TEST')->>'available')::numeric;
  assert cr = 75, format('after return: expected 75 SAR credit, got %s', cr);

  step := '8 spend referral credit at the cashier';
  r := public.customer_create_credit_redemption('TEST', 40); rcode := r->>'code';
  execute format(as_user, cash);
  assert (public.cashier_check_redemption(rcode)->>'kind') = 'credit', 'credit code not marked as credit';
  perform public.cashier_use_redemption(rcode, 300, (9200000 + floor(random() * 99999))::int::text);
  execute format(as_user, u_ref);
  cr := (public.customer_referral('TEST')->>'available')::numeric;
  assert cr = 35, format('after spending 40: expected 35 SAR credit, got %s', cr);

  step := '9 blocked phone cannot join';
  execute format(as_user, u_adm);
  perform public.admin_blocked_phone('TEST', ph_blk, 'smoke', true);
  insert into auth.users (id, email, aud, role) values (gen_random_uuid(), 'smoke.blk@example.test', 'authenticated', 'authenticated');
  execute format(as_user, (select id from auth.users where email = 'smoke.blk@example.test'));
  begin perform public.customer_link_phone(ph_blk, 'Blocked'); exception when others then null; end;
  execute format(as_user, cash);
  begin perform public.cashier_register_invoice(ph_blk, '1', (9300000 + floor(random() * 99999))::int::text, current_date, 100);
        assert false, 'invoice for a blocked phone was accepted';
  exception when assert_failure then raise; when others then null; end;

  step := '10 admin screens answer';
  execute format(as_user, u_adm);
  perform public.admin_dashboard('TEST', current_date - 30, current_date);
  perform public.admin_referrals('TEST');
  perform public.review_referrals('TEST', 30);

  step := '11 a customer cannot open admin or cashier functions';
  execute format(as_user, u_new);
  begin perform public.admin_referrals('TEST'); assert false, 'customer opened admin data';
  exception when assert_failure then raise; when others then null; end;
  begin perform public.cashier_register_invoice(ph_new, '1', '1', current_date, 10); assert false, 'customer registered an invoice';
  exception when assert_failure then raise; when others then null; end;

  step := '12 offers: only customers who agreed see them';
  execute format(as_user, u_adm);
  perform public.admin_save_offer('TEST', jsonb_build_object('title', 'smoke offer', 'audience', 'company'));
  execute format(as_user, u_new);
  assert jsonb_array_length(public.customer_offers()->'offers') = 0, 'customer without consent saw an offer';
  perform public.customer_set_marketing(true);
  assert exists (select 1 from jsonb_array_elements(public.customer_offers()->'offers') x where x->>'title' = 'smoke offer'), 'customer with consent does not see the offer';
  perform public.customer_push_subscribe('https://push.example.test/smoke', 'k', 'a', 'smoke');
  perform public.customer_set_marketing(false);
  assert not exists (select 1 from public.push_subscriptions where endpoint = 'https://push.example.test/smoke'), 'device kept after opting out';

  raise exception 'SMOKE TEST PASSED (12 steps). Everything was rolled back.';
exception
  when others then
    if sqlerrm like 'SMOKE TEST PASSED%' then raise; end if;
    raise exception 'SMOKE TEST FAILED at step "%": %', step, sqlerrm;
end $$;
