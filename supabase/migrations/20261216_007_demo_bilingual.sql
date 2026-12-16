-- demo company (TEST) confirms invoices instantly; English company names; wallet returns ref + branch code
alter table public.companies add column if not exists demo_auto_confirm boolean not null default false;
alter table public.companies add column if not exists name_en text;
update public.companies set name_en = 'Addlast' where code = 'ADLAST';
update public.companies set name = 'عرض تجريبي', name_en = 'Demo', demo_auto_confirm = true where code = 'TEST';

create or replace function private.demo_confirm() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.amount is not null and exists (select 1 from public.companies c where c.id = new.company_id and c.demo_auto_confirm) then
    perform private.decide_invoice(new.id, true, new.amount, 'تأكيد فوري - عرض تجريبي');
  end if;
  return null;
end $$;
drop trigger if exists demo_confirm on public.invoices;
create constraint trigger demo_confirm after insert on public.invoices deferrable initially deferred
  for each row execute function private.demo_confirm();
-- get_my_wallet: see the applied version in the database (adds name_en, ref, branch_code)
