-- ============================================================================
-- ORVIO full business system migration
-- Target: Supabase Postgres 17, project rbzpvggxpbaaghgdaaab
-- Date:   2027-01-01
--
-- SAFETY / DESIGN NOTES
-- * Additive and data-preserving: no existing table or row is dropped.
--   The only objects dropped and recreated are the two reporting views
--   (business_profit, business_summary) and RLS policies, which are
--   replaced by stricter admin/staff policies below.
-- * Idempotent-ish: IF NOT EXISTS / ON CONFLICT DO NOTHING /
--   DROP POLICY IF EXISTS / constraint-existence checks throughout, so a
--   re-run after a successful run is a no-op in substance. It is NOT a
--   general schema-diff tool: CREATE TABLE IF NOT EXISTS will not add
--   columns to a table that some other process created with a different
--   shape.
-- * Transaction-safe: no CREATE INDEX CONCURRENTLY, no VACUUM, nothing
--   that cannot run inside a transaction. Run the whole file as one unit.
-- * Money is numeric(14,2); unit costs are numeric(14,4) because landed
--   cost allocation and weighted-average cost need sub-paisa precision.
-- * Revenue / profit recognition is DELIVERED-ONLY everywhere
--   (dashboard_stats, profit_loss, business_profit, business_summary).
--   Shipped-but-not-delivered orders are not revenue: COD cash has not
--   been collected and the parcel can still come back. Delivery charge
--   is excluded from revenue (it is a pass-through courier cost) and is
--   reported separately as delivery_income in profit_loss.
-- * Inventory model: product_variants is the source of truth.
--   variant.stock    = available-to-sell units. Reserving an order moves
--                      units OUT of stock into reserved, so stock is
--                      always the sellable number the frontend shows.
--   variant.reserved = units held for new/pending orders.
--   variant.damaged / variant.returned = tracking buckets adjusted via
--                      adjust_stock; a returned order restores units to
--                      stock AND increments returned as a counter.
--   products.stock / reserved_stock / damaged_stock / returned_stock /
--   avg_cost are legacy mirrors, kept in sync by sync_product_mirror().
-- * Weighted-average cost: on receive_purchase,
--     new_avg = (old_qty * old_avg + qty * landed_unit_cost)
--               / (old_qty + qty)
--   where old_qty = stock + reserved (units owned and sellable/reserved)
--   and landed_unit_cost includes each item's proportional share of
--   shipping/transport/packaging/other costs minus discount.
--   order_items.unit_cost snapshots variant.avg_cost at order time, so
--   later purchases never rewrite historical COGS.
-- * All RPCs are SECURITY DEFINER with search_path pinned to public and
--   check the caller's role via auth.uid() + staff_roles themselves.
--   They therefore fail closed ('Forbidden') when called without a user
--   JWT, e.g. from the Supabase SQL editor as postgres.
-- ============================================================================

BEGIN;
SET LOCAL search_path TO public;
SET LOCAL lock_timeout TO '15s';

-- Legacy generated columns (verified 2027-01-01): orders.cod_amount was
-- GENERATED ALWAYS AS (product_total + delivery_charge - advance_payment)
-- and order_items.subtotal AS (quantity * unit_price). Both ignore the new
-- discount fields, so drop the generation expression (values preserved,
-- columns become ordinary) and let RPCs maintain them.
ALTER TABLE orders ALTER COLUMN cod_amount DROP EXPRESSION IF EXISTS;
ALTER TABLE order_items ALTER COLUMN subtotal DROP EXPRESSION IF EXISTS;

-- Legacy order triggers (verified 2027-01-01) enforce the old workflow:
-- orders must start 'pending', only pending->confirmed/cancelled,
-- confirmed->shipped/cancelled, shipped->delivered/returned,
-- delivered->returned, stock deducted on products.stock, items editable
-- only while pending. The new RPC workflow (11 statuses, variant stock,
-- reserve/deduct/restore exactly once) supersedes them; keeping them would
-- double-deduct stock and block valid statuses. Drop the three workflow
-- triggers (functions retained for reference); keep the delete guard.
DROP TRIGGER IF EXISTS enforce_initial_order_status ON orders;
DROP TRIGGER IF EXISTS order_stock_update ON orders;
DROP TRIGGER IF EXISTS protect_order_items ON order_items;

-- ----------------------------------------------------------------------------
-- 0. Drop ALL existing policies on the five legacy tables.
--    The current permissive duplicates (moderator effectively has ALL on
--    products/orders/order_items/expenses) are replaced in section 9.
-- ----------------------------------------------------------------------------
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT policyname, tablename FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('staff_roles','products','orders','order_items','expenses')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', r.policyname, r.tablename);
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- 1. Role helpers + updated_at trigger function.
--    SECURITY DEFINER so they can read staff_roles regardless of its RLS;
--    STABLE so policies/views can use them in an InitPlan: (SELECT is_admin()).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM public.staff_roles sr
    WHERE sr.user_id = auth.uid() AND sr.role = 'admin'
  );
END $$;

CREATE OR REPLACE FUNCTION public.is_staff()
RETURNS boolean
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM public.staff_roles sr
    WHERE sr.user_id = auth.uid() AND sr.role IN ('admin','moderator')
  );
END $$;

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql SET search_path = public
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- staff_roles: one row per user (needed for set_staff_role upsert).
CREATE UNIQUE INDEX IF NOT EXISTS staff_roles_user_id_key
  ON public.staff_roles (user_id);

-- ----------------------------------------------------------------------------
-- 2. Extend legacy tables (additive only).
-- ----------------------------------------------------------------------------
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS category       text,
  ADD COLUMN IF NOT EXISTS brand          text,
  ADD COLUMN IF NOT EXISTS description    text,
  ADD COLUMN IF NOT EXISTS barcode        text,
  ADD COLUMN IF NOT EXISTS discount_price numeric(14,2),
  ADD COLUMN IF NOT EXISTS supplier_id    bigint,
  ADD COLUMN IF NOT EXISTS status         text NOT NULL DEFAULT 'active',
  ADD COLUMN IF NOT EXISTS image_url      text,
  ADD COLUMN IF NOT EXISTS avg_cost       numeric(14,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS reserved_stock int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS damaged_stock  int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS returned_stock int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS updated_at     timestamptz NOT NULL DEFAULT now();

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS customer_id    bigint,
  ADD COLUMN IF NOT EXISTS order_number   text,
  ADD COLUMN IF NOT EXISTS alt_phone      text,
  ADD COLUMN IF NOT EXISTS district       text,
  ADD COLUMN IF NOT EXISTS upazila        text,
  ADD COLUMN IF NOT EXISTS notes          text,
  ADD COLUMN IF NOT EXISTS discount       numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS total_amount   numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS due_amount     numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS payment_method text,
  ADD COLUMN IF NOT EXISTS source         text NOT NULL DEFAULT 'Facebook',
  ADD COLUMN IF NOT EXISTS stock_state    text NOT NULL DEFAULT 'none',
  ADD COLUMN IF NOT EXISTS updated_at     timestamptz NOT NULL DEFAULT now();

ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS variant_id bigint,
  ADD COLUMN IF NOT EXISTS size       text,
  ADD COLUMN IF NOT EXISTS color      text,
  ADD COLUMN IF NOT EXISTS discount   numeric(14,2) NOT NULL DEFAULT 0;

ALTER TABLE public.expenses
  ADD COLUMN IF NOT EXISTS payment_method text,
  ADD COLUMN IF NOT EXISTS paid_by        text,
  ADD COLUMN IF NOT EXISTS reference      text,
  ADD COLUMN IF NOT EXISTS receipt_url    text,
  ADD COLUMN IF NOT EXISTS updated_at     timestamptz NOT NULL DEFAULT now();

-- Check constraints, added NOT VALID then validated (orders/expenses are
-- empty; products has the single TEST-001 row, which satisfies these).
DO $$
DECLARE c record;
BEGIN
  FOR c IN
    SELECT * FROM (VALUES
      ('staff_roles','staff_roles_role_check',
       'role IN (''admin'',''moderator'')'),
      ('products','products_status_check',
       'status IN (''active'',''inactive'',''archived'')'),
      ('products','products_stock_nonneg_check',
       'stock >= 0 AND reserved_stock >= 0 AND damaged_stock >= 0 AND returned_stock >= 0'),
      ('products','products_prices_nonneg_check',
       'coalesce(purchase_price,0) >= 0 AND coalesce(selling_price,0) >= 0 AND coalesce(discount_price,0) >= 0 AND avg_cost >= 0'),
      ('orders','orders_status_check',
       'status IN (''new'',''pending'',''confirmed'',''processing'',''packed'',''ready_to_ship'',''shipped'',''delivered'',''cancelled'',''returned'',''exchange'')'),
      ('orders','orders_stock_state_check',
       'stock_state IN (''none'',''reserved'',''deducted'',''restored'')'),
      ('orders','orders_amounts_nonneg_check',
       'coalesce(product_total,0) >= 0 AND coalesce(delivery_charge,0) >= 0 AND coalesce(advance_payment,0) >= 0 AND coalesce(cod_amount,0) >= 0 AND discount >= 0 AND total_amount >= 0 AND due_amount >= 0'),
      ('order_items','order_items_qty_price_check',
       'quantity > 0 AND coalesce(unit_price,0) >= 0 AND coalesce(unit_cost,0) >= 0 AND discount >= 0'),
      ('expenses','expenses_amount_nonneg_check',
       'coalesce(amount,0) >= 0')
    ) AS t(tbl, con, expr)
  LOOP
    IF NOT EXISTS (
      SELECT 1 FROM pg_constraint
      WHERE conname = c.con AND conrelid = ('public.' || c.tbl)::regclass
    ) THEN
      EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I CHECK (%s) NOT VALID',
                     c.tbl, c.con, c.expr);
    END IF;
    EXECUTE format('ALTER TABLE public.%I VALIDATE CONSTRAINT %I', c.tbl, c.con);
  END LOOP;
END $$;

-- SKU unique where present; order_number unique where present.
CREATE UNIQUE INDEX IF NOT EXISTS products_sku_unique_idx
  ON public.products (sku) WHERE sku IS NOT NULL AND sku <> '';
CREATE UNIQUE INDEX IF NOT EXISTS orders_order_number_key
  ON public.orders (order_number) WHERE order_number IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 3. New tables.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.categories (
  id         bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  name       text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.suppliers (
  id            bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  name          text NOT NULL,
  company       text,
  phone         text,
  email         text,
  address       text,
  country       text,
  website       text,
  payment_terms text,
  notes         text,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.product_variants (
  id              bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  product_id      bigint NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  size            text,
  color           text,
  sku             text,
  barcode         text,
  stock           int NOT NULL DEFAULT 0 CHECK (stock >= 0),
  reserved        int NOT NULL DEFAULT 0 CHECK (reserved >= 0),
  damaged         int NOT NULL DEFAULT 0 CHECK (damaged >= 0),
  returned        int NOT NULL DEFAULT 0 CHECK (returned >= 0),
  low_stock_limit int NOT NULL DEFAULT 5 CHECK (low_stock_limit >= 0),
  purchase_price  numeric(14,2) NOT NULL DEFAULT 0 CHECK (purchase_price >= 0),
  selling_price   numeric(14,2) NOT NULL DEFAULT 0 CHECK (selling_price >= 0),
  discount_price  numeric(14,2) CHECK (discount_price IS NULL OR discount_price >= 0),
  avg_cost        numeric(14,4) NOT NULL DEFAULT 0 CHECK (avg_cost >= 0),
  status          text NOT NULL DEFAULT 'active'
                  CHECK (status IN ('active','inactive','archived')),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  -- Note: NULL size/color rows are distinct under this unique constraint
  -- (standard Postgres semantics); the backfill guards with NOT EXISTS.
  UNIQUE (product_id, size, color)
);
CREATE UNIQUE INDEX IF NOT EXISTS product_variants_sku_unique_idx
  ON public.product_variants (sku) WHERE sku IS NOT NULL AND sku <> '';

CREATE TABLE IF NOT EXISTS public.product_images (
  id         bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  product_id bigint NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  variant_id bigint REFERENCES public.product_variants(id) ON DELETE SET NULL,
  url        text NOT NULL,
  sort_order int NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.customers (
  id         bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  name       text NOT NULL,
  phone      text NOT NULL UNIQUE,
  alt_phone  text,
  address    text,
  district   text,
  upazila    text,
  notes      text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.purchases (
  id              bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  supplier_id     bigint REFERENCES public.suppliers(id) ON DELETE SET NULL,
  purchase_date   date NOT NULL DEFAULT ((now() AT TIME ZONE 'Asia/Dhaka')::date),
  subtotal        numeric(14,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  discount        numeric(14,2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
  shipping_cost   numeric(14,2) NOT NULL DEFAULT 0 CHECK (shipping_cost >= 0),
  transport_cost  numeric(14,2) NOT NULL DEFAULT 0 CHECK (transport_cost >= 0),
  packaging_cost  numeric(14,2) NOT NULL DEFAULT 0 CHECK (packaging_cost >= 0),
  other_cost      numeric(14,2) NOT NULL DEFAULT 0 CHECK (other_cost >= 0),
  total_landed    numeric(14,2) NOT NULL DEFAULT 0 CHECK (total_landed >= 0),
  payment_status  text NOT NULL DEFAULT 'unpaid'
                  CHECK (payment_status IN ('unpaid','partial','paid')),
  notes           text,
  invoice_url     text,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.purchase_items (
  id               bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  purchase_id      bigint NOT NULL REFERENCES public.purchases(id) ON DELETE CASCADE,
  variant_id       bigint REFERENCES public.product_variants(id) ON DELETE RESTRICT,
  product_id       bigint REFERENCES public.products(id) ON DELETE RESTRICT,
  quantity         int NOT NULL CHECK (quantity > 0),
  unit_price       numeric(14,2) NOT NULL DEFAULT 0 CHECK (unit_price >= 0),
  landed_unit_cost numeric(14,4) NOT NULL DEFAULT 0 CHECK (landed_unit_cost >= 0),
  subtotal         numeric(14,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  created_at       timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.accounts (
  id              bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  name            text NOT NULL,
  method          text NOT NULL UNIQUE
                  CHECK (method IN ('Cash','bKash','Nagad','Bank','Other')),
  opening_balance numeric(14,2) NOT NULL DEFAULT 0,
  is_active       boolean NOT NULL DEFAULT true,
  created_at      timestamptz NOT NULL DEFAULT now()
);

-- Single money ledger. account_transactions is a VIEW over this table
-- (section 8), so there is exactly one place money movement is recorded.
CREATE TABLE IF NOT EXISTS public.payments (
  id             bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  direction      text NOT NULL CHECK (direction IN ('in','out')),
  amount         numeric(14,2) NOT NULL CHECK (amount > 0),
  method         text,
  account_id     bigint REFERENCES public.accounts(id) ON DELETE SET NULL,
  category       text,
  reference_type text,
  reference_id   bigint,
  notes          text,
  payment_date   date NOT NULL DEFAULT ((now() AT TIME ZONE 'Asia/Dhaka')::date),
  created_by     uuid,
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.stock_movements (
  id             bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  variant_id     bigint REFERENCES public.product_variants(id) ON DELETE SET NULL,
  product_id     bigint REFERENCES public.products(id) ON DELETE SET NULL,
  movement_type  text NOT NULL,
  -- Signed change to the bucket the movement acted on (available stock
  -- for sale/purchase/reserve/unreserve/restore/adjustment, the reserved
  -- bucket for a sale deducted from a reservation, the damaged/returned
  -- bucket for bucket adjustments). stock_after is always the variant's
  -- available stock after the movement.
  quantity       int NOT NULL,
  stock_after    int,
  reference_type text,
  reference_id   bigint,
  reason         text,
  created_by     uuid,
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.courier_shipments (
  id              bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  order_id        bigint NOT NULL UNIQUE REFERENCES public.orders(id) ON DELETE CASCADE,
  courier         text NOT NULL DEFAULT 'Steadfast',
  consignment_id  text,
  tracking_code   text,
  cod_amount      numeric(14,2),
  delivery_charge numeric(14,2),
  status          text NOT NULL DEFAULT 'not_booked',
  notes           text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.business_settings (
  key        text PRIMARY KEY,
  value      jsonb NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.activity_logs (
  id          bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  actor       uuid,
  action      text NOT NULL,
  entity_type text,
  entity_id   text,
  details     jsonb,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.notifications (
  id         bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  title      text NOT NULL,
  body       text,
  is_read    boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.returns_exchanges (
  id            bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  order_id      bigint NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  type          text NOT NULL CHECK (type IN ('return','exchange')),
  reason        text,
  refund_amount numeric(14,2) NOT NULL DEFAULT 0 CHECK (refund_amount >= 0),
  status        text NOT NULL DEFAULT 'open',
  created_at    timestamptz NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 4. Foreign keys from legacy tables to new tables (and legacy-to-legacy
--    links, in case they were never declared). Added only if a constraint
--    of that name does not already exist.
-- ----------------------------------------------------------------------------
DO $$
DECLARE c record;
BEGIN
  FOR c IN
    SELECT * FROM (VALUES
      ('products','products_supplier_id_fkey',
       'FOREIGN KEY (supplier_id) REFERENCES public.suppliers(id) ON DELETE SET NULL'),
      ('orders','orders_customer_id_fkey',
       'FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE SET NULL'),
      ('order_items','order_items_variant_id_fkey',
       'FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE RESTRICT'),
      ('order_items','order_items_order_id_fkey',
       'FOREIGN KEY (order_id) REFERENCES public.orders(id) ON DELETE CASCADE'),
      ('order_items','order_items_product_id_fkey',
       'FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE RESTRICT')
    ) AS t(tbl, con, defn)
  LOOP
    IF NOT EXISTS (
      SELECT 1 FROM pg_constraint
      WHERE conname = c.con AND conrelid = ('public.' || c.tbl)::regclass
    ) THEN
      EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s',
                     c.tbl, c.con, c.defn);
    END IF;
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- 5. Indexes on FKs, status, dates, phone, sku, barcode.
-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS products_category_idx    ON public.products (category);
CREATE INDEX IF NOT EXISTS products_status_idx      ON public.products (status);
CREATE INDEX IF NOT EXISTS products_supplier_id_idx ON public.products (supplier_id);
CREATE INDEX IF NOT EXISTS products_barcode_idx     ON public.products (barcode);
CREATE INDEX IF NOT EXISTS product_variants_product_id_idx ON public.product_variants (product_id);
CREATE INDEX IF NOT EXISTS product_variants_barcode_idx    ON public.product_variants (barcode);
CREATE INDEX IF NOT EXISTS product_variants_status_stock_idx ON public.product_variants (status, stock);
CREATE INDEX IF NOT EXISTS product_images_product_id_idx ON public.product_images (product_id, sort_order);
CREATE INDEX IF NOT EXISTS product_images_variant_id_idx ON public.product_images (variant_id);
CREATE INDEX IF NOT EXISTS customers_name_idx       ON public.customers (name);
CREATE INDEX IF NOT EXISTS orders_customer_id_idx   ON public.orders (customer_id);
CREATE INDEX IF NOT EXISTS orders_status_idx        ON public.orders (status);
CREATE INDEX IF NOT EXISTS orders_created_at_idx    ON public.orders (created_at DESC);
CREATE INDEX IF NOT EXISTS orders_phone_idx         ON public.orders (phone);
CREATE INDEX IF NOT EXISTS orders_stock_state_idx   ON public.orders (stock_state);
CREATE INDEX IF NOT EXISTS order_items_order_id_idx   ON public.order_items (order_id);
CREATE INDEX IF NOT EXISTS order_items_variant_id_idx ON public.order_items (variant_id);
CREATE INDEX IF NOT EXISTS order_items_product_id_idx ON public.order_items (product_id);
CREATE INDEX IF NOT EXISTS expenses_expense_date_idx ON public.expenses (expense_date DESC);
CREATE INDEX IF NOT EXISTS expenses_category_idx     ON public.expenses (category);
CREATE INDEX IF NOT EXISTS suppliers_phone_idx       ON public.suppliers (phone);
CREATE INDEX IF NOT EXISTS purchases_supplier_id_idx ON public.purchases (supplier_id);
CREATE INDEX IF NOT EXISTS purchases_purchase_date_idx ON public.purchases (purchase_date DESC);
CREATE INDEX IF NOT EXISTS purchases_payment_status_idx ON public.purchases (payment_status);
CREATE INDEX IF NOT EXISTS purchase_items_purchase_id_idx ON public.purchase_items (purchase_id);
CREATE INDEX IF NOT EXISTS purchase_items_variant_id_idx  ON public.purchase_items (variant_id);
CREATE INDEX IF NOT EXISTS payments_account_id_idx   ON public.payments (account_id);
CREATE INDEX IF NOT EXISTS payments_payment_date_idx ON public.payments (payment_date DESC);
CREATE INDEX IF NOT EXISTS payments_reference_idx    ON public.payments (reference_type, reference_id);
CREATE INDEX IF NOT EXISTS payments_category_idx     ON public.payments (category, direction);
CREATE INDEX IF NOT EXISTS stock_movements_variant_id_idx ON public.stock_movements (variant_id);
CREATE INDEX IF NOT EXISTS stock_movements_created_at_idx ON public.stock_movements (created_at DESC);
CREATE INDEX IF NOT EXISTS stock_movements_reference_idx  ON public.stock_movements (reference_type, reference_id);
CREATE INDEX IF NOT EXISTS courier_shipments_status_idx   ON public.courier_shipments (status);
CREATE INDEX IF NOT EXISTS courier_shipments_tracking_idx ON public.courier_shipments (tracking_code);
CREATE INDEX IF NOT EXISTS activity_logs_created_at_idx ON public.activity_logs (created_at DESC);
CREATE INDEX IF NOT EXISTS activity_logs_entity_idx     ON public.activity_logs (entity_type, entity_id);
CREATE INDEX IF NOT EXISTS notifications_unread_idx     ON public.notifications (is_read, created_at DESC);
CREATE INDEX IF NOT EXISTS returns_exchanges_order_id_idx ON public.returns_exchanges (order_id);
CREATE INDEX IF NOT EXISTS returns_exchanges_status_idx   ON public.returns_exchanges (status);

-- updated_at triggers.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['products','orders','expenses','product_variants',
                           'customers','courier_shipments','business_settings']
  LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS set_updated_at ON public.%I', t);
    EXECUTE format(
      'CREATE TRIGGER set_updated_at BEFORE UPDATE ON public.%I '
      'FOR EACH ROW EXECUTE FUNCTION public.set_updated_at()', t);
  END LOOP;
END $$;

-- ----------------------------------------------------------------------------
-- 6. Seeds (ON CONFLICT DO NOTHING: re-runs never overwrite user edits).
-- ----------------------------------------------------------------------------
INSERT INTO public.categories (name) VALUES
  ('Baby Girl Dress'), ('Baby Boy Dress'), ('Romper'), ('Baby Shoes'),
  ('Socks'), ('Headband'), ('Gift Set'), ('Swaddle'), ('Accessories'),
  ('Newborn'), ('Unisex')
ON CONFLICT (name) DO NOTHING;

INSERT INTO public.accounts (name, method) VALUES
  ('Cash','Cash'), ('bKash','bKash'), ('Nagad','Nagad'),
  ('Bank','Bank'), ('Other','Other')
ON CONFLICT (method) DO NOTHING;

INSERT INTO public.business_settings (key, value) VALUES
  ('business',            '{"name":"ORVIO","currency":"BDT","timezone":"Asia/Dhaka"}'::jsonb),
  ('advance_rule',        '{"enabled":false,"amount":200}'::jsonb),
  ('low_stock_threshold', '{"value":5}'::jsonb),
  ('courier',             '{"provider":"Steadfast","configured":false}'::jsonb),
  ('payment_methods',     '["Cash","bKash","Nagad","Bank","Other"]'::jsonb)
ON CONFLICT (key) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 7. Backfill.
--    * products.avg_cost starts at purchase_price.
--    * Every existing product without a variant gets exactly one variant
--      carrying its size/color/sku/stock/prices (TEST-001: stock 10,
--      buy 250, sell 450). Guarded by NOT EXISTS, so re-runs add nothing.
--    * Any pre-existing order gets totals/order_number filled if missing
--      (orders is empty today; this is belt-and-braces).
--    * Legacy product mirrors are re-synced from variants.
-- ----------------------------------------------------------------------------
UPDATE public.products
SET avg_cost = coalesce(purchase_price, 0)
WHERE avg_cost = 0 AND coalesce(purchase_price, 0) > 0;

INSERT INTO public.product_variants
  (product_id, size, color, sku, barcode, stock, reserved, damaged, returned,
   low_stock_limit, purchase_price, selling_price, discount_price, avg_cost, status)
SELECT p.id, p.size, p.color, nullif(p.sku, ''), p.barcode,
       greatest(coalesce(p.stock, 0), 0), 0, 0, 0,
       coalesce(p.low_stock_limit, 5),
       coalesce(p.purchase_price, 0), coalesce(p.selling_price, 0),
       p.discount_price, coalesce(p.purchase_price, 0), p.status
FROM public.products p
WHERE NOT EXISTS (
  SELECT 1 FROM public.product_variants v WHERE v.product_id = p.id
)
ON CONFLICT DO NOTHING;

UPDATE public.product_variants
SET avg_cost = purchase_price
WHERE avg_cost = 0 AND purchase_price > 0;

UPDATE public.orders o
SET total_amount = greatest(coalesce(o.product_total,0) - o.discount
                            + coalesce(o.delivery_charge,0), 0),
    due_amount   = greatest(coalesce(o.product_total,0) - o.discount
                            + coalesce(o.delivery_charge,0)
                            - coalesce(o.advance_payment,0), 0),
    cod_amount   = CASE WHEN coalesce(o.cod_amount,0) = 0
                        THEN greatest(coalesce(o.product_total,0) - o.discount
                                      + coalesce(o.delivery_charge,0)
                                      - coalesce(o.advance_payment,0), 0)
                        ELSE o.cod_amount END
WHERE o.total_amount = 0 AND coalesce(o.product_total,0) > 0;

UPDATE public.orders o
SET order_number = 'ORV-'
  || to_char(coalesce(o.created_at, now()) AT TIME ZONE 'Asia/Dhaka', 'YYYYMMDD')
  || '-' || lpad(o.id::text, 6, '0')
WHERE o.order_number IS NULL;

UPDATE public.products p
SET stock          = coalesce(s.stock, p.stock),
    reserved_stock = coalesce(s.reserved, 0),
    damaged_stock  = coalesce(s.damaged, 0),
    returned_stock = coalesce(s.returned, 0),
    avg_cost       = CASE WHEN coalesce(s.qty,0) > 0
                          THEN s.cost_value / s.qty ELSE p.avg_cost END
FROM (
  SELECT product_id,
         sum(stock) AS stock, sum(reserved) AS reserved,
         sum(damaged) AS damaged, sum(returned) AS returned,
         sum(stock + reserved) AS qty,
         sum((stock + reserved) * avg_cost) AS cost_value
  FROM public.product_variants GROUP BY product_id
) s
WHERE s.product_id = p.id;

-- ----------------------------------------------------------------------------
-- 8. Internal helpers (not granted to authenticated; only the SECURITY
--    DEFINER RPCs below call them, as the function owner).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.log_activity(
  p_action text, p_entity_type text, p_entity_id text, p_details jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  INSERT INTO public.activity_logs (actor, action, entity_type, entity_id, details)
  VALUES (auth.uid(), p_action, p_entity_type, p_entity_id, p_details);
END $$;

CREATE OR REPLACE FUNCTION public.sync_product_mirror(p_product_id bigint)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  UPDATE public.products p
  SET stock          = coalesce(s.stock, 0),
      reserved_stock = coalesce(s.reserved, 0),
      damaged_stock  = coalesce(s.damaged, 0),
      returned_stock = coalesce(s.returned, 0),
      avg_cost       = CASE WHEN coalesce(s.qty,0) > 0
                            THEN s.cost_value / s.qty ELSE p.avg_cost END
  FROM (
    SELECT sum(stock) AS stock, sum(reserved) AS reserved,
           sum(damaged) AS damaged, sum(returned) AS returned,
           sum(stock + reserved) AS qty,
           sum((stock + reserved) * avg_cost) AS cost_value
    FROM public.product_variants WHERE product_id = p_product_id
  ) s
  WHERE p.id = p_product_id;
END $$;

-- Apply one stock operation to every item of an order, exactly as directed
-- by the caller's stock_state transition. Variants are locked in id order
-- to avoid deadlocks between concurrent orders.
-- Operations: reserve, unreserve, deduct_direct, deduct_reserved, restore,
-- restore_returned, deducted_to_reserved, returned_bucket_add,
-- returned_bucket_remove.
CREATE OR REPLACE FUNCTION public.apply_order_stock(
  p_order_id bigint, p_operation text, p_from_status text, p_to_status text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  r record;
  v_after int;
  v_type text;
  v_qty int;
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_items
             WHERE order_id = p_order_id AND variant_id IS NULL) THEN
    RAISE EXCEPTION 'Order % has an item without a variant; stock cannot be moved', p_order_id;
  END IF;

  PERFORM v.id
  FROM public.product_variants v
  WHERE v.id IN (SELECT variant_id FROM public.order_items WHERE order_id = p_order_id)
  ORDER BY v.id
  FOR UPDATE;

  FOR r IN
    SELECT oi.variant_id, oi.product_id, oi.quantity, v.stock, v.sku
    FROM public.order_items oi
    JOIN public.product_variants v ON v.id = oi.variant_id
    WHERE oi.order_id = p_order_id
    ORDER BY oi.variant_id, oi.id
  LOOP
    IF p_operation IN ('reserve','deduct_direct') AND r.stock < r.quantity THEN
      RAISE EXCEPTION 'Insufficient stock for variant % (sku %): have %, need %',
        r.variant_id, coalesce(r.sku,'-'), r.stock, r.quantity;
    END IF;

    UPDATE public.product_variants v
    SET stock = v.stock + CASE
          WHEN p_operation = 'reserve'         THEN -r.quantity
          WHEN p_operation = 'unreserve'       THEN  r.quantity
          WHEN p_operation = 'deduct_direct'   THEN -r.quantity
          WHEN p_operation = 'restore'         THEN  r.quantity
          WHEN p_operation = 'restore_returned' THEN r.quantity
          ELSE 0 END,
        reserved = greatest(v.reserved + CASE
          WHEN p_operation = 'reserve'              THEN  r.quantity
          WHEN p_operation = 'unreserve'            THEN -r.quantity
          WHEN p_operation = 'deduct_reserved'      THEN -r.quantity
          WHEN p_operation = 'deducted_to_reserved' THEN  r.quantity
          ELSE 0 END, 0),
        returned = greatest(v.returned + CASE
          WHEN p_operation = 'restore_returned'    THEN  r.quantity
          WHEN p_operation = 'returned_bucket_add' THEN  r.quantity
          WHEN p_operation = 'returned_bucket_remove' THEN -r.quantity
          -- Re-selling a previously returned/exchanged order takes the
          -- units back out of the returned counter.
          WHEN p_operation IN ('reserve','deduct_direct')
               AND p_from_status IN ('returned','exchange') THEN -r.quantity
          ELSE 0 END, 0)
    WHERE v.id = r.variant_id
    RETURNING v.stock INTO v_after;

    v_type := CASE p_operation
      WHEN 'reserve' THEN 'reserve'
      WHEN 'unreserve' THEN 'unreserve'
      WHEN 'deduct_direct' THEN 'sale'
      WHEN 'deduct_reserved' THEN 'sale'
      WHEN 'restore' THEN 'restore'
      WHEN 'restore_returned' THEN 'return'
      WHEN 'deducted_to_reserved' THEN 'reserve'
      ELSE 'adjustment' END;
    v_qty := CASE
      WHEN p_operation IN ('reserve','deduct_direct','deduct_reserved',
                           'returned_bucket_remove') THEN -r.quantity
      ELSE r.quantity END;

    INSERT INTO public.stock_movements
      (variant_id, product_id, movement_type, quantity, stock_after,
       reference_type, reference_id, reason, created_by)
    VALUES (r.variant_id, r.product_id, v_type, v_qty, v_after,
            'order', p_order_id,
            p_operation || ' for order ' || p_order_id
              || ' (' || coalesce(p_from_status,'-') || ' -> '
              || coalesce(p_to_status,'-') || ')',
            auth.uid());
  END LOOP;

  PERFORM public.sync_product_mirror(pid)
  FROM (SELECT DISTINCT product_id AS pid FROM public.order_items
        WHERE order_id = p_order_id AND product_id IS NOT NULL) d;
END $$;

-- Keep the legacy products mirror correct even when an admin writes
-- product_variants directly (product create/edit forms), not only via RPCs.
CREATE OR REPLACE FUNCTION public.sync_product_mirror_trigger()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF TG_OP IN ('UPDATE','DELETE') THEN
    PERFORM public.sync_product_mirror(OLD.product_id);
  END IF;
  IF TG_OP IN ('INSERT','UPDATE')
     AND (TG_OP = 'INSERT' OR NEW.product_id IS DISTINCT FROM OLD.product_id) THEN
    PERFORM public.sync_product_mirror(NEW.product_id);
  END IF;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS sync_product_mirror ON public.product_variants;
CREATE TRIGGER sync_product_mirror
  AFTER INSERT OR UPDATE OR DELETE ON public.product_variants
  FOR EACH ROW EXECUTE FUNCTION public.sync_product_mirror_trigger();

-- ----------------------------------------------------------------------------
-- 9. RPCs. All SECURITY DEFINER, search_path pinned, role checked inside.
-- ----------------------------------------------------------------------------

-- create_order(payload):
--   {customer:{name,phone,alt_phone,address,district,upazila,notes},
--    items:[{variant_id,quantity,unit_price,discount}],
--    delivery_charge,discount,advance_payment,payment_method,source,
--    notes,status}
-- Item discount is a LINE total: line subtotal = qty*unit_price - discount.
-- unit_price defaults to variant discount_price, else selling_price.
-- unit_cost snapshots variant.avg_cost. Totals:
--   product_total = sum(line subtotals)
--   total_amount  = product_total - discount + delivery_charge
--   due_amount    = total_amount - advance_payment;  cod_amount = due.
-- Stock: confirmed..delivered deducts immediately; new/pending reserves;
-- cancelled/returned/exchange move nothing. Any failure (e.g. insufficient
-- stock) rolls the whole order back.
CREATE OR REPLACE FUNCTION public.create_order(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_customer jsonb := coalesce(payload->'customer', '{}'::jsonb);
  v_customer_id bigint;
  v_cust public.customers%ROWTYPE;
  v_name text; v_phone text; v_address text;
  v_alt_phone text; v_district text; v_upazila text;
  v_status text := coalesce(nullif(payload->>'status',''), 'new');
  v_delivery numeric := coalesce(nullif(payload->>'delivery_charge','')::numeric, 0);
  v_discount numeric := coalesce(nullif(payload->>'discount','')::numeric, 0);
  v_advance  numeric := coalesce(nullif(payload->>'advance_payment','')::numeric, 0);
  v_method   text := nullif(payload->>'payment_method','');
  v_product_total numeric;
  v_total numeric; v_due numeric;
  v_order_id bigint;
  v_order_number text;
  v_stock_state text;
  v_account_id bigint;
  r record;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF payload IS NULL
     OR (CASE WHEN jsonb_typeof(payload->'items') = 'array' THEN jsonb_array_length(payload->'items') = 0 ELSE true END) THEN
    RAISE EXCEPTION 'Order must contain at least one item';
  END IF;
  IF v_status NOT IN ('new','pending','confirmed','processing','packed',
                      'ready_to_ship','shipped','delivered','cancelled',
                      'returned','exchange') THEN
    RAISE EXCEPTION 'Invalid order status: %', v_status;
  END IF;
  IF v_delivery < 0 OR v_discount < 0 OR v_advance < 0 THEN
    RAISE EXCEPTION 'Delivery charge, discount and advance must be >= 0';
  END IF;

  -- Validate items and lock variants in id order (deadlock avoidance).
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(payload->'items') e
    WHERE nullif(e->>'variant_id','') IS NULL
       OR coalesce(nullif(e->>'quantity','')::int, 0) <= 0
       OR coalesce(nullif(e->>'unit_price','')::numeric, 0) < 0
       OR coalesce(nullif(e->>'discount','')::numeric, 0) < 0
  ) THEN
    RAISE EXCEPTION 'Every item needs variant_id, quantity > 0, unit_price >= 0, discount >= 0';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(payload->'items') e
    LEFT JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint
    WHERE v.id IS NULL OR v.status <> 'active'
  ) THEN
    RAISE EXCEPTION 'One or more variants do not exist or are not active';
  END IF;
  PERFORM v.id FROM public.product_variants v
  WHERE v.id IN (SELECT (e->>'variant_id')::bigint
                 FROM jsonb_array_elements(payload->'items') e)
  ORDER BY v.id FOR UPDATE;

  SELECT coalesce(sum(
           (e->>'quantity')::int
             * coalesce(nullif(e->>'unit_price','')::numeric,
                        v.discount_price, v.selling_price)
           - coalesce(nullif(e->>'discount','')::numeric, 0)), 0)
  INTO v_product_total
  FROM jsonb_array_elements(payload->'items') e
  JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(payload->'items') e
    JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint
    WHERE coalesce(nullif(e->>'discount','')::numeric, 0)
          > (e->>'quantity')::int
            * coalesce(nullif(e->>'unit_price','')::numeric,
                       v.discount_price, v.selling_price)
  ) THEN
    RAISE EXCEPTION 'Item discount exceeds line value';
  END IF;

  v_total := v_product_total - v_discount + v_delivery;
  IF v_total < 0 THEN
    RAISE EXCEPTION 'Order discount exceeds product total plus delivery charge';
  END IF;
  IF v_advance > v_total THEN
    RAISE EXCEPTION 'Advance payment % exceeds order total %', v_advance, v_total;
  END IF;
  v_due := v_total - v_advance;

  -- Customer: explicit id wins, otherwise upsert by exact phone.
  v_customer_id := nullif(coalesce(payload->>'customer_id',
                                   v_customer->>'id'), '')::bigint;
  IF v_customer_id IS NOT NULL THEN
    SELECT * INTO v_cust FROM public.customers WHERE id = v_customer_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Customer % not found', v_customer_id;
    END IF;
    v_name      := coalesce(nullif(v_customer->>'name',''), v_cust.name);
    v_phone     := coalesce(nullif(v_customer->>'phone',''), v_cust.phone);
    v_address   := coalesce(nullif(v_customer->>'address',''), v_cust.address);
    v_alt_phone := coalesce(nullif(v_customer->>'alt_phone',''), v_cust.alt_phone);
    v_district  := coalesce(nullif(v_customer->>'district',''), v_cust.district);
    v_upazila   := coalesce(nullif(v_customer->>'upazila',''), v_cust.upazila);
  ELSE
    v_name      := nullif(trim(coalesce(v_customer->>'name','')), '');
    v_phone     := nullif(trim(coalesce(v_customer->>'phone','')), '');
    v_address   := nullif(v_customer->>'address','');
    v_alt_phone := nullif(v_customer->>'alt_phone','');
    v_district  := nullif(v_customer->>'district','');
    v_upazila   := nullif(v_customer->>'upazila','');
    IF v_name IS NULL OR v_phone IS NULL THEN
      RAISE EXCEPTION 'Customer name and phone are required';
    END IF;
    INSERT INTO public.customers
      (name, phone, alt_phone, address, district, upazila, notes)
    VALUES (v_name, v_phone, v_alt_phone, v_address, v_district, v_upazila,
            nullif(v_customer->>'notes',''))
    ON CONFLICT (phone) DO UPDATE
      SET name      = EXCLUDED.name,
          alt_phone = coalesce(EXCLUDED.alt_phone, public.customers.alt_phone),
          address   = coalesce(EXCLUDED.address,   public.customers.address),
          district  = coalesce(EXCLUDED.district,  public.customers.district),
          upazila   = coalesce(EXCLUDED.upazila,   public.customers.upazila),
          notes     = coalesce(EXCLUDED.notes,     public.customers.notes)
    RETURNING id INTO v_customer_id;
  END IF;

  v_stock_state := CASE
    WHEN v_status IN ('new','pending') THEN 'reserved'
    WHEN v_status IN ('confirmed','processing','packed','ready_to_ship',
                      'shipped','delivered') THEN 'deducted'
    ELSE 'none' END;

  INSERT INTO public.orders
    (customer_id, customer_name, phone, alt_phone, address, district, upazila,
     notes, product_total, delivery_charge, discount, total_amount,
     advance_payment, due_amount, cod_amount, payment_method, source,
     status, stock_state)
  VALUES
    (v_customer_id, v_name, v_phone, v_alt_phone, v_address, v_district,
     v_upazila, nullif(payload->>'notes',''), v_product_total, v_delivery,
     v_discount, v_total, v_advance, v_due, v_due, v_method,
     coalesce(nullif(payload->>'source',''), 'Facebook'),
     v_status, 'none')
  RETURNING id INTO v_order_id;

  v_order_number := 'ORV-'
    || to_char(now() AT TIME ZONE 'Asia/Dhaka', 'YYYYMMDD')
    || '-' || lpad(v_order_id::text, 6, '0');
  UPDATE public.orders SET order_number = v_order_number WHERE id = v_order_id;

  FOR r IN
    SELECT (e->>'variant_id')::bigint AS variant_id,
           (e->>'quantity')::int AS quantity,
           coalesce(nullif(e->>'unit_price','')::numeric,
                    v.discount_price, v.selling_price) AS unit_price,
           coalesce(nullif(e->>'discount','')::numeric, 0) AS discount,
           v.product_id, v.size, v.color, v.avg_cost
    FROM jsonb_array_elements(payload->'items') e
    JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint
  LOOP
    INSERT INTO public.order_items
      (order_id, product_id, variant_id, size, color, quantity,
       unit_price, unit_cost, discount, subtotal)
    VALUES (v_order_id, r.product_id, r.variant_id, r.size, r.color,
            r.quantity, r.unit_price, r.avg_cost, r.discount,
            r.quantity * r.unit_price - r.discount);
  END LOOP;

  IF v_stock_state = 'reserved' THEN
    PERFORM public.apply_order_stock(v_order_id, 'reserve', NULL, v_status);
  ELSIF v_stock_state = 'deducted' THEN
    PERFORM public.apply_order_stock(v_order_id, 'deduct_direct', NULL, v_status);
  END IF;
  UPDATE public.orders SET stock_state = v_stock_state WHERE id = v_order_id;

  IF v_advance > 0 THEN
    SELECT id INTO v_account_id FROM public.accounts
    WHERE method = coalesce(v_method, 'Cash') AND is_active
    ORDER BY id LIMIT 1;
    INSERT INTO public.payments
      (direction, amount, method, account_id, category,
       reference_type, reference_id, notes, created_by)
    VALUES ('in', v_advance, coalesce(v_method, 'Cash'), v_account_id,
            'order_advance', 'order', v_order_id,
            'Advance for order ' || v_order_number, auth.uid());
  END IF;

  PERFORM public.log_activity('order_created', 'order', v_order_id::text,
    jsonb_build_object('order_number', v_order_number, 'status', v_status,
                       'total_amount', v_total, 'due_amount', v_due,
                       'advance_payment', v_advance));

  RETURN jsonb_build_object(
    'id', v_order_id, 'order_number', v_order_number,
    'customer_id', v_customer_id, 'status', v_status,
    'stock_state', v_stock_state, 'product_total', v_product_total,
    'total_amount', v_total, 'due_amount', v_due, 'cod_amount', v_due);
END $$;

-- update_order_status: stock moves exactly once per stock_state transition.
--   none     -> reserved : reserve          none     -> deducted : deduct
--   reserved -> deducted : deduct+unreserve reserved -> restored : unreserve
--   deducted -> restored : restore (+returned bucket if returned/exchange)
--   deducted -> reserved : back to reserved (available unchanged)
--   restored -> deducted : re-deduct        restored -> reserved : re-reserve
-- Exchange restores the old items; the replacement is a new order.
CREATE OR REPLACE FUNCTION public.update_order_status(
  p_order_id bigint, p_status text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_desired text;
  v_operation text;
  v_new_state text;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF p_status NOT IN ('new','pending','confirmed','processing','packed',
                      'ready_to_ship','shipped','delivered','cancelled',
                      'returned','exchange') THEN
    RAISE EXCEPTION 'Invalid order status: %', p_status;
  END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order % not found', p_order_id;
  END IF;
  IF v_order.status = p_status THEN
    RETURN jsonb_build_object('id', v_order.id, 'status', v_order.status,
      'previous_status', v_order.status, 'stock_state', v_order.stock_state);
  END IF;

  v_desired := CASE
    WHEN p_status IN ('new','pending') THEN 'reserved'
    WHEN p_status IN ('confirmed','processing','packed','ready_to_ship',
                      'shipped','delivered') THEN 'deducted'
    ELSE 'restored' END;  -- cancelled / returned / exchange

  v_operation := CASE
    WHEN v_order.stock_state = 'none'     AND v_desired = 'reserved' THEN 'reserve'
    WHEN v_order.stock_state = 'none'     AND v_desired = 'deducted' THEN 'deduct_direct'
    WHEN v_order.stock_state = 'reserved' AND v_desired = 'deducted' THEN 'deduct_reserved'
    WHEN v_order.stock_state = 'reserved' AND v_desired = 'restored' THEN 'unreserve'
    WHEN v_order.stock_state = 'deducted' AND v_desired = 'reserved' THEN 'deducted_to_reserved'
    WHEN v_order.stock_state = 'deducted' AND v_desired = 'restored'
         AND p_status IN ('returned','exchange') THEN 'restore_returned'
    WHEN v_order.stock_state = 'deducted' AND v_desired = 'restored' THEN 'restore'
    WHEN v_order.stock_state = 'restored' AND v_desired = 'deducted' THEN 'deduct_direct'
    WHEN v_order.stock_state = 'restored' AND v_desired = 'reserved' THEN 'reserve'
    WHEN v_order.stock_state = 'restored' AND v_desired = 'restored'
         AND v_order.status = 'cancelled'
         AND p_status IN ('returned','exchange') THEN 'returned_bucket_add'
    WHEN v_order.stock_state = 'restored' AND v_desired = 'restored'
         AND v_order.status IN ('returned','exchange')
         AND p_status = 'cancelled' THEN 'returned_bucket_remove'
    ELSE NULL END;

  IF v_operation IS NOT NULL THEN
    PERFORM public.apply_order_stock(
      p_order_id, v_operation, v_order.status, p_status);
  END IF;

  -- An order that never touched stock stays 'none' when cancelled.
  v_new_state := CASE WHEN v_order.stock_state = 'none' AND v_desired = 'restored'
                      THEN 'none' ELSE v_desired END;

  UPDATE public.orders
  SET status = p_status, stock_state = v_new_state
  WHERE id = p_order_id;

  IF p_status IN ('delivered','cancelled') THEN
    INSERT INTO public.notifications (title, body)
    VALUES ('Order ' || p_status,
            'Order ' || coalesce(v_order.order_number, '#' || p_order_id)
            || ' (' || coalesce(v_order.customer_name,'') || ') is now '
            || p_status || '.');
  END IF;

  PERFORM public.log_activity('order_status_changed', 'order',
    p_order_id::text,
    jsonb_build_object('order_number', v_order.order_number,
                       'from', v_order.status, 'to', p_status,
                       'stock_state', v_new_state));

  RETURN jsonb_build_object('id', p_order_id, 'status', p_status,
    'previous_status', v_order.status, 'stock_state', v_new_state,
    'order_number', v_order.order_number);
END $$;

-- receive_purchase(payload) -- ADMIN ONLY:
--   {supplier_id,purchase_date,items:[{variant_id,quantity,unit_price}],
--    discount,shipping_cost,transport_cost,packaging_cost,other_cost,
--    payment:{amount,method,account_id},notes,invoice_url}
-- Extra landed costs (shipping+transport+packaging+other-discount) are
-- allocated to items in proportion to item subtotal (by quantity if every
-- unit_price is 0); the last item absorbs rounding residue so allocated
-- landed totals sum exactly to total_landed. Variant avg_cost is updated
-- by weighted average; stock increases; payment out is recorded if given.
CREATE OR REPLACE FUNCTION public.receive_purchase(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_supplier_id bigint := nullif(payload->>'supplier_id','')::bigint;
  v_date date := coalesce(nullif(payload->>'purchase_date','')::date,
                          (now() AT TIME ZONE 'Asia/Dhaka')::date);
  v_discount  numeric := coalesce(nullif(payload->>'discount','')::numeric, 0);
  v_shipping  numeric := coalesce(nullif(payload->>'shipping_cost','')::numeric, 0);
  v_transport numeric := coalesce(nullif(payload->>'transport_cost','')::numeric, 0);
  v_packaging numeric := coalesce(nullif(payload->>'packaging_cost','')::numeric, 0);
  v_other     numeric := coalesce(nullif(payload->>'other_cost','')::numeric, 0);
  v_subtotal numeric; v_extra numeric; v_total_landed numeric;
  v_total_qty int; v_item_count int;
  v_purchase_id bigint;
  v_allocated numeric := 0;
  v_pay jsonb := coalesce(payload->'payment', '{}'::jsonb);
  v_pay_amount numeric := coalesce(nullif(v_pay->>'amount','')::numeric, 0);
  v_pay_method text := nullif(v_pay->>'method','');
  v_account_id bigint := nullif(v_pay->>'account_id','')::bigint;
  v_payment_status text;
  r record;
  v_item_subtotal numeric; v_share numeric;
  v_landed_total numeric; v_landed_unit numeric;
  v_old_qty int; v_new_avg numeric; v_stock_after int;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF payload IS NULL
     OR (CASE WHEN jsonb_typeof(payload->'items') = 'array' THEN jsonb_array_length(payload->'items') = 0 ELSE true END) THEN
    RAISE EXCEPTION 'Purchase must contain at least one item';
  END IF;
  IF v_discount < 0 OR v_shipping < 0 OR v_transport < 0
     OR v_packaging < 0 OR v_other < 0 OR v_pay_amount < 0 THEN
    RAISE EXCEPTION 'Purchase costs, discount and payment must be >= 0';
  END IF;
  IF v_supplier_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.suppliers WHERE id = v_supplier_id) THEN
    RAISE EXCEPTION 'Supplier % not found', v_supplier_id;
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(payload->'items') e
    WHERE nullif(e->>'variant_id','') IS NULL
       OR coalesce(nullif(e->>'quantity','')::int, 0) <= 0
       OR coalesce(nullif(e->>'unit_price','')::numeric, 0) < 0
  ) THEN
    RAISE EXCEPTION 'Every item needs variant_id, quantity > 0, unit_price >= 0';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(payload->'items') e
    LEFT JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint
    WHERE v.id IS NULL
  ) THEN
    RAISE EXCEPTION 'One or more variants do not exist';
  END IF;

  SELECT coalesce(sum((e->>'quantity')::int
                      * coalesce(nullif(e->>'unit_price','')::numeric,0)), 0),
         coalesce(sum((e->>'quantity')::int), 0),
         count(*)
  INTO v_subtotal, v_total_qty, v_item_count
  FROM jsonb_array_elements(payload->'items') e;

  v_extra := v_shipping + v_transport + v_packaging + v_other - v_discount;
  v_total_landed := v_subtotal + v_extra;
  IF v_total_landed < 0 THEN
    RAISE EXCEPTION 'Purchase discount exceeds subtotal plus landed costs';
  END IF;

  PERFORM v.id FROM public.product_variants v
  WHERE v.id IN (SELECT (e->>'variant_id')::bigint
                 FROM jsonb_array_elements(payload->'items') e)
  ORDER BY v.id FOR UPDATE;

  INSERT INTO public.purchases
    (supplier_id, purchase_date, subtotal, discount, shipping_cost,
     transport_cost, packaging_cost, other_cost, total_landed,
     payment_status, notes, invoice_url)
  VALUES (v_supplier_id, v_date, v_subtotal, v_discount, v_shipping,
          v_transport, v_packaging, v_other, v_total_landed, 'unpaid',
          nullif(payload->>'notes',''), nullif(payload->>'invoice_url',''))
  RETURNING id INTO v_purchase_id;

  FOR r IN
    SELECT t.ordinality,
           (t.value->>'variant_id')::bigint AS variant_id,
           (t.value->>'quantity')::int AS quantity,
           coalesce(nullif(t.value->>'unit_price','')::numeric, 0) AS unit_price
    FROM jsonb_array_elements(payload->'items')
         WITH ORDINALITY AS t(value, ordinality)
    ORDER BY t.ordinality
  LOOP
    v_item_subtotal := r.quantity * r.unit_price;
    v_share := CASE WHEN v_subtotal > 0 THEN v_item_subtotal / v_subtotal
                    ELSE r.quantity::numeric / v_total_qty END;
    IF r.ordinality < v_item_count THEN
      v_landed_total := round(v_item_subtotal + v_extra * v_share, 2);
    ELSE
      v_landed_total := v_total_landed - v_allocated;  -- absorb residue
    END IF;
    v_allocated := v_allocated + v_landed_total;
    v_landed_unit := v_landed_total / r.quantity;

    SELECT stock + reserved INTO v_old_qty
    FROM public.product_variants WHERE id = r.variant_id;

    UPDATE public.product_variants v
    SET avg_cost = (v_old_qty * v.avg_cost + r.quantity * v_landed_unit)
                   / (v_old_qty + r.quantity),
        stock = v.stock + r.quantity,
        purchase_price = r.unit_price
    WHERE v.id = r.variant_id
    RETURNING v.stock INTO v_stock_after;

    INSERT INTO public.purchase_items
      (purchase_id, variant_id, product_id, quantity, unit_price,
       landed_unit_cost, subtotal)
    SELECT v_purchase_id, r.variant_id, v.product_id, r.quantity,
           r.unit_price, v_landed_unit, v_item_subtotal
    FROM public.product_variants v WHERE v.id = r.variant_id;

    INSERT INTO public.stock_movements
      (variant_id, product_id, movement_type, quantity, stock_after,
       reference_type, reference_id, reason, created_by)
    SELECT r.variant_id, v.product_id, 'purchase', r.quantity, v_stock_after,
           'purchase', v_purchase_id,
           'Purchase #' || v_purchase_id || ' received', auth.uid()
    FROM public.product_variants v WHERE v.id = r.variant_id;
  END LOOP;

  PERFORM public.sync_product_mirror(pid)
  FROM (SELECT DISTINCT v.product_id AS pid
        FROM jsonb_array_elements(payload->'items') e
        JOIN public.product_variants v ON v.id = (e->>'variant_id')::bigint) d;

  IF v_pay_amount > 0 THEN
    IF v_account_id IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.accounts WHERE id = v_account_id) THEN
      RAISE EXCEPTION 'Account % not found', v_account_id;
    END IF;
    IF v_account_id IS NULL THEN
      SELECT id INTO v_account_id FROM public.accounts
      WHERE method = coalesce(v_pay_method, 'Cash') AND is_active
      ORDER BY id LIMIT 1;
    END IF;
    INSERT INTO public.payments
      (direction, amount, method, account_id, category,
       reference_type, reference_id, notes, payment_date, created_by)
    VALUES ('out', v_pay_amount, coalesce(v_pay_method, 'Cash'), v_account_id,
            'purchase', 'purchase', v_purchase_id,
            'Payment for purchase #' || v_purchase_id, v_date, auth.uid());
  END IF;

  v_payment_status := CASE
    WHEN v_total_landed = 0 OR v_pay_amount >= v_total_landed THEN 'paid'
    WHEN v_pay_amount > 0 THEN 'partial'
    ELSE 'unpaid' END;
  UPDATE public.purchases SET payment_status = v_payment_status
  WHERE id = v_purchase_id;

  PERFORM public.log_activity('purchase_received', 'purchase',
    v_purchase_id::text,
    jsonb_build_object('supplier_id', v_supplier_id, 'subtotal', v_subtotal,
                       'total_landed', v_total_landed,
                       'paid', v_pay_amount,
                       'payment_status', v_payment_status));

  RETURN jsonb_build_object('id', v_purchase_id, 'subtotal', v_subtotal,
    'total_landed', v_total_landed, 'payment_status', v_payment_status);
END $$;

-- adjust_stock: staff (admin or moderator). kind 'available' moves sellable
-- stock (never below 0); 'damaged'/'returned'/'reserved' adjust those
-- buckets only. Every adjustment is movement-logged with the actor.
CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_variant_id bigint, p_delta int, p_reason text,
  p_kind text DEFAULT 'available')
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v public.product_variants%ROWTYPE;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF p_kind NOT IN ('available','damaged','returned','reserved') THEN
    RAISE EXCEPTION 'Invalid adjustment kind: %', p_kind;
  END IF;
  SELECT * INTO v FROM public.product_variants
  WHERE id = p_variant_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Variant % not found', p_variant_id;
  END IF;
  IF p_delta = 0 THEN
    RETURN jsonb_build_object('variant_id', v.id, 'stock', v.stock,
      'reserved', v.reserved, 'damaged', v.damaged, 'returned', v.returned);
  END IF;
  IF (p_kind = 'available' AND v.stock + p_delta < 0)
     OR (p_kind = 'damaged'  AND v.damaged + p_delta < 0)
     OR (p_kind = 'returned' AND v.returned + p_delta < 0)
     OR (p_kind = 'reserved' AND v.reserved + p_delta < 0) THEN
    RAISE EXCEPTION 'Adjustment of % would make % negative for variant %',
      p_delta, p_kind, p_variant_id;
  END IF;

  UPDATE public.product_variants
  SET stock    = stock    + CASE WHEN p_kind = 'available' THEN p_delta ELSE 0 END,
      damaged  = damaged  + CASE WHEN p_kind = 'damaged'   THEN p_delta ELSE 0 END,
      returned = returned + CASE WHEN p_kind = 'returned'  THEN p_delta ELSE 0 END,
      reserved = reserved + CASE WHEN p_kind = 'reserved'  THEN p_delta ELSE 0 END
  WHERE id = p_variant_id
  RETURNING * INTO v;

  INSERT INTO public.stock_movements
    (variant_id, product_id, movement_type, quantity, stock_after,
     reference_type, reference_id, reason, created_by)
  VALUES (v.id, v.product_id,
          CASE WHEN p_kind = 'available' THEN 'adjustment'
               ELSE p_kind || '_adjustment' END,
          p_delta, v.stock, 'manual', v.id,
          coalesce(nullif(p_reason,''), 'Manual stock adjustment'),
          auth.uid());

  PERFORM public.sync_product_mirror(v.product_id);
  PERFORM public.log_activity('stock_adjusted', 'product_variant',
    v.id::text,
    jsonb_build_object('kind', p_kind, 'delta', p_delta,
                       'reason', p_reason, 'stock_after', v.stock));

  RETURN jsonb_build_object('variant_id', v.id, 'stock', v.stock,
    'reserved', v.reserved, 'damaged', v.damaged, 'returned', v.returned);
END $$;

-- record_payment(payload) -- ADMIN ONLY:
--   {direction,amount,method,account_id,category,reference_type,
--    reference_id,notes,payment_date}
-- reference_type 'order': money in increases advance_payment and reduces
-- due/cod; money out with category 'refund' reverses it.
-- reference_type 'purchase': payment_status is recomputed from the ledger.
CREATE OR REPLACE FUNCTION public.record_payment(payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_direction text := nullif(payload->>'direction','');
  v_amount numeric := coalesce(nullif(payload->>'amount','')::numeric, 0);
  v_method text := nullif(payload->>'method','');
  v_account_id bigint := nullif(payload->>'account_id','')::bigint;
  v_category text := nullif(payload->>'category','');
  v_ref_type text := nullif(payload->>'reference_type','');
  v_ref_id bigint := nullif(payload->>'reference_id','')::bigint;
  v_date date := coalesce(nullif(payload->>'payment_date','')::date,
                          (now() AT TIME ZONE 'Asia/Dhaka')::date);
  v_payment_id bigint;
  v_order public.orders%ROWTYPE;
  v_paid numeric; v_status text;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF v_direction NOT IN ('in','out') THEN
    RAISE EXCEPTION 'Payment direction must be in or out';
  END IF;
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'Payment amount must be > 0';
  END IF;
  IF v_account_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.accounts WHERE id = v_account_id) THEN
    RAISE EXCEPTION 'Account % not found', v_account_id;
  END IF;
  IF v_account_id IS NULL AND v_method IS NOT NULL THEN
    SELECT id INTO v_account_id FROM public.accounts
    WHERE method = v_method AND is_active ORDER BY id LIMIT 1;
  END IF;

  INSERT INTO public.payments
    (direction, amount, method, account_id, category,
     reference_type, reference_id, notes, payment_date, created_by)
  VALUES (v_direction, v_amount, v_method, v_account_id, v_category,
          v_ref_type, v_ref_id, nullif(payload->>'notes',''),
          v_date, auth.uid())
  RETURNING id INTO v_payment_id;

  IF v_ref_type = 'order' AND v_ref_id IS NOT NULL THEN
    SELECT * INTO v_order FROM public.orders WHERE id = v_ref_id FOR UPDATE;
    IF FOUND AND (v_direction = 'in' OR v_category = 'refund') THEN
      UPDATE public.orders o
      SET advance_payment = CASE WHEN v_direction = 'in'
                                 THEN coalesce(o.advance_payment,0) + v_amount
                                 ELSE greatest(coalesce(o.advance_payment,0) - v_amount, 0) END,
          due_amount = greatest(o.total_amount
                         - (CASE WHEN v_direction = 'in'
                                 THEN coalesce(o.advance_payment,0) + v_amount
                                 ELSE greatest(coalesce(o.advance_payment,0) - v_amount, 0) END), 0),
          cod_amount = greatest(o.total_amount
                         - (CASE WHEN v_direction = 'in'
                                 THEN coalesce(o.advance_payment,0) + v_amount
                                 ELSE greatest(coalesce(o.advance_payment,0) - v_amount, 0) END), 0)
      WHERE o.id = v_ref_id;
    END IF;
  ELSIF v_ref_type = 'purchase' AND v_ref_id IS NOT NULL THEN
    SELECT coalesce(sum(CASE WHEN direction = 'out' THEN amount
                             ELSE -amount END), 0)
    INTO v_paid
    FROM public.payments
    WHERE reference_type = 'purchase' AND reference_id = v_ref_id;
    SELECT CASE WHEN total_landed = 0 OR v_paid >= total_landed THEN 'paid'
                WHEN v_paid > 0 THEN 'partial' ELSE 'unpaid' END
    INTO v_status
    FROM public.purchases WHERE id = v_ref_id;
    IF v_status IS NOT NULL THEN
      UPDATE public.purchases SET payment_status = v_status WHERE id = v_ref_id;
    END IF;
  END IF;

  PERFORM public.log_activity('payment_recorded', 'payment',
    v_payment_id::text,
    jsonb_build_object('direction', v_direction, 'amount', v_amount,
                       'method', v_method, 'category', v_category,
                       'reference_type', v_ref_type,
                       'reference_id', v_ref_id));

  RETURN jsonb_build_object('id', v_payment_id, 'direction', v_direction,
    'amount', v_amount, 'account_id', v_account_id,
    'reference_type', v_ref_type, 'reference_id', v_ref_id);
END $$;

-- dashboard_stats(p_from, p_to): staff. Sales/profit are DELIVERED-ONLY,
-- revenue excludes delivery charge. Range applies to orders, sales,
-- purchases and expenses; stock, receivable, payable and cash are current
-- snapshots; recent_* are the latest rows overall. pending_orders counts
-- new+pending; confirmed_orders counts exactly 'confirmed'.
-- total_investment = all-time landed purchases + all-time expenses
-- (capital deployed); total_purchase_cost = purchases inside the range.
-- For moderators every finance key is NULL and recent_expenses is [].
CREATE OR REPLACE FUNCTION public.dashboard_stats(
  p_from date DEFAULT NULL, p_to date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_admin boolean := public.is_admin();
  v_to   date := coalesce(p_to, (now() AT TIME ZONE 'Asia/Dhaka')::date);
  -- Default range is the last 30 days so a NULL call cannot generate a
  -- multi-decade daily series.
  v_from date := coalesce(p_from, v_to - 29);
  v_total_sales numeric; v_cogs numeric; v_refunds numeric;
  v_daily jsonb; v_monthly jsonb; v_best jsonb;
  v_recent_orders jsonb; v_recent_expenses jsonb;
  v_recent_activity jsonb; v_low_items jsonb;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF v_from > v_to THEN
    RAISE EXCEPTION 'p_from must be on or before p_to';
  END IF;

  SELECT coalesce(sum(coalesce(product_total,0) - discount), 0)
  INTO v_total_sales
  FROM public.orders
  WHERE status = 'delivered'
    AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to;

  SELECT coalesce(sum(oi.quantity * coalesce(oi.unit_cost,0)), 0)
  INTO v_cogs
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE o.status = 'delivered'
    AND (o.created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to;

  SELECT coalesce(sum(amount), 0) INTO v_refunds
  FROM public.payments
  WHERE direction = 'out' AND category = 'refund'
    AND payment_date BETWEEN v_from AND v_to;

  SELECT coalesce(jsonb_agg(
           jsonb_build_object('date', d::date, 'total', coalesce(s.total,0))
           ORDER BY d), '[]'::jsonb)
  INTO v_daily
  FROM generate_series(v_from, v_to, interval '1 day') d
  LEFT JOIN (
    SELECT (created_at AT TIME ZONE 'Asia/Dhaka')::date AS dt,
           sum(coalesce(product_total,0) - discount) AS total
    FROM public.orders WHERE status = 'delivered' GROUP BY 1
  ) s ON s.dt = d::date;

  SELECT coalesce(jsonb_agg(
           jsonb_build_object('month', to_char(d, 'YYYY-MM'),
                              'total', coalesce(s.total,0))
           ORDER BY d), '[]'::jsonb)
  INTO v_monthly
  FROM generate_series(date_trunc('month', v_from)::date,
                       date_trunc('month', v_to)::date,
                       interval '1 month') d
  LEFT JOIN (
    SELECT date_trunc('month',
             (created_at AT TIME ZONE 'Asia/Dhaka')::date)::date AS mt,
           sum(coalesce(product_total,0) - discount) AS total
    FROM public.orders WHERE status = 'delivered' GROUP BY 1
  ) s ON s.mt = d::date;

  SELECT coalesce(jsonb_agg(x ORDER BY x.quantity DESC), '[]'::jsonb)
  INTO v_best
  FROM (
    SELECT p.name AS name,
           sum(oi.quantity)::int AS quantity,
           sum(oi.subtotal) AS revenue
    FROM public.order_items oi
    JOIN public.orders o ON o.id = oi.order_id
    JOIN public.products p ON p.id = oi.product_id
    WHERE o.status = 'delivered'
      AND (o.created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to
    GROUP BY p.name
    ORDER BY sum(oi.quantity) DESC, sum(oi.subtotal) DESC
    LIMIT 5
  ) x;

  SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]'::jsonb)
  INTO v_recent_orders
  FROM (
    SELECT id, order_number, customer_name, phone, total_amount,
           due_amount, status, created_at
    FROM public.orders ORDER BY created_at DESC, id DESC LIMIT 10
  ) x;

  IF v_admin THEN
    SELECT coalesce(jsonb_agg(x ORDER BY x.expense_date DESC, x.id DESC),
                    '[]'::jsonb)
    INTO v_recent_expenses
    FROM (
      SELECT id, title, category, amount, expense_date, payment_method
      FROM public.expenses ORDER BY expense_date DESC, id DESC LIMIT 10
    ) x;
  ELSE
    v_recent_expenses := '[]'::jsonb;
  END IF;

  -- Moderators do not see finance-entity activity (amounts in details).
  SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]'::jsonb)
  INTO v_recent_activity
  FROM (
    SELECT id, actor, action, entity_type, entity_id, details, created_at
    FROM public.activity_logs
    WHERE v_admin OR coalesce(entity_type,'') NOT IN
          ('purchase','payment','expense','supplier','account','settings')
    ORDER BY created_at DESC, id DESC LIMIT 10
  ) x;

  SELECT coalesce(jsonb_agg(x ORDER BY x.stock ASC, x.name), '[]'::jsonb)
  INTO v_low_items
  FROM (
    SELECT v.id AS variant_id, v.product_id, p.name, v.size, v.color,
           v.sku, v.stock, v.low_stock_limit
    FROM public.product_variants v
    JOIN public.products p ON p.id = v.product_id
    WHERE v.status = 'active' AND p.status = 'active'
      AND v.stock <= v.low_stock_limit
    ORDER BY v.stock ASC, p.name LIMIT 20
  ) x;

  RETURN jsonb_build_object(
    'from', v_from, 'to', v_to,
    'total_investment', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(total_landed),0) FROM public.purchases)
      + (SELECT coalesce(sum(amount),0) FROM public.expenses) END,
    'total_purchase_cost', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(total_landed),0) FROM public.purchases
       WHERE purchase_date BETWEEN v_from AND v_to) END,
    'total_sales', v_total_sales,
    'total_orders', (SELECT count(*) FROM public.orders
      WHERE (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to),
    'pending_orders', (SELECT count(*) FROM public.orders
      WHERE status IN ('new','pending')
        AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to),
    'confirmed_orders', (SELECT count(*) FROM public.orders
      WHERE status = 'confirmed'
        AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to),
    'delivered_orders', (SELECT count(*) FROM public.orders
      WHERE status = 'delivered'
        AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to),
    'cancelled_orders', (SELECT count(*) FROM public.orders
      WHERE status = 'cancelled'
        AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to),
    'total_products', (SELECT count(*) FROM public.products
                       WHERE status = 'active'),
    'total_stock', (SELECT coalesce(sum(v.stock),0)
                    FROM public.product_variants v
                    JOIN public.products p ON p.id = v.product_id
                    WHERE v.status = 'active' AND p.status = 'active'),
    'low_stock', (SELECT count(*) FROM public.product_variants v
                  JOIN public.products p ON p.id = v.product_id
                  WHERE v.status = 'active' AND p.status = 'active'
                    AND v.stock > 0 AND v.stock <= v.low_stock_limit),
    'out_of_stock', (SELECT count(*) FROM public.product_variants v
                     JOIN public.products p ON p.id = v.product_id
                     WHERE v.status = 'active' AND p.status = 'active'
                       AND v.stock = 0),
    'total_expenses', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(amount),0) FROM public.expenses
       WHERE expense_date BETWEEN v_from AND v_to) END,
    'receivable', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(due_amount),0) FROM public.orders
       WHERE status NOT IN ('cancelled','returned','exchange')) END,
    'payable', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(greatest(pu.total_landed - coalesce(pay.paid,0), 0)),0)
       FROM public.purchases pu
       LEFT JOIN (
         SELECT reference_id,
                sum(CASE WHEN direction = 'out' THEN amount ELSE -amount END) AS paid
         FROM public.payments WHERE reference_type = 'purchase'
         GROUP BY reference_id
       ) pay ON pay.reference_id = pu.id) END,
    'gross_profit', CASE WHEN v_admin THEN v_total_sales - v_cogs END,
    'net_profit', CASE WHEN v_admin THEN
      v_total_sales - v_cogs - v_refunds
      - (SELECT coalesce(sum(amount),0) FROM public.expenses
         WHERE expense_date BETWEEN v_from AND v_to) END,
    'cash_balance', CASE WHEN v_admin THEN
      (SELECT coalesce(sum(opening_balance),0) FROM public.accounts
       WHERE is_active)
      + (SELECT coalesce(sum(CASE WHEN direction = 'in' THEN amount
                                  ELSE -amount END),0)
         FROM public.payments) END,
    'daily_sales', v_daily,
    'monthly_sales', v_monthly,
    'best_sellers', v_best,
    'recent_orders', v_recent_orders,
    'recent_expenses', v_recent_expenses,
    'recent_activity', v_recent_activity,
    'low_stock_items', v_low_items
  );
END $$;

-- profit_loss(p_from, p_to) -- ADMIN ONLY. Delivered-only revenue
-- (product_total - discount, delivery charge excluded), COGS from the
-- unit_cost snapshot on order_items, expenses by category, refunds from
-- payments out with category 'refund'. Defaults to current Dhaka month.
CREATE OR REPLACE FUNCTION public.profit_loss(
  p_from date DEFAULT NULL, p_to date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_to date := coalesce(p_to, (now() AT TIME ZONE 'Asia/Dhaka')::date);
  v_from date := coalesce(p_from, date_trunc('month', v_to)::date);
  v_revenue numeric; v_cogs numeric; v_delivery numeric;
  v_expenses numeric; v_refunds numeric; v_orders int;
  v_by_category jsonb; v_daily jsonb; v_monthly jsonb;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF v_from > v_to THEN
    RAISE EXCEPTION 'p_from must be on or before p_to';
  END IF;

  SELECT coalesce(sum(coalesce(product_total,0) - discount), 0),
         coalesce(sum(coalesce(delivery_charge,0)), 0),
         count(*)
  INTO v_revenue, v_delivery, v_orders
  FROM public.orders
  WHERE status = 'delivered'
    AND (created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to;

  SELECT coalesce(sum(oi.quantity * coalesce(oi.unit_cost,0)), 0)
  INTO v_cogs
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE o.status = 'delivered'
    AND (o.created_at AT TIME ZONE 'Asia/Dhaka')::date BETWEEN v_from AND v_to;

  SELECT coalesce(sum(amount), 0) INTO v_expenses
  FROM public.expenses WHERE expense_date BETWEEN v_from AND v_to;

  SELECT coalesce(sum(amount), 0) INTO v_refunds
  FROM public.payments
  WHERE direction = 'out' AND category = 'refund'
    AND payment_date BETWEEN v_from AND v_to;

  SELECT coalesce(jsonb_agg(x ORDER BY x.total DESC), '[]'::jsonb)
  INTO v_by_category
  FROM (
    SELECT coalesce(category, 'Uncategorized') AS category,
           sum(amount) AS total
    FROM public.expenses
    WHERE expense_date BETWEEN v_from AND v_to
    GROUP BY coalesce(category, 'Uncategorized')
  ) x;

  SELECT coalesce(jsonb_agg(
           jsonb_build_object(
             'date', d::date,
             'revenue', coalesce(s.revenue,0), 'total', coalesce(s.revenue,0),
             'cogs', coalesce(c.cogs,0),
             'gross_profit', coalesce(s.revenue,0) - coalesce(c.cogs,0),
             'expenses', coalesce(e.total,0),
             'net_profit', coalesce(s.revenue,0) - coalesce(c.cogs,0)
                           - coalesce(e.total,0))
           ORDER BY d), '[]'::jsonb)
  INTO v_daily
  FROM generate_series(v_from, v_to, interval '1 day') d
  LEFT JOIN (
    SELECT (created_at AT TIME ZONE 'Asia/Dhaka')::date AS dt,
           sum(coalesce(product_total,0) - discount) AS revenue
    FROM public.orders WHERE status = 'delivered' GROUP BY 1
  ) s ON s.dt = d::date
  LEFT JOIN (
    SELECT (o.created_at AT TIME ZONE 'Asia/Dhaka')::date AS dt,
           sum(oi.quantity * coalesce(oi.unit_cost,0)) AS cogs
    FROM public.order_items oi JOIN public.orders o ON o.id = oi.order_id
    WHERE o.status = 'delivered' GROUP BY 1
  ) c ON c.dt = d::date
  LEFT JOIN (
    SELECT expense_date AS dt, sum(amount) AS total
    FROM public.expenses GROUP BY 1
  ) e ON e.dt = d::date;

  SELECT coalesce(jsonb_agg(
           jsonb_build_object(
             'month', to_char(d, 'YYYY-MM'),
             'revenue', coalesce(s.revenue,0), 'total', coalesce(s.revenue,0),
             'cogs', coalesce(c.cogs,0),
             'gross_profit', coalesce(s.revenue,0) - coalesce(c.cogs,0),
             'expenses', coalesce(e.total,0),
             'net_profit', coalesce(s.revenue,0) - coalesce(c.cogs,0)
                           - coalesce(e.total,0))
           ORDER BY d), '[]'::jsonb)
  INTO v_monthly
  FROM generate_series(date_trunc('month', v_from)::date,
                       date_trunc('month', v_to)::date,
                       interval '1 month') d
  LEFT JOIN (
    SELECT date_trunc('month',
             (created_at AT TIME ZONE 'Asia/Dhaka')::date)::date AS mt,
           sum(coalesce(product_total,0) - discount) AS revenue
    FROM public.orders WHERE status = 'delivered' GROUP BY 1
  ) s ON s.mt = d::date
  LEFT JOIN (
    SELECT date_trunc('month',
             (o.created_at AT TIME ZONE 'Asia/Dhaka')::date)::date AS mt,
           sum(oi.quantity * coalesce(oi.unit_cost,0)) AS cogs
    FROM public.order_items oi JOIN public.orders o ON o.id = oi.order_id
    WHERE o.status = 'delivered' GROUP BY 1
  ) c ON c.mt = d::date
  LEFT JOIN (
    SELECT date_trunc('month', expense_date)::date AS mt, sum(amount) AS total
    FROM public.expenses GROUP BY 1
  ) e ON e.mt = d::date;

  RETURN jsonb_build_object(
    'from', v_from, 'to', v_to,
    'revenue', v_revenue, 'total_sales', v_revenue,
    'delivery_income', v_delivery,
    'delivered_orders', v_orders,
    'cogs', v_cogs,
    'gross_profit', v_revenue - v_cogs,
    'total_expenses', v_expenses,
    'expenses_by_category', v_by_category,
    'refunds', v_refunds,
    'net_profit', v_revenue - v_cogs - v_expenses - v_refunds,
    'daily', v_daily, 'daily_sales', v_daily,
    'monthly', v_monthly, 'monthly_sales', v_monthly
  );
END $$;

-- Staff administration -- ADMIN ONLY.
CREATE OR REPLACE FUNCTION public.staff_list()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE v_result jsonb;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  SELECT coalesce(jsonb_agg(
           jsonb_build_object('user_id', sr.user_id, 'email', u.email,
                              'role', sr.role)
           ORDER BY sr.role, u.email), '[]'::jsonb)
  INTO v_result
  FROM public.staff_roles sr
  LEFT JOIN auth.users u ON u.id = sr.user_id;
  RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION public.set_staff_role(
  p_user_id uuid, p_role text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE v_current text; v_admins int;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF p_role NOT IN ('admin','moderator') THEN
    RAISE EXCEPTION 'Role must be admin or moderator';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'User % not found', p_user_id;
  END IF;
  SELECT role INTO v_current FROM public.staff_roles WHERE user_id = p_user_id;
  IF p_user_id = auth.uid() AND p_role <> 'admin' THEN
    RAISE EXCEPTION 'You cannot demote yourself';
  END IF;
  IF v_current = 'admin' AND p_role <> 'admin' THEN
    SELECT count(*) INTO v_admins FROM public.staff_roles WHERE role = 'admin';
    IF v_admins <= 1 THEN
      RAISE EXCEPTION 'Cannot demote the last admin';
    END IF;
  END IF;
  INSERT INTO public.staff_roles (user_id, role)
  VALUES (p_user_id, p_role)
  ON CONFLICT (user_id) DO UPDATE SET role = EXCLUDED.role;
  PERFORM public.log_activity('staff_role_set', 'staff', p_user_id::text,
    jsonb_build_object('role', p_role, 'previous_role', v_current));
  RETURN jsonb_build_object('user_id', p_user_id, 'role', p_role);
END $$;

-- Settings: staff read only the safe keys (courier exposes just the
-- provider/configured flag; no credentials are ever stored here).
CREATE OR REPLACE FUNCTION public.get_settings()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE v_result jsonb;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  SELECT coalesce(jsonb_object_agg(key, value), '{}'::jsonb)
  INTO v_result
  FROM public.business_settings
  WHERE key IN ('business','advance_rule','low_stock_threshold',
                'payment_methods','courier');
  RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION public.update_setting(p_key text, p_value jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF nullif(trim(coalesce(p_key,'')), '') IS NULL OR p_value IS NULL THEN
    RAISE EXCEPTION 'Setting key and value are required';
  END IF;
  INSERT INTO public.business_settings (key, value)
  VALUES (p_key, p_value)
  ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
  PERFORM public.log_activity('setting_updated', 'settings', p_key,
    jsonb_build_object('value', p_value));
  RETURN jsonb_build_object('key', p_key, 'value', p_value);
END $$;

-- ----------------------------------------------------------------------------
-- 10. Views. All are security_invoker=false (owner reads the base tables,
--     bypassing their RLS) with an explicit is_admin()/is_staff() gate in
--     the view itself, plus security_barrier so the gate cannot be leaked
--     around by user-supplied predicates. A non-qualifying caller gets
--     zero rows. Moderators read products ONLY through product_catalog,
--     which deliberately omits purchase_price and avg_cost.
-- ----------------------------------------------------------------------------
DROP VIEW IF EXISTS public.business_summary CASCADE;
DROP VIEW IF EXISTS public.business_profit CASCADE;
DROP VIEW IF EXISTS public.account_transactions CASCADE;
DROP VIEW IF EXISTS public.account_balances CASCADE;
DROP VIEW IF EXISTS public.supplier_balances CASCADE;
DROP VIEW IF EXISTS public.customer_summary CASCADE;
DROP VIEW IF EXISTS public.product_catalog CASCADE;
DROP VIEW IF EXISTS public.low_stock_items CASCADE;

CREATE VIEW public.product_catalog
  WITH (security_invoker = false, security_barrier = true) AS
SELECT v.id AS id,
       v.id AS variant_id,
       p.id AS product_id,
       p.name,
       p.category,
       p.brand,
       p.description,
       coalesce(v.sku, nullif(p.sku,'')) AS sku,
       coalesce(v.barcode, p.barcode) AS barcode,
       coalesce(v.size, p.size) AS size,
       coalesce(v.color, p.color) AS color,
       coalesce(v.stock, p.stock, 0) AS stock,
       coalesce(v.reserved, p.reserved_stock, 0) AS reserved,
       coalesce(v.damaged, p.damaged_stock, 0) AS damaged,
       coalesce(v.returned, p.returned_stock, 0) AS returned,
       coalesce(v.low_stock_limit, p.low_stock_limit, 5) AS low_stock_limit,
       coalesce(v.selling_price, p.selling_price, 0) AS selling_price,
       coalesce(v.discount_price, p.discount_price) AS discount_price,
       coalesce(v.status, p.status) AS status,
       p.status AS product_status,
       coalesce(p.image_url, img.url) AS image_url,
       p.created_at,
       coalesce(v.updated_at, p.updated_at) AS updated_at
FROM public.products p
LEFT JOIN public.product_variants v ON v.product_id = p.id
LEFT JOIN LATERAL (
  SELECT url FROM public.product_images pi
  WHERE pi.product_id = p.id
    AND (pi.variant_id IS NULL OR pi.variant_id = v.id)
  ORDER BY pi.sort_order, pi.id LIMIT 1
) img ON true
WHERE public.is_staff();

CREATE VIEW public.low_stock_items
  WITH (security_invoker = false, security_barrier = true) AS
SELECT v.id AS id,
       v.id AS variant_id,
       v.product_id,
       p.name,
       p.category,
       v.size,
       v.color,
       v.sku,
       v.stock,
       v.reserved,
       v.low_stock_limit,
       v.selling_price,
       v.discount_price,
       v.status
FROM public.product_variants v
JOIN public.products p ON p.id = v.product_id
WHERE public.is_staff()
  AND v.status = 'active' AND p.status = 'active'
  AND v.stock <= v.low_stock_limit;

CREATE VIEW public.customer_summary
  WITH (security_invoker = false, security_barrier = true) AS
SELECT c.id,
       c.id AS customer_id,
       c.name,
       c.phone,
       c.alt_phone,
       c.address,
       c.district,
       c.upazila,
       count(o.id) FILTER (
         WHERE o.status NOT IN ('cancelled','returned','exchange')
       )::int AS total_orders,
       coalesce(sum(o.total_amount) FILTER (
         WHERE o.status NOT IN ('cancelled','returned','exchange')), 0)
         AS total_amount,
       coalesce(pay.total_paid, 0) AS total_paid,
       coalesce(sum(o.due_amount) FILTER (
         WHERE o.status NOT IN ('cancelled','returned','exchange')), 0)
         AS due,
       max(o.created_at) AS last_order,
       c.created_at,
       c.updated_at
FROM public.customers c
LEFT JOIN public.orders o ON o.customer_id = c.id
LEFT JOIN (
  SELECT o2.customer_id,
         sum(CASE WHEN pm.direction = 'in' THEN pm.amount
                  WHEN pm.category = 'refund' THEN -pm.amount
                  ELSE 0 END) AS total_paid
  FROM public.payments pm
  JOIN public.orders o2
    ON pm.reference_type = 'order' AND pm.reference_id = o2.id
  GROUP BY o2.customer_id
) pay ON pay.customer_id = c.id
WHERE public.is_staff()
GROUP BY c.id, pay.total_paid;

-- Admin-gated. total_paid counts payments referenced to the supplier's
-- purchases plus payments referenced directly to the supplier
-- (reference_type='supplier'), net of money back in.
CREATE VIEW public.supplier_balances
  WITH (security_invoker = false, security_barrier = true) AS
SELECT s.id,
       s.id AS supplier_id,
       s.name,
       s.company,
       s.phone,
       s.email,
       coalesce(pu.total_purchases, 0) AS total_purchases,
       coalesce(pay.total_paid, 0) AS total_paid,
       coalesce(pu.total_purchases, 0) - coalesce(pay.total_paid, 0)
         AS outstanding,
       s.created_at
FROM public.suppliers s
LEFT JOIN (
  SELECT supplier_id, sum(total_landed) AS total_purchases
  FROM public.purchases WHERE supplier_id IS NOT NULL GROUP BY supplier_id
) pu ON pu.supplier_id = s.id
LEFT JOIN (
  SELECT supplier_id, sum(net_paid) AS total_paid
  FROM (
    SELECT pu2.supplier_id,
           CASE WHEN pm.direction = 'out' THEN pm.amount ELSE -pm.amount END
             AS net_paid
    FROM public.payments pm
    JOIN public.purchases pu2
      ON pm.reference_type = 'purchase' AND pm.reference_id = pu2.id
    WHERE pu2.supplier_id IS NOT NULL
    UNION ALL
    SELECT pm.reference_id,
           CASE WHEN pm.direction = 'out' THEN pm.amount ELSE -pm.amount END
    FROM public.payments pm
    WHERE pm.reference_type = 'supplier' AND pm.reference_id IS NOT NULL
  ) x
  GROUP BY supplier_id
) pay ON pay.supplier_id = s.id
WHERE public.is_admin();

CREATE VIEW public.account_balances
  WITH (security_invoker = false, security_barrier = true) AS
SELECT a.id,
       a.id AS account_id,
       a.name,
       a.method,
       a.opening_balance,
       coalesce(pay.total_in, 0) AS total_in,
       coalesce(pay.total_out, 0) AS total_out,
       a.opening_balance + coalesce(pay.total_in, 0)
         - coalesce(pay.total_out, 0) AS balance,
       a.is_active,
       a.created_at
FROM public.accounts a
LEFT JOIN (
  SELECT account_id,
         sum(amount) FILTER (WHERE direction = 'in') AS total_in,
         sum(amount) FILTER (WHERE direction = 'out') AS total_out
  FROM public.payments WHERE account_id IS NOT NULL GROUP BY account_id
) pay ON pay.account_id = a.id
WHERE public.is_admin();

-- The account ledger is this view over payments; there is no second
-- ledger table to drift out of sync.
CREATE VIEW public.account_transactions
  WITH (security_invoker = false, security_barrier = true) AS
SELECT pm.id,
       pm.id AS payment_id,
       pm.account_id,
       a.name AS account_name,
       coalesce(pm.method, a.method) AS method,
       pm.direction,
       pm.amount,
       CASE WHEN pm.direction = 'in' THEN pm.amount ELSE -pm.amount END
         AS signed_amount,
       pm.category,
       pm.reference_type,
       pm.reference_id,
       pm.notes,
       pm.payment_date,
       pm.created_by,
       pm.created_at
FROM public.payments pm
LEFT JOIN public.accounts a ON a.id = pm.account_id
WHERE public.is_admin();

-- Recreated reporting views: admin-gated, delivered-only revenue.
-- The outer WHERE returns zero rows (not a zeroed row) to non-admins.
CREATE VIEW public.business_profit
  WITH (security_invoker = false, security_barrier = true) AS
SELECT * FROM (
  SELECT coalesce((SELECT sum(coalesce(product_total,0) - discount)
                   FROM public.orders WHERE status = 'delivered'), 0)
           AS revenue,
         coalesce((SELECT sum(coalesce(product_total,0) - discount)
                   FROM public.orders WHERE status = 'delivered'), 0)
           AS total_sales,
         coalesce((SELECT sum(oi.quantity * coalesce(oi.unit_cost,0))
                   FROM public.order_items oi
                   JOIN public.orders o ON o.id = oi.order_id
                   WHERE o.status = 'delivered'), 0) AS cogs,
         coalesce((SELECT sum(coalesce(product_total,0) - discount)
                   FROM public.orders WHERE status = 'delivered'), 0)
         - coalesce((SELECT sum(oi.quantity * coalesce(oi.unit_cost,0))
                     FROM public.order_items oi
                     JOIN public.orders o ON o.id = oi.order_id
                     WHERE o.status = 'delivered'), 0) AS gross_profit,
         coalesce((SELECT sum(amount) FROM public.expenses), 0)
           AS total_expenses,
         coalesce((SELECT sum(amount) FROM public.payments
                   WHERE direction = 'out' AND category = 'refund'), 0)
           AS refunds,
         coalesce((SELECT sum(coalesce(product_total,0) - discount)
                   FROM public.orders WHERE status = 'delivered'), 0)
         - coalesce((SELECT sum(oi.quantity * coalesce(oi.unit_cost,0))
                     FROM public.order_items oi
                     JOIN public.orders o ON o.id = oi.order_id
                     WHERE o.status = 'delivered'), 0)
         - coalesce((SELECT sum(amount) FROM public.expenses), 0)
         - coalesce((SELECT sum(amount) FROM public.payments
                     WHERE direction = 'out' AND category = 'refund'), 0)
           AS net_profit,
         (SELECT count(*) FROM public.orders WHERE status = 'delivered')
           AS delivered_orders
) s
WHERE public.is_admin();

CREATE VIEW public.business_summary
  WITH (security_invoker = false, security_barrier = true) AS
SELECT * FROM (
  SELECT coalesce((SELECT sum(coalesce(product_total,0) - discount)
                   FROM public.orders WHERE status = 'delivered'), 0)
           AS total_sales,
         coalesce((SELECT sum(amount) FROM public.expenses), 0)
           AS total_expenses,
         (SELECT net_profit FROM (
            SELECT coalesce((SELECT sum(coalesce(product_total,0) - discount)
                             FROM public.orders
                             WHERE status = 'delivered'), 0)
                   - coalesce((SELECT sum(oi.quantity
                                          * coalesce(oi.unit_cost,0))
                               FROM public.order_items oi
                               JOIN public.orders o ON o.id = oi.order_id
                               WHERE o.status = 'delivered'), 0)
                   - coalesce((SELECT sum(amount) FROM public.expenses), 0)
                   - coalesce((SELECT sum(amount) FROM public.payments
                               WHERE direction = 'out'
                                 AND category = 'refund'), 0)
                     AS net_profit) np) AS net_profit,
         coalesce((SELECT sum(v.stock) FROM public.product_variants v
                   JOIN public.products p ON p.id = v.product_id
                   WHERE v.status = 'active' AND p.status = 'active'), 0)
           AS total_stock,
         (SELECT count(*) FROM public.products WHERE status = 'active')
           AS total_products,
         (SELECT count(*) FROM public.orders) AS total_orders,
         (SELECT count(*) FROM public.orders WHERE status = 'delivered')
           AS delivered_orders,
         coalesce((SELECT sum(due_amount) FROM public.orders
                   WHERE status NOT IN ('cancelled','returned','exchange')), 0)
           AS receivable,
         (SELECT coalesce(sum(opening_balance),0) FROM public.accounts
          WHERE is_active)
         + (SELECT coalesce(sum(CASE WHEN direction = 'in' THEN amount
                                     ELSE -amount END),0)
            FROM public.payments) AS cash_balance
) s
WHERE public.is_admin();

-- ----------------------------------------------------------------------------
-- 11. Row Level Security.
--     * products / product_variants: admin only, direct. Moderators read
--       product_catalog (no cost columns) and move stock via adjust_stock.
--     * orders, order_items, customers, courier_shipments, stock_movements,
--       notifications, returns_exchanges: staff select/insert/update,
--       admin delete. (Orders should still be created via create_order so
--       stock and payments stay consistent; direct insert is permitted
--       for notes/tracking-style workflows, not stock movement.)
--     * categories, product_images: staff select, admin write.
--     * expenses, suppliers, purchases, purchase_items, payments, accounts,
--       business_settings, activity_logs: admin only. Staff read safe
--       settings through get_settings().
--     * staff_roles: own row or admin can select; admin writes.
-- ----------------------------------------------------------------------------
DO $$
DECLARE t text; r record;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'staff_roles','products','orders','order_items','expenses',
    'categories','suppliers','product_variants','product_images',
    'customers','purchases','purchase_items','accounts','payments',
    'stock_movements','courier_shipments','business_settings',
    'activity_logs','notifications','returns_exchanges']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    -- Clear any policy from a previous run so creation below is clean.
    FOR r IN SELECT policyname FROM pg_policies
             WHERE schemaname = 'public' AND tablename = t
    LOOP
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I',
                     r.policyname, t);
    END LOOP;
  END LOOP;
END $$;

CREATE POLICY staff_roles_select ON public.staff_roles
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.is_admin()));
CREATE POLICY staff_roles_insert ON public.staff_roles
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY staff_roles_update ON public.staff_roles
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY staff_roles_delete ON public.staff_roles
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY products_admin_all ON public.products
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY product_variants_admin_all ON public.product_variants
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY expenses_admin_all ON public.expenses
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY suppliers_admin_all ON public.suppliers
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY purchases_admin_all ON public.purchases
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY purchase_items_admin_all ON public.purchase_items
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY payments_admin_all ON public.payments
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY accounts_admin_all ON public.accounts
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY business_settings_admin_all ON public.business_settings
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY activity_logs_admin_all ON public.activity_logs
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

CREATE POLICY categories_staff_select ON public.categories
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY categories_admin_insert ON public.categories
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY categories_admin_update ON public.categories
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY categories_admin_delete ON public.categories
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY product_images_staff_select ON public.product_images
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY product_images_admin_insert ON public.product_images
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY product_images_admin_update ON public.product_images
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY product_images_admin_delete ON public.product_images
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

-- Staff select/insert/update, admin delete. Written out per table so the
-- policy set is auditable in the Supabase dashboard.
CREATE POLICY orders_staff_select ON public.orders
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY orders_staff_insert ON public.orders
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY orders_staff_update ON public.orders
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY orders_admin_delete ON public.orders
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY order_items_staff_select ON public.order_items
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY order_items_staff_insert ON public.order_items
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY order_items_staff_update ON public.order_items
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY order_items_admin_delete ON public.order_items
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY customers_staff_select ON public.customers
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY customers_staff_insert ON public.customers
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY customers_staff_update ON public.customers
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY customers_admin_delete ON public.customers
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY courier_shipments_staff_select ON public.courier_shipments
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY courier_shipments_staff_insert ON public.courier_shipments
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY courier_shipments_staff_update ON public.courier_shipments
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY courier_shipments_admin_delete ON public.courier_shipments
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY stock_movements_staff_select ON public.stock_movements
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY stock_movements_staff_insert ON public.stock_movements
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY stock_movements_staff_update ON public.stock_movements
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY stock_movements_admin_delete ON public.stock_movements
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY notifications_staff_select ON public.notifications
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY notifications_staff_insert ON public.notifications
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY notifications_staff_update ON public.notifications
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY notifications_admin_delete ON public.notifications
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

CREATE POLICY returns_exchanges_staff_select ON public.returns_exchanges
  FOR SELECT TO authenticated USING ((SELECT public.is_staff()));
CREATE POLICY returns_exchanges_staff_insert ON public.returns_exchanges
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY returns_exchanges_staff_update ON public.returns_exchanges
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_staff())) WITH CHECK ((SELECT public.is_staff()));
CREATE POLICY returns_exchanges_admin_delete ON public.returns_exchanges
  FOR DELETE TO authenticated USING ((SELECT public.is_admin()));

-- ----------------------------------------------------------------------------
-- 12. Storage buckets + object policies.
--     product-images: public read (storefront), staff write.
--     private-docs:   admin only (invoices, receipts).
--     Existing unrelated storage policies are left untouched; audit them
--     separately, because permissive policies OR together.
-- ----------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public) VALUES
  ('product-images', 'product-images', true),
  ('private-docs',   'private-docs',   false)
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS orvio_product_images_public_select ON storage.objects;
DROP POLICY IF EXISTS orvio_product_images_staff_insert  ON storage.objects;
DROP POLICY IF EXISTS orvio_product_images_staff_update  ON storage.objects;
DROP POLICY IF EXISTS orvio_product_images_staff_delete  ON storage.objects;
DROP POLICY IF EXISTS orvio_private_docs_admin_all       ON storage.objects;

CREATE POLICY orvio_product_images_public_select ON storage.objects
  FOR SELECT TO public
  USING (bucket_id = 'product-images');
CREATE POLICY orvio_product_images_staff_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'product-images' AND (SELECT public.is_staff()));
CREATE POLICY orvio_product_images_staff_update ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id = 'product-images' AND (SELECT public.is_staff()))
  WITH CHECK (bucket_id = 'product-images' AND (SELECT public.is_staff()));
CREATE POLICY orvio_product_images_staff_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'product-images' AND (SELECT public.is_staff()));
CREATE POLICY orvio_private_docs_admin_all ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id = 'private-docs' AND (SELECT public.is_admin()))
  WITH CHECK (bucket_id = 'private-docs' AND (SELECT public.is_admin()));

-- ----------------------------------------------------------------------------
-- 13. Grants. RLS is the real gate; grants just let authenticated reach the
--     tables/views/sequences. Anon gets nothing on public tables/views
--     (public product-image reads go through storage, above).
-- ----------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public
  TO authenticated;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM anon;

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_staff() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_order(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_order_status(bigint, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.receive_purchase(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.adjust_stock(bigint, int, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_payment(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.dashboard_stats(date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.profit_loss(date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.staff_list() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_staff_role(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_settings() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_setting(text, jsonb) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_staff() TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_order(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_order_status(bigint, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.receive_purchase(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.adjust_stock(bigint, int, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_payment(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.dashboard_stats(date, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.profit_loss(date, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.staff_list() TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_staff_role(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_settings() TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_setting(text, jsonb) TO authenticated;

-- Internal helpers: callable only by the definer RPCs (as owner).
REVOKE ALL ON FUNCTION public.log_activity(text, text, text, jsonb)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_product_mirror(bigint)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.apply_order_stock(bigint, text, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_updated_at()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_product_mirror_trigger()
  FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 14. Documentation comments.
-- ----------------------------------------------------------------------------
COMMENT ON TABLE public.product_variants IS
  'Source of truth for stock and cost. stock = available to sell; reserved = held for new/pending orders; avg_cost = weighted-average landed cost.';
COMMENT ON COLUMN public.product_variants.avg_cost IS
  'Weighted-average landed cost: (old_qty*old_avg + qty*landed_unit)/(old_qty+qty), old_qty = stock+reserved. Updated by receive_purchase.';
COMMENT ON COLUMN public.order_items.unit_cost IS
  'Snapshot of variant avg_cost at order time; historical COGS never changes.';
COMMENT ON COLUMN public.orders.stock_state IS
  'none/reserved/deducted/restored. Guards exactly-once stock movement in update_order_status.';
COMMENT ON TABLE public.payments IS
  'Single money ledger. account_transactions is a view over this table.';
COMMENT ON VIEW public.product_catalog IS
  'Staff product list without purchase_price/avg_cost. Moderators must use this, not products/product_variants directly.';
COMMENT ON VIEW public.business_profit IS
  'Admin-only, all-time, delivered-only revenue excluding delivery charge.';
COMMENT ON VIEW public.business_summary IS
  'Admin-only single-row summary; total_sales is delivered-only revenue excluding delivery charge.';
COMMENT ON FUNCTION public.create_order(jsonb) IS
  'Staff. Creates order+items, upserts customer by phone, reserves or deducts stock by status, records advance payment.';
COMMENT ON FUNCTION public.update_order_status(bigint, text) IS
  'Staff. Moves stock exactly once per stock_state transition; notifies on delivered/cancelled.';
COMMENT ON FUNCTION public.receive_purchase(jsonb) IS
  'Admin only. Allocates landed costs proportionally, updates weighted-average cost and stock, records optional payment.';
COMMENT ON FUNCTION public.dashboard_stats(date, date) IS
  'Staff. Delivered-only sales/profit; finance keys are NULL for moderators.';
COMMENT ON FUNCTION public.profit_loss(date, date) IS
  'Admin only. Delivered-only revenue excluding delivery charge, COGS from unit_cost snapshots.';

COMMIT;

-- ============================================================================
-- End of migration. Nothing above deletes business data. To verify after
-- applying (as an authenticated admin, not the SQL editor):
--   select public.is_admin();
--   select * from public.product_catalog;        -- TEST-001 variant present
--   select public.dashboard_stats(current_date - 29, current_date);
--   select public.get_settings();
-- ============================================================================
