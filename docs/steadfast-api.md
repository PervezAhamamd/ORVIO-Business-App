# Steadfast Courier (Bangladesh) API — research notes for ORVIO

Researched: 2027-01-01 (Asia/Dhaka), via public web search / page fetch only. No API call was made, no account was used, and no credential was tested.

## 0. Source quality — read this first

- The most complete API reference found is a published Google Doc titled “Steadfast Courier Limited — API Documentation V1”. It contains the endpoints/fields below, but it is **not hosted on a Steadfast domain**, and this research could not independently verify its ownership/currentness from a Steadfast-owned page. Treat it as the working reference, and confirm against the in-panel API guide after merchant registration before going live.
  - Docs URL: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- Steadfast's own public surfaces found:
  - Terms & conditions (packzy.com): https://www.packzy.com/terms-and-condition
  - Merchant registration (linked from the terms): https://www.steadfast.com.bd/register
  - Pricing page (linked from the terms): https://www.steadfast.com.bd/pricing
  - WordPress.org plugin page “SteadFast API” (lists three example API URLs and credential FAQs): https://wordpress.org/plugins/steadfast-api/
- Everything labelled **UNVERIFIED (third-party)** below comes from unofficial SDKs/integration guides, not from a Steadfast-owned page found in this research. Do not build irreversible behaviour on those items without confirming in the merchant panel.
- Security note on the docs themselves: the V1 doc's bulk-order example contains literal-looking example key/secret values. **Do not copy, use, or commit them**; they are not reproduced here. Source: the Google Docs URL above.

## 1. Base URL and authentication

- Base URL: `https://portal.packzy.com/api/v1`
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
  - Corroborated by the plugin page's example URLs under `https://portal.packzy.com/api/v1/…`. Source: https://wordpress.org/plugins/steadfast-api/
- Auth is header-based on every request:
  - `Api-Key: <API key provided by Steadfast Courier Ltd.>`
  - `Secret-Key: <secret key provided by Steadfast Courier Ltd.>`
  - `Content-Type: application/json`
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- No OAuth/token-exchange flow is documented in the V1 doc. Source: same Google Docs URL above.

### Server-side secret requirement (ORVIO implementation rule)

- `Api-Key` and especially `Secret-Key` are merchant credentials. They must live **server-side only** (e.g. a Supabase Edge Function / backend secret store), never in browser JavaScript, never in a `VITE_*`/public env var, never in the GitHub repo, and never sent to the client. Anyone holding them can book parcels and read balance/payouts as the merchant.
- The browser should call ORVIO's own authenticated backend endpoint; the backend adds the Steadfast headers. Likewise any webhook auth token must be verified server-side.
- This is an ORVIO security requirement derived from the credential type above; it is not a quote from Steadfast.

## 2. Create order / consignment

- Endpoint: `POST /create_order` (full: `https://portal.packzy.com/api/v1/create_order`)
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
  - Also listed as “Example API 3” on https://wordpress.org/plugins/steadfast-api/

### Required fields (per V1 doc)

| Field | Type | Rule |
|---|---|---|
| `invoice` | string | Required, must be unique; alphanumeric including hyphens and underscores |
| `recipient_name` | string | Required, within 100 characters |
| `recipient_phone` | string | Required, must be 11 digits |
| `recipient_address` | string | Required, within 250 characters |
| `cod_amount` | numeric | Required, cash-on-delivery amount in BDT including all charges, can't be less than 0 |

Source for the table: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub

### Optional fields (per V1 doc)

| Field | Type | Notes |
|---|---|---|
| `alternative_phone` | string | Must be 11 digits |
| `recipient_email` | string | — |
| `note` | string | Delivery instructions or other notes |
| `item_description` | string | Item name / other information |
| `total_lot` | numeric | Total lot of items |
| `delivery_type` | numeric | `0` = home delivery, `1` = point delivery / Steadfast hub pick-up |

Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub

### Documented success response shape

- Top level: `status: 200`, `message: "Consignment has been created successfully."`, and a `consignment` object containing `consignment_id`, `invoice`, `tracking_code`, `recipient_name`, `recipient_phone`, `recipient_address`, `cod_amount`, `status` (example: `in_review`), `note`, `created_at`, `updated_at`.
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- ORVIO implication: persist `consignment_id`, `tracking_code`, and the submitted `invoice` on the order. Because `invoice` must be unique, generate it deterministically from the ORVIO order ID and reuse the same value on retry rather than minting a new one (idempotency behaviour itself is **UNVERIFIED** in the official doc — it only states uniqueness).

### Bulk create (documented)

- Endpoint: `POST /create_order/bulk-order`, body field `data` = JSON-encoded array, maximum 500 items; each item uses the same keys as single create (`invoice`, `recipient_name`, `recipient_address`, `recipient_phone`, `cod_amount`, `note`, …). Per-item results include `consignment_id`, `tracking_code`, and `status` (`success`/`error`, with null IDs on error).
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub

## 3. Status / tracking endpoints

All `GET`, all under the base URL above:

| Lookup | Path |
|---|---|
| By consignment ID | `/status_by_cid/{id}` |
| By merchant invoice ID | `/status_by_invoice/{invoice}` |
| By tracking code | `/status_by_trackingcode/{trackingCode}` |

- Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- `status_by_cid` is also listed on https://wordpress.org/plugins/steadfast-api/
- Documented response: `{ "status": 200, "delivery_status": "in_review" }` (example). Source: Google Docs URL above.
- Documented `delivery_status` values: `pending`, `delivered_approval_pending`, `partial_delivered_approval_pending`, `cancelled_approval_pending`, `unknown_approval_pending`, `delivered`, `partial_delivered`, `cancelled`, `hold`, `in_review`, `unknown`.
  - Meanings given in the doc, e.g. `delivered` = delivered and balance added; `partial_delivered` = partially delivered and balance added; `cancelled` = cancelled and balance updated; `in_review` = order placed and waiting to be reviewed; `unknown*` = contact support.
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- ORVIO implication: map these values explicitly; do not treat `delivered_approval_pending` as settled money — only `delivered`/`partial_delivered` say balance was added.

## 4. Balance and other documented endpoints

- Current balance: `GET /get_balance` → documented response `{ "status": 200, "current_balance": 0 }` (example).
  - Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
  - Also listed on https://wordpress.org/plugins/steadfast-api/
- Also in the V1 doc (paths only; response schemas mostly not specified there):
  - `POST /create_return_request` — one of `consignment_id` / `invoice` / `tracking_code` required, `reason` optional; return statuses `pending`, `approved`, `processing`, `completed`, `cancelled`.
  - `GET /get_return_request/{id}`
  - `GET /get_return_requests`
  - `GET /payments`
  - `GET /payments/{payment_id}` (single payment with consignments)
  - `GET /police_stations`
  - Source for all of the above: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- **UNVERIFIED:** error response format, HTTP status-code behaviour, rate limits, pagination for `/payments`, and any pickup-request / fraud-check endpoints. Third-party packages claim additional endpoints (pickups, fraud check, etc.), but they are not in the V1 doc found and are **not** listed here as fact. Confirm in-panel before use.

## 5. Webhook / callback

- The V1 API doc found contains **no webhook section**. Source: https://docs.google.com/document/d/e/2PACX-1vTi0sTyR353xu1AK0nR8E_WKe5onCkUXGEf8ch8uoJy9qxGfgGnboSIkNosjQ0OOdXkJhgGuAsWxnIh/pub
- The WordPress plugin changelog (v1.0.8) says it “Implemented secure REST API webhook route and token authentication to receive real-time parcel delivery status updates”, which indicates a callback mechanism exists, but the plugin page does not publish the payload schema or signing method.
  - Source: https://wordpress.org/plugins/steadfast-api/
- **UNVERIFIED (third-party, consistent across several integration guides):** the merchant panel has a Webhook page where you set an HTTPS **Callback URL** and an **Auth token**, and Steadfast POSTs status updates to it; guides describe the token as sent as a Bearer-style credential, and one unofficial SDK additionally claims HMAC signing. Payload fields, retry policy, and signature details differ between third-party sources, so none of that is stated here as fact.
  - Example third-party sources: https://theneoapps.com/docs/neo-cod-form-upsell/guides/courier-integration/steadfast/ and https://docs.rushflow.org/online-store/connect-couriers and https://npm.io/package/steadfast-merchant-sdk
- ORVIO implication: design the receiver to be defensive (verify token server-side, store raw payload, dedupe, reconcile by polling `status_by_cid`), and confirm the exact payload/signature from the in-panel webhook guide once the merchant account exists. Polling the status endpoints in §3 is the documented fallback.

## 6. Sandbox / test environment

- No sandbox is mentioned in the V1 doc or on the plugin page. Sources: the Google Docs URL and https://wordpress.org/plugins/steadfast-api/
- **UNVERIFIED (third-party, unanimous in sources found):** Steadfast has no sandbox/test mode — every booking on a live key creates a real parcel. Test with a mocked HTTP layer; if a live smoke test is unavoidable, use the read-only `GET /get_balance` first, and cancel any test consignment in the panel before pickup.
  - Example third-party sources: https://npm.io/package/steadfast-merchant-sdk and https://ornate-source.github.io/bddeliveries/ and https://jukto.site/docs/integrations/integrations-couriers-steadfast
- **UNVERIFIED caution (third-party):** repeated failed-auth attempts may lock the API key. Do not brute-force or test with deliberately wrong credentials. Source: https://raw.githubusercontent.com/sabbir-offc/bd-commerce/HEAD/CONTRIBUTING.md

## 7. How a merchant gets credentials

- Register as a merchant at https://www.steadfast.com.bd/register — per the terms: fill the registration panel (website/app), provide business name and contact details, agree to terms, verify via OTP sent to the merchant's primary email; the account then goes through verification (possible phone call / documents / business-address validation) before activation, notified by email or phone.
  - Source: https://www.packzy.com/terms-and-condition
- A Steadfast merchant account and API credentials are required to use the API/plugin. Credentials are an API key + secret key; the plugin FAQ says they come from the merchant dashboard, and also says you can contact Steadfast support for the API credentials for your account.
  - Source: https://wordpress.org/plugins/steadfast-api/
- **UNVERIFIED (third-party) exact panel path:** guides describe an **API** menu/page in the merchant panel (one unofficial SDK says “API → Your API keys”) where the key pair is shown/generated, and a separate **Webhook** page for callback URL + auth token. Confirm the exact labels after login.
  - Example third-party sources: https://npm.io/package/steadfast-merchant-sdk and https://theneoapps.com/docs/neo-cod-form-upsell/guides/courier-integration/steadfast/
- Support hotline in the terms: 09678-045045. Source: https://www.packzy.com/terms-and-condition

## 8. Pricing / COD notes (official terms only)

- COD service charge: **1%** cash handling & risk management charge, calculated **after deducting the delivery charge** from the collected amount. Source: https://www.packzy.com/terms-and-condition
- Delivery charges are payable for **all handed-over parcels, delivered or cancelled**. For COD parcels Steadfast deducts charges from accumulated collected bills; for non-COD/accredited merchants it bills after a specified period. Source: https://www.packzy.com/terms-and-condition
- **No return charge** for return parcels (the original delivery charge remains payable per the point above). Source: https://www.packzy.com/terms-and-condition
- All charges **exclude VAT & tax**. Source: https://www.packzy.com/terms-and-condition
- Prices depend on parcel size, weight, and destination; extra charges may apply for same-day/expedited/special handling; pricing can change with prior notice to merchants; customised charges are possible for merchants meeting Steadfast's criteria. Rate calculator: https://www.steadfast.com.bd/pricing — Source: https://www.packzy.com/terms-and-condition
- Coverage stated in terms: all 64 districts and 495 upazilas; same-day only in Dhaka Metro & Chattogram (CTG) Metro with pickup request + parcel entry before 11 am. Source: https://www.packzy.com/terms-and-condition
- COD amount semantics: customer pays the amount shown on the portal (adjustable only with merchant approval); `cod_amount = 0` means a non-COD/prepaid parcel, delivered against an OTP sent to the customer's phone. Source: https://www.packzy.com/terms-and-condition
- Payouts: merchants request disbursement through the merchant panel; options listed are bank transfer, mobile wallets (bKash, Nagad, Rocket), and cash at head office/certain hubs. Source: https://www.packzy.com/terms-and-condition
- **Not stated here:** specific per-route/per-kg taka rates. The official pricing page is a calculator and this research did not extract a rate card from a Steadfast-owned page; third-party rate tables exist but are **UNVERIFIED** and change over time. ORVIO should record its actual panel rates after registration and use those in margin calculations, remembering the 1%-after-delivery-charge COD fee and VAT exclusion above.

## 9. ORVIO build checklist (derived, not Steadfast claims)

1. Merchant account first: register, verify, then obtain Api-Key/Secret-Key from the panel (or support). No fake booking before credentials exist.
2. Store keys + webhook token server-side only; browser → ORVIO backend → `https://portal.packzy.com/api/v1`.
3. Create: `POST /create_order` with unique deterministic `invoice`, 11-digit phone, ≤100-char name, ≤250-char address, `cod_amount` in BDT including all charges (0 if prepaid). Save `consignment_id` + `tracking_code`.
4. Track: poll `GET /status_by_cid/{id}` (or by invoice/tracking code); map the 11 documented statuses; only `delivered`/`partial_delivered` imply balance added.
5. Money: `GET /get_balance`, `GET /payments`, `GET /payments/{payment_id}` for reconciliation; account for delivery charge on cancelled parcels, 1% COD fee after delivery charge, VAT excluded.
6. Webhook: implement receiver + polling fallback; confirm payload/signature in-panel before trusting it as the only status source.
7. No sandbox assumption: mock in tests; live smoke test = read-only balance check first; never test with wrong credentials.
