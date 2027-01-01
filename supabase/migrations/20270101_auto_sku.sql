-- ORVIO automatic SKU generation (2027-01-01)
-- Format ORV-0001, ORV-0002, ... (zero-padded to 4, grows naturally past 9999).
-- A Postgres sequence makes generation concurrency-safe: concurrent inserts
-- always receive distinct numbers. BEFORE INSERT/UPDATE triggers fill the SKU
-- only when it is NULL/blank, so manual SKUs and all existing SKUs (e.g.
-- TEST-001) are never changed. Covers UI, CSV import, RPC and direct inserts.
-- Unique indexes on products.sku / product_variants.sku already exist and are
-- re-asserted here idempotently.

create sequence if not exists public.orv_sku_seq start with 1;

-- Start after the highest existing ORV-#### (never move the sequence backwards).
do $$
declare
  v_max bigint;
  v_last bigint;
  v_called boolean;
begin
  select coalesce(max((substring(sku from '^ORV-([0-9]+)$'))::bigint), 0)
    into v_max
    from (
      select sku from public.products
      union all
      select sku from public.product_variants
    ) s
   where sku ~ '^ORV-[0-9]+$';
  select last_value, is_called into v_last, v_called from public.orv_sku_seq;
  if v_max > 0 and (not v_called or v_last < v_max) then
    perform setval('public.orv_sku_seq', v_max, true);
  end if;
end $$;

create unique index if not exists products_sku_unique_idx
  on public.products (sku) where sku is not null and sku <> '';
create unique index if not exists product_variants_sku_unique_idx
  on public.product_variants (sku) where sku is not null and sku <> '';

create or replace function public.next_orv_sku()
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_sku text;
begin
  loop
    v_sku := 'ORV-' || lpad(nextval('public.orv_sku_seq')::text, 4, '0');
    -- Skip numbers an admin already typed manually in either table.
    exit when not exists (select 1 from public.products where sku = v_sku)
          and not exists (select 1 from public.product_variants where sku = v_sku);
  end loop;
  return v_sku;
end $$;

create or replace function public.auto_sku_trigger()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.sku is null or btrim(new.sku) = '' then
    new.sku := public.next_orv_sku();
  else
    new.sku := btrim(new.sku);
  end if;
  return new;
end $$;

drop trigger if exists auto_sku on public.products;
create trigger auto_sku
  before insert or update on public.products
  for each row execute function public.auto_sku_trigger();

drop trigger if exists auto_sku on public.product_variants;
create trigger auto_sku
  before insert or update on public.product_variants
  for each row execute function public.auto_sku_trigger();

-- Generation helper is internal; triggers run as definer.
revoke all on function public.next_orv_sku() from public, anon, authenticated;
revoke all on function public.auto_sku_trigger() from public, anon, authenticated;
