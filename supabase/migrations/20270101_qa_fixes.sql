-- ============================================================================
-- ORVIO QA fixes (2027-01-01) — confirmed bugs from QA area1 + area2.
-- Additive / corrective only: no business rows are deleted or rewritten
-- (expense-ledger backfill only inserts missing payment rows; prod has 0
-- expenses, so it inserts nothing today). TEST-001 / admin preserved.
-- ============================================================================
BEGIN;

-- 1. Order status constraint drift: prod still has the legacy 6-status
--    check because the full-system migration only added its check when the
--    name was absent. Replace it with the full 11-status list, fix the
--    legacy overpayment bound to account for discount, and widen
--    order_items.unit_cost so avg_cost (scale 4) is not truncated.
ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_status_check;
ALTER TABLE public.orders ADD CONSTRAINT orders_status_check
  CHECK (status IN ('new','pending','confirmed','processing','packed',
                    'ready_to_ship','shipped','delivered','cancelled',
                    'returned','exchange'));

ALTER TABLE public.orders DROP CONSTRAINT IF EXISTS orders_check;
ALTER TABLE public.orders ADD CONSTRAINT orders_check
  CHECK (advance_payment <= coalesce(product_total,0) - coalesce(discount,0)
                            + coalesce(delivery_charge,0));

DROP VIEW IF EXISTS public.business_summary;
DROP VIEW IF EXISTS public.business_profit;
ALTER TABLE public.order_items
  ALTER COLUMN unit_cost TYPE numeric(14,4);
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
REVOKE ALL ON public.business_profit, public.business_summary FROM PUBLIC, anon;
GRANT SELECT ON public.business_profit, public.business_summary TO authenticated;

-- 6 (schema half). Idempotency keys.
ALTER TABLE public.orders   ADD COLUMN IF NOT EXISTS idempotency_key text;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS idempotency_key text;
CREATE UNIQUE INDEX IF NOT EXISTS orders_idempotency_key_unique
  ON public.orders (idempotency_key) WHERE idempotency_key IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS payments_idempotency_key_unique
  ON public.payments (idempotency_key) WHERE idempotency_key IS NOT NULL;

-- 2a/3. Moderator cost leak + direct-table bypass.
--   order_items: admin-only direct access; staff read order_items_staff
--   (no unit_cost). orders / stock_movements: staff SELECT only, writes
--   admin-only (moderators go through the SECURITY DEFINER RPCs; the UI's
--   direct orders update for tracking_code is an admin flow).
DROP POLICY IF EXISTS order_items_staff_select ON public.order_items;
DROP POLICY IF EXISTS order_items_staff_insert ON public.order_items;
DROP POLICY IF EXISTS order_items_staff_update ON public.order_items;
DROP POLICY IF EXISTS order_items_admin_delete ON public.order_items;
DROP POLICY IF EXISTS order_items_admin_all    ON public.order_items;
CREATE POLICY order_items_admin_all ON public.order_items
  FOR ALL TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

DROP VIEW IF EXISTS public.order_items_staff;
CREATE VIEW public.order_items_staff
  WITH (security_invoker = false, security_barrier = true) AS
SELECT id, order_id, product_id, variant_id, size, color, quantity,
       unit_price, discount, subtotal, created_at
FROM public.order_items
WHERE public.is_staff();
REVOKE ALL ON public.order_items_staff FROM PUBLIC, anon;
GRANT SELECT ON public.order_items_staff TO authenticated;

DROP POLICY IF EXISTS orders_staff_insert ON public.orders;
DROP POLICY IF EXISTS orders_staff_update ON public.orders;
DROP POLICY IF EXISTS orders_admin_insert ON public.orders;
DROP POLICY IF EXISTS orders_admin_update ON public.orders;
CREATE POLICY orders_admin_insert ON public.orders
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY orders_admin_update ON public.orders
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

DROP POLICY IF EXISTS stock_movements_staff_insert ON public.stock_movements;
DROP POLICY IF EXISTS stock_movements_staff_update ON public.stock_movements;
DROP POLICY IF EXISTS stock_movements_admin_insert ON public.stock_movements;
DROP POLICY IF EXISTS stock_movements_admin_update ON public.stock_movements;
CREATE POLICY stock_movements_admin_insert ON public.stock_movements
  FOR INSERT TO authenticated WITH CHECK ((SELECT public.is_admin()));
CREATE POLICY stock_movements_admin_update ON public.stock_movements
  FOR UPDATE TO authenticated
  USING ((SELECT public.is_admin())) WITH CHECK ((SELECT public.is_admin()));

-- 2b. customer_summary: total_paid / due are finance — NULL for moderators.
CREATE OR REPLACE VIEW public.customer_summary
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
       CASE WHEN public.is_admin() THEN coalesce(pay.total_paid, 0) END
         AS total_paid,
       CASE WHEN public.is_admin() THEN
         coalesce(sum(o.due_amount) FILTER (
           WHERE o.status NOT IN ('cancelled','returned','exchange')), 0)
       END AS due,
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

-- 4. Expenses -> payments ledger sync. One payment row per expense,
--    guarded by a unique partial index so it can never double-sync.
CREATE UNIQUE INDEX IF NOT EXISTS payments_expense_reference_unique
  ON public.payments (reference_type, reference_id)
  WHERE reference_type = 'expense';

CREATE OR REPLACE FUNCTION public.sync_expense_payment()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_account_id bigint;
  v_method text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.payments
    WHERE reference_type = 'expense' AND reference_id = OLD.id;
    RETURN OLD;
  END IF;
  IF coalesce(NEW.amount, 0) <= 0 THEN
    DELETE FROM public.payments
    WHERE reference_type = 'expense' AND reference_id = NEW.id;
    RETURN NEW;
  END IF;
  v_method := coalesce(nullif(NEW.payment_method,''), 'Cash');
  SELECT id INTO v_account_id FROM public.accounts
  WHERE is_active AND (
        lower(method) = lower(v_method)
        OR (lower(v_method) = 'card' AND method = 'Other'))
  ORDER BY id LIMIT 1;
  INSERT INTO public.payments
    (direction, amount, method, account_id, category,
     reference_type, reference_id, notes, payment_date, created_by)
  VALUES ('out', NEW.amount, v_method, v_account_id,
          'Expense: ' || coalesce(nullif(NEW.category,''), 'Uncategorized'),
          'expense', NEW.id, NEW.title,
          coalesce(NEW.expense_date, (now() AT TIME ZONE 'Asia/Dhaka')::date),
          auth.uid())
  ON CONFLICT (reference_type, reference_id) WHERE reference_type = 'expense'
  DO UPDATE SET amount       = EXCLUDED.amount,
                method       = EXCLUDED.method,
                account_id   = EXCLUDED.account_id,
                category     = EXCLUDED.category,
                notes        = EXCLUDED.notes,
                payment_date = EXCLUDED.payment_date;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.sync_expense_payment()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS expenses_sync_payment ON public.expenses;
CREATE TRIGGER expenses_sync_payment
  AFTER INSERT OR UPDATE OR DELETE ON public.expenses
  FOR EACH ROW EXECUTE FUNCTION public.sync_expense_payment();

-- Backfill: existing expenses with no ledger row (none in prod today).
INSERT INTO public.payments
  (direction, amount, method, account_id, category,
   reference_type, reference_id, notes, payment_date)
SELECT 'out', e.amount, coalesce(nullif(e.payment_method,''), 'Cash'),
       (SELECT a.id FROM public.accounts a
        WHERE a.is_active AND (
              lower(a.method) = lower(coalesce(nullif(e.payment_method,''), 'Cash'))
              OR (lower(coalesce(e.payment_method,'')) = 'card'
                  AND a.method = 'Other'))
        ORDER BY a.id LIMIT 1),
       'Expense: ' || coalesce(nullif(e.category,''), 'Uncategorized'),
       'expense', e.id, e.title,
       coalesce(e.expense_date, (now() AT TIME ZONE 'Asia/Dhaka')::date)
FROM public.expenses e
WHERE coalesce(e.amount, 0) > 0
  AND NOT EXISTS (SELECT 1 FROM public.payments p
                  WHERE p.reference_type = 'expense'
                    AND p.reference_id = e.id)
ON CONFLICT (reference_type, reference_id) WHERE reference_type = 'expense'
DO NOTHING;

-- 8. Storage bucket limits: 10 MB; images (+PDF for private docs).
UPDATE storage.buckets
SET file_size_limit = 10485760,
    allowed_mime_types = ARRAY['image/jpeg','image/png','image/webp',
                               'image/gif','image/avif']
WHERE id = 'product-images';
UPDATE storage.buckets
SET file_size_limit = 10485760,
    allowed_mime_types = ARRAY['image/jpeg','image/png','image/webp',
                               'image/gif','image/avif','application/pdf']
WHERE id = 'private-docs';

-- 5/6/7 + 2c. Patched RPCs (bodies copied from the full-system migration
-- with only the QA changes: advance-rule enforcement + idempotency in
-- create_order, purchase overpayment guards in receive_purchase /
-- record_payment, idempotency in record_payment, moderator finance
-- nulling in dashboard_stats).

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
  v_idem text := nullif(payload->>'idempotency_key','');
  v_existing public.orders%ROWTYPE;
  v_rule jsonb;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF v_idem IS NOT NULL THEN
    SELECT * INTO v_existing FROM public.orders WHERE idempotency_key = v_idem;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', v_existing.id, 'order_number', v_existing.order_number,
        'customer_id', v_existing.customer_id, 'status', v_existing.status,
        'stock_state', v_existing.stock_state,
        'product_total', v_existing.product_total,
        'total_amount', v_existing.total_amount,
        'due_amount', v_existing.due_amount, 'cod_amount', v_existing.cod_amount,
        'idempotent_replay', true);
    END IF;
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
  SELECT value INTO v_rule FROM public.business_settings WHERE key = 'advance_rule';
  IF coalesce((v_rule->>'enabled')::boolean, false)
     AND v_advance < least(coalesce(nullif(v_rule->>'amount','')::numeric, 0), v_total) THEN
    RAISE EXCEPTION 'Advance payment % is below the required advance of % (advance rule is on)',
      v_advance, least(coalesce(nullif(v_rule->>'amount','')::numeric, 0), v_total);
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
     status, stock_state, idempotency_key)
  VALUES
    (v_customer_id, v_name, v_phone, v_alt_phone, v_address, v_district,
     v_upazila, nullif(payload->>'notes',''), v_product_total, v_delivery,
     v_discount, v_total, v_advance, v_due, v_due, v_method,
     coalesce(nullif(payload->>'source',''), 'Facebook'),
     v_status, 'none', v_idem)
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
  IF v_pay_amount > v_total_landed THEN
    RAISE EXCEPTION 'Purchase payment % exceeds total landed cost %',
      v_pay_amount, v_total_landed;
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
  v_idem text := nullif(payload->>'idempotency_key','');
  v_existing public.payments%ROWTYPE;
  v_total_landed numeric;
BEGIN
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'Forbidden' USING errcode = '42501';
  END IF;
  IF v_idem IS NOT NULL THEN
    SELECT * INTO v_existing FROM public.payments WHERE idempotency_key = v_idem;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing.id,
        'direction', v_existing.direction, 'amount', v_existing.amount,
        'account_id', v_existing.account_id,
        'reference_type', v_existing.reference_type,
        'reference_id', v_existing.reference_id,
        'idempotent_replay', true);
    END IF;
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

  IF v_ref_type = 'purchase' AND v_ref_id IS NOT NULL AND v_direction = 'out' THEN
    SELECT total_landed INTO v_total_landed FROM public.purchases WHERE id = v_ref_id;
    IF v_total_landed IS NOT NULL THEN
      SELECT coalesce(sum(CASE WHEN direction = 'out' THEN amount ELSE -amount END), 0)
      INTO v_paid FROM public.payments
      WHERE reference_type = 'purchase' AND reference_id = v_ref_id;
      IF v_paid + v_amount > v_total_landed THEN
        RAISE EXCEPTION 'Payment % exceeds outstanding purchase balance %',
          v_amount, greatest(v_total_landed - v_paid, 0);
      END IF;
    END IF;
  END IF;

  INSERT INTO public.payments
    (direction, amount, method, account_id, category,
     reference_type, reference_id, notes, payment_date, created_by, idempotency_key)
  VALUES (v_direction, v_amount, v_method, v_account_id, v_category,
          v_ref_type, v_ref_id, nullif(payload->>'notes',''),
          v_date, auth.uid(), v_idem)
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
           CASE WHEN v_admin THEN sum(oi.subtotal) END AS revenue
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
    'total_sales', CASE WHEN v_admin THEN v_total_sales END,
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
    'daily_sales', CASE WHEN v_admin THEN v_daily END,
    'monthly_sales', CASE WHEN v_admin THEN v_monthly END,
    'best_sellers', v_best,
    'recent_orders', v_recent_orders,
    'recent_expenses', v_recent_expenses,
    'recent_activity', v_recent_activity,
    'low_stock_items', v_low_items
  );
END $$;

COMMIT;
