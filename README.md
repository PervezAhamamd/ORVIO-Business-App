# Orvio Business Management App

A single-file web app (`index.html`, no build step) for running the Orvio
Facebook fashion business: products, inventory, purchases, orders, courier,
expenses, accounts, profit & loss, customers, staff and reports.

- **Stack:** Vanilla JS + [Supabase](https://supabase.com) (Postgres, Auth,
  Storage, RPCs) + Chart.js, loaded from CDN. Fonts: Manrope/Inter.
- **Brand:** Sage `#95a78c`, charcoal `#2f2f2f`, cream `#f7f1e1`, deep-green
  accents. The exact Orvio logo (`orvio-final-transparent-1000x1000.png`) is
  embedded base64, unchanged, resized by CSS only.
- **Locale:** All money in BDT (৳), all dates in Asia/Dhaka, English UI.
- **Supabase project:** `https://rbzpvggxpbaaghgdaaab.supabase.co`
  (publishable key in the file — safe for browsers; Row Level Security and
  the RPC functions are the real access control).

Open `index.html` in any modern browser, or serve the folder with any static
host (e.g. Vercel). There is nothing to compile.

## Modules

Hash routing (`#/dashboard`, `#/orders`, …), responsive sidebar (collapsible
on mobile), toasts, modals, confirm dialogs, loading/empty states,
search/filters and pagination on long lists. No fake/demo data — every number
comes from the database; empty states show when there is no data yet.

| Module | What it does |
| --- | --- |
| **Dashboard** | Date presets (today / 7d / 30d / month / year / custom), KPI cards, daily & monthly sales charts, profit snapshot, best sellers, recent orders/expenses/activity, low-stock list. Finance cards are hidden (and returned as `null` by the RPC) for moderators. |
| **Products** | Admin CRUD with a size/colour variant editor (own SKU, barcode, stock, purchase/selling/discount price, low-stock limit), image upload to the public `product-images` bucket, search + category/size/colour/status filters, archive/restore, CSV export and CSV import (rows grouped into product + variants). Moderators get a read-only catalogue from the `product_catalog` view — no purchase price. |
| **Inventory** | Per-variant stock / reserved / available / damaged / returned, low-stock and out-of-stock filters, stock adjustment modal (adjustment / damaged / return / count, always with a reason, via `adjust_stock` RPC), movement history, and stock valuation at average cost (admin). |
| **Purchases** | Receive stock from a supplier: multi-item entry with live landed-cost-per-unit preview (shipping/transport/packaging/other minus discount spread proportionally), optional payment, invoice upload to the private `private-docs` bucket, purchase detail view. Uses the `receive_purchase` RPC, which updates stock and weighted-average cost. |
| **Suppliers** | CRUD, balances (total purchases / paid / outstanding from `supplier_balances`), purchase + payment history, record a payment. |
| **Orders** | Search + status filter; create multi-item orders with a variant picker, live totals and the advance-payment rule from Settings (default advance pre-filled, editable); order detail with items, payment summary, activity timeline, status changes (`update_order_status`), printable invoice (business info, items, totals, due/COD), cancel, and return/exchange recording. |
| **Courier** | Manual consignment records linked to orders (consignment/tracking ID, COD, delivery charge), status updates, search/filter. See Steadfast status below. |
| **Expenses** | CRUD with categories, category/month filters, monthly summary cards, receipt upload to `private-docs`, CSV export. |
| **Accounts & Cash** | Account balance cards (`account_balances`), create accounts, add capital/investment, cash in / cash out via `record_payment`, transaction history. |
| **Profit & Loss** | Date range, revenue / COGS / gross / expenses / refunds / net cards, expenses-by-category table with share %, daily and monthly charts, CSV export (`profit_loss` RPC). |
| **Customers** | Searchable list from `customer_summary` (orders, total bought, due, last order) with per-customer order history. Customers are created automatically when orders are placed. |
| **Staff** | List staff and change roles (`staff_list` / `set_staff_role` RPCs); instructions + form to assign a role by user ID. |
| **Reports** | Sales, purchases, inventory, stock movements, expenses, suppliers, customers, orders, courier, P&L, cashflow and customer dues — date filter, paginated table, CSV export. |
| **Settings** | Business info (used on invoices), advance-payment rule toggle + amount, low-stock threshold, payment methods, courier preferences (`get_settings` / `update_setting`). |
| **Notifications** | Bell with unread count in the topbar, notification list, mark read / mark all read. |

## Roles

Sign-in is Supabase Auth (email + password, session persists). After login the
app reads the user's own row from `staff_roles`:

- **No role → signed out immediately** with an explanatory message.
- **Admin** — everything, including purchases, suppliers, expenses, accounts,
  profit & loss, reports, staff and settings.
- **Moderator** — dashboard subset (no finance cards), orders, customers,
  read-only product catalogue (no purchase prices, via `product_catalog`),
  inventory adjustments, courier, notifications.

The UI hides what a moderator may not use, but enforcement is in the database
(RLS policies + RPC checks), so hiding is never the only protection.

## Creating a moderator

1. Supabase dashboard → **Authentication → Users → Add user** — create the
   person with their email and a password.
2. Copy their **User ID** (UUID).
3. In the app: **Staff → Add a Moderator** — paste the user ID, choose
   *Moderator* (or *Admin*), and assign. They can then sign in.

## Steadfast courier status

**Not configured.** Automatic Steadfast booking, labels and live tracking need
API credentials held **server-side** (e.g. a Supabase Edge Function) — the
API key/secret must never live in this browser app. Until that integration is
built:

- Book parcels manually in the Steadfast merchant panel.
- Record the consignment ID on the **Courier** page and update its status
  there as it moves.
- The app never displays a fake booking or tracking result; the Courier page
  and Settings both state this clearly, with a marked section in the code
  (`STEADFAST INTEGRATION STATUS`) for coordinator research notes.

## Database / migration path

The frontend expects the schema from the parallel migration (tables, views
and RPCs listed in the project brief), in particular:

- Tables: `products`, `product_variants`, `categories`, `product_images`,
  `suppliers`, `purchases`, `purchase_items`, `customers`, `orders`,
  `order_items`, `expenses`, `accounts`, `payments`, `stock_movements`,
  `courier_shipments`, `business_settings`, `activity_logs`,
  `notifications`, `returns_exchanges`, `staff_roles`.
- Views: `product_catalog`, `supplier_balances`, `customer_summary`,
  `account_balances`, `low_stock_items`.
- RPCs: `dashboard_stats`, `profit_loss`, `create_order`,
  `update_order_status`, `receive_purchase`, `adjust_stock`,
  `record_payment`, `get_settings`, `update_setting`, `staff_list`,
  `set_staff_role`.
- Storage buckets: `product-images` (public) and `private-docs` (admin only;
  receipts/invoices are stored as paths).

To move to a new Supabase project: run the migration there, recreate the two
storage buckets and the first admin user + `staff_roles` row, then update
`SUPABASE_URL` / `SUPABASE_KEY` at the top of the script in `index.html`.
No other change is needed — the app is one static file.

## Known gaps / notes

- Steadfast (and any courier) API booking is manual until a server-side
  integration exists (see above).
- Receipt/invoice files in `private-docs` are uploaded and their paths shown;
  viewing/downloading them needs a signed-URL flow (admin) — not wired yet.
- Product CSV import creates new products/variants; it does not update
  existing SKUs (export → edit → re-import would duplicate). Use the product
  editor for updates.
- Lists load up to 500–1000 recent rows and paginate client-side; fine for
  current volumes, server-side paging can come later.
- The app must be served over HTTPS (or localhost) for Supabase Auth session
  persistence to behave; opening via `file://` works for viewing but login
  sessions may not persist.
