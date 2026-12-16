-- Several gifts in one code (gift_items) and the shop item codes the cashier handed over (gift_given).
-- customer_create_gift(jsonb [{id, qty}]) and cashier_use_gift(text, jsonb [{item_code, qty}], text)
-- replace the single-gift versions from 009. Applied to the project as migration "gift_cart";
-- see the functions in the database for the exact bodies.
alter table public.redemptions add column if not exists gift_items jsonb;
alter table public.redemptions add column if not exists gift_given jsonb;
alter table public.redemptions add column if not exists reward_name_en text;
