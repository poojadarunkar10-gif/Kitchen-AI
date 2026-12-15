# Kitchen AI - Architecture

## Tenancy

Every business table carries `KITCHEN_ID`, and isolation does not rely on page code remembering to filter.

- **`KA_CTX.kitchen_id`**: inside an APEX session it returns only `G_KITCHEN_ID`. That item is set by `KA_AUTH.post_auth` and has restricted session-state protection. Outside APEX (scripts, jobs) it returns a package variable set with `ka_ctx.set_kitchen`.
- **`KA_V_<table>` views**: filter on `kitchen_id = ka_ctx.kitchen_id` `WITH CHECK OPTION`. **Pages only use these views**, never the base tables.
- **`<table>_BIU` triggers**: stamp `kitchen_id` and the audit columns. They reject inserts for another kitchen (ORA-20101) and changes of `kitchen_id` (ORA-20102).
- **Not tenant-scoped**: `KA_PLANS`, `KA_SUPPORT_NOTES`, `KA_APP_SETTINGS`, `KA_KITCHENS` (exposed as `KA_V_KITCHEN`, current kitchen only), `KA_USERS` (exposed as `KA_V_USERS`, without password columns), `KA_WA_INBOX`, `KA_AUDIT_LOG`.
- **Possible hardening**: VPD (`DBMS_RLS`) can be layered on once ADMIN grants `EXECUTE ON DBMS_RLS` (see GO-LIVE.md).

## Authentication and roles

- **Custom scheme** `ka_auth.authenticate`:
  - salted SHA-512, iterated
  - lock for 15 minutes after 5 failures
  - cancelled kitchens are blocked; a kitchen paused for non-payment lets only its owner in, to renew
- **`post_auth`** sets `G_KITCHEN_ID`, `G_USER_ID`, `G_ROLE`, `G_USER_NAME`, `G_KITCHEN_NAME`, `G_KITCHEN_STATUS` and `G_MUST_CHANGE_PWD`.
- **Roles and authorization schemes**:

  | Role | Scheme | Access |
  |---|---|---|
  | `OWNER` | `kitchen-owner` | setup, staff, payments |
  | `OWNER` | `kitchen-account` | subscription (still open while the kitchen is paused) |
  | `STAFF` | `kitchen-user` | daily operations |
  | `SUPER_ADMIN` | `super-admin` | platform console (pages 200-207) |

  `kitchen-user` and `kitchen-owner` fail while `G_KITCHEN_STATUS = SUSPENDED`, so a paused kitchen sees only Subscription. Page 1 sends a paused owner to page 90 and the super admin to page 200.

- **`ka_auth.set_password`**: in a kitchen session it can only reset users of that kitchen.
- **Password change**: the global page shows a banner, linked to page 40, while `G_MUST_CHANGE_PWD = 'Y'`.

## UI

- **Base**: Universal Theme (Vita), mobile first and installable as a PWA.
- **Custom layer**: `shared-components/static-files/css/kitchen-ai.css`:
  - saffron brand `#F2691D` and Plus Jakarta Sans
  - `ka-*` components: page head, KPI tiles, status pills, setup checklist, WhatsApp preview
- **Server-rendered fragments**: dashboard HTML comes from `KA_UI`, with all values escaped.
- **Client helpers**: `kitchen-ai.js` provides copy, share to WhatsApp (`wa.me/?text=`) and native share.

## Pages (Phases 0, 1 and 3-7)

| Page | Purpose | Access |
|---|---|---|
| 1 | Today: greeting, KPIs, setup checklist, slot cards | all |
| 2 | Kitchen profile (logo, FSSAI, GSTIN, hours) | owner |
| 3 / 4 | Meal slots (cut-off, delivery window) | owner |
| 5 / 6 / 7 | Delivery areas: societies and buildings | owner |
| 10 / 11 | Menu items with photo, veg flag, price | all |
| 12 / 13 | Categories | all |
| 20 / 21 | Daily menu per date and slot: add all, copy previous day, quantities | all |
| 22 | Share menu: tracked post (`KA_SHARE_LINKS`), WhatsApp preview, copy/share | all |
| 30 / 31 | Staff and temporary passwords | owner |
| 32 | Payments: UPI / Razorpay / COD | owner |
| 40 | Change password | every signed-in user |
| 50 | Order board: kanban by status, filters by date, slot, building, payment; one-tap next step; refreshes every minute | all |
| 51 | New order (phone/chat orders): dish picker with steppers, customer lookup by number, address, payment mode | all |
| 52 | Order: details, UPI QR and payment request, UTR, confirm/reject payment, next step, cash collected, cancel, history | all |
| 53 | Prep list: portions to cook per dish and slot, next-day pre-orders | all |
| 54 | Packing list by society and building; print; send route sheet on WhatsApp | all |
| 55 / 56 | Customers with order totals; edit, order history, addresses, DPDP delete | all (delete: owner) |
| 57 / 58 | Payments: money in, to verify, unpaid, cash due, refunds to make | all (refund: owner) |
| 60 | Delivery partner page (public, opened from the partner's secure link): their orders, call, picked up, delivered, cash collected | public, token |
| 61 / 62 | Delivery partners: add, deactivate, make a new link, send the link on WhatsApp | owner |
| 63 | Deliveries: assign each building or single order to a partner; send each partner their route sheet on WhatsApp | all (partners button: owner) |
| 65 | Customer order page (public, from the order link): status steps, UPI pay button, receipt, star rating | public, token |
| 66 | Receipt / tax invoice: FSSAI, GST break-up when a GSTIN is set; print or save as PDF | all |
| 70 / 71 | Coupons (percent, flat, first order) with validity, minimum order and limits; recent coupon use | owner |
| 73 | Feedback: rating by dish and by day, list with filters, mark low ratings as handled | all |
| 74 | Record feedback given on a call (from the order page) | all |
| 75 | Party orders: upcoming, enquiries and quotes, past, cancelled; status, total and payment per party | all |
| 76 | Party details: customer, occasion, guests, date and time, delivery or pickup, close the kitchen (whole day or one slot), extra charges, discount, advance | all |
| 77 | Party order: summary, dishes, next step, WhatsApp quote / confirmation / reminder / balance / thank-you, UPI QR for the balance, record payments and refunds, cancel | all |
| 78 | Party dish (dialog): from the menu or free text, quantity in plates, kg, pieces, litres, portions or boxes, price per unit, notes | all |
| 80 | Reports: revenue trend, average order, repeat orders, top dishes, slots, buildings, payment modes, Razorpay fees, cash to collect, coupons, menu-link performance | owner |
| 90 | Subscription: plan and renewal date, choose or renew a plan, pay by UPI and enter the reference, payment history and invoices | owner (also when paused) |
| 91 | Kitchen AI invoice for a paid subscription; print or save as PDF | owner, super admin |
| 100 | Landing page: features, pricing, start a free trial | public |
| 101 | Sign-up: kitchen, owner, FSSAI, optional GSTIN, plan, password; signs the owner straight in | public |
| 102 / 103 | Privacy Policy and Terms of Service (text from `ka_ops.legal_html`, details from Platform settings; shows "Draft for review" until marked reviewed) | public |
| 200 | Platform home: kitchens, renewals due, payments to check, money collected this month | super admin |
| 201 | Kitchens: search and filter; plan, status, renewal date, WhatsApp status, orders and messages in the last 30 days, last sign-in | super admin |
| 202 | Kitchen account: suspend, reactivate, extend, renewal reminder on WhatsApp, record a payment, support notes, subscriptions | super admin |
| 203 / 204 | Subscription payments: confirm a payment (issues the invoice and extends the plan) or mark it not received | super admin |
| 205 / 206 | Plans and prices | super admin |
| 207 | Platform settings: business details for invoices, UPI ID, GST rate, trial and grace days, grievance officer, legal versions | super admin |
| 208 | System health: storage against the 20 GB Free Tier, signed-in sessions, page speed, errors, background jobs, invalid objects, largest tables | super admin |
| 209 | Pilot: setup progress (8 steps), first order, days with orders in the last 14, orders and sales in the last 7 days, rating, state | super admin |
| 210 | Audit log: payments, refunds, payment settings, subscriptions, platform settings, plans, staff and customer deletions | super admin |
| 9999 | Sign in | public |

## Orders and payments (Phase 3)

- **One order API for every source**: `KA_ORDER` (`database/06_orders.sql`). Staff entry on page 51 uses it today, and the WhatsApp bot will call the same `place_order` in Phase 2.
- **Stock**: unpaid orders hold portions in `reserved_qty`, and confirmed orders move them to `sold_qty`. Daily-menu rows are updated with a guard (`max - sold - reserved >= qty`), so two people can never oversell the last portion.
- **Status flow**: `PENDING_PAYMENT -> PAYMENT_TO_VERIFY -> CONFIRMED -> PREPARING -> IN_ROUTE -> DELIVERED`, plus `CANCELLED` and `EXPIRED`. Every change is written to `KA_ORDER_STATUS_LOG`.
- **Payments**:
  - **UPI**: each order gets a unique paise amount (for example 420.29) and a `upi://pay` link and QR code. The customer sends the UTR, and the owner confirms after seeing the credit.
  - **COD**: the order is confirmed at once, then marked "cash collected".
  - **Razorpay**: recorded by hand until its webhook is built.
- **Expiry**: the scheduler job `KA_EXPIRE_UNPAID` runs every 5 minutes and releases stock from unpaid orders after the kitchen's time limit. The order board and payments page also run it on load.
- **Cancellation**: releases stock. If money was received, it opens a refund (`KA_REFUNDS`), which the owner closes with a reference on page 58.
- **Customer messages**: `ka_order.customer_message` builds the WhatsApp text for each event.
  - Until the API is connected, staff send it with one tap through `wa.me` click-to-chat.
  - Once `KA_KITCHEN_WA_CONFIG.status = CONNECTED`, the same text is also queued in `KA_WA_MESSAGES` for the Phase 2 sender.
- **Error handling**: the app-level handler `ka_error_handler` shows business errors (ORA-20xxx) as plain sentences.

## Delivery (Phase 4)

- **Partners** (`KA_DELIVERY`, `database/09_delivery.sql`) need no login. Each partner gets a random 40-character token, valid for 30 days. "New link" on page 62 replaces it, and the old link stops working at once.
- **Partner page** (page 60, public): `open_partner` checks the token against the base table, then sets `G_KITCHEN_ID` to the partner's kitchen, so all queries stay tenant-scoped. Every button re-checks the token and that the order is still assigned to that partner. The status log records the change as "Partner: <name>".
- **Assignment** (page 63): by building or by order. Delivered orders are never reassigned. "Send route" opens WhatsApp to the partner with the route sheet and their link.
- **Receipt** (FR-7.6, page 66 and the customer page): shows the FSSAI number. With a GSTIN it becomes a tax invoice with a CGST/SGST break-up. **Assumption to confirm with the CA:** prices include 5% GST (2.5% + 2.5%, restaurant service without ITC), computed back from the order total. Change `ka_engage.c_gst_rate` if needed. "Save as PDF" uses the browser's print window. A server-side PDF needs a print server.
- **Public links** are built by `KA_LINK`. The app's base URL is learned from the first real page request and saved in `KA_APP_SETTINGS`, so jobs and scripts can build links too.

## Engagement (Phase 5)

- **Coupons**: `place_order(p_coupon_code)` checks active dates, minimum order, total and per-customer limits, and "first order" (no earlier live order). A percent discount is capped by the maximum discount. Usage goes to `KA_COUPON_USAGE`. Cancelled or expired orders give the use back.
- **Feedback** (M10): the "delivered" message carries the customer's order link (`my-order?p65_t=<token>`), and the customer rates there in one tap. Staff can also record a rating from the order page. One rating is allowed per order. 4-5 stars shows the kitchen's Google review link. 1-3 stars appears on Today as "Low ratings to handle" until the owner marks it handled.
- **Dashboards** (M11, page 80, `ka_engage.dashboard`): plain HTML and CSS charts in one saffron hue. Values are in ink text, every bar has a hover/focus tooltip, every chart has a "Show as table" view, and no chart uses two axes. Revenue counts confirmed, preparing, out-for-delivery and delivered orders by menu date. "Repeat orders" is the share of orders from customers who had ordered before.

## SaaS layer (Phase 6)

- **Sign-up** (FR-1.1, 1.2; page 101, `ka_saas.signup` in `database/11_saas.sql`): checks the fields: a 10-digit mobile, a 14-digit FSSAI number, a valid GSTIN when given, a strong password, and an email not already in use. It accepts at most 20 sign-ups an hour, and a hidden field catches bots. It creates the kitchen on a free trial (`TRIAL_DAYS`, default 14), the owner login, payment and WhatsApp settings, and a pending request for the chosen plan, then signs the owner in.
- **Plans** (FR-1.3, `KA_PLANS`, page 205): Starter ₹999 a quarter for new kitchens only, Quarterly ₹1,999, Annual ₹6,999. Prices are edited on page 206.
- **Paying** (FR-1.3, interim until Razorpay is connected):
  1. The owner chooses a plan on page 90.
  2. They pay the platform's UPI ID (QR code and "pay on this phone" button), or by bank transfer, and enter the reference.
  3. The request shows on the admin pages as "Checking payment". Confirming it (page 204, `mark_paid`) numbers the invoice `KA/YYYY/0001` and extends the plan from the later of the payment date and the current end date, so no paid or trial days are lost. "Not received" sends it back to the owner with a note.
- **Invoice** (FR-12.2, page 91): seller details from Platform settings. With a platform GSTIN it becomes a tax invoice, with 18% GST included in the price (SAC 998314). Without one it is a plain invoice.
- **Lifecycle** (FR-1.6): the job `KA_SUBSCRIPTION_DAILY` runs at 00:30 India time.
  - A trial or plan past its end date moves to `GRACE` (`GRACE_DAYS`, default 7). Ordering still works and the owner sees a banner.
  - After the grace days the kitchen is `SUSPENDED` with reason `NON_PAYMENT`: new orders are refused and only the owner can sign in, to renew. A confirmed payment reactivates it.
  - Renewal reminders are written to the audit log at 7, 3 and 1 days left. The owner sees a banner from 7 days out, and the admin can send a WhatsApp reminder by click-to-chat (page 202). Automatic WhatsApp reminders wait for Phase 2.
- **Admin console** (M12, pages 200-207): kitchens with plan, status, renewal date, WhatsApp status and 30-day usage (FR-12.1, 12.3); payments and invoices (FR-12.2); suspend, reactivate, extend and support notes (FR-12.4). The admin views `KA_ADM_KITCHENS` and `KA_ADM_SUBSCRIPTIONS` read the base tables, and every admin procedure checks `G_ROLE = SUPER_ADMIN`.
- **Currency**: the app sets `NLS_CURRENCY` to ₹ for each session (application initialization code), so `FML` format masks show rupees.
- **Deleting a kitchen** (test data only): on Autonomous Database, run `alter session disable parallel dml` first, or the foreign-key checks can deadlock (ORA-12860).

## Pilot and go-live (Phase 7)

The operating routine is in [GO-LIVE.md](GO-LIVE.md).

- **Legal pages** (pages 102, 103): `ka_ops.legal_html` builds the Privacy Policy (DPDP Act 2023: roles, data, purposes, sharing, retention, rights, grievance officer) and the Terms of Service. Names and contacts come from Platform settings. Footer links are on the landing, sign-up and sign-in pages.
- **Consent record**: sign-up stores the accepted Terms version and time in `KA_KITCHENS.TERMS_VERSION` and `TERMS_ACCEPTED_ON`. Customers' message consent is `KA_CUSTOMERS.OPT_IN` / `OPT_IN_ON`.
- **Audit triggers** (`database/12_golive.sql`) write to `KA_AUDIT_LOG` in the same transaction as the change: platform settings (old and new value), plans, a kitchen's payment settings (UPI ID, modes, limits; old and new value), order payments (status, UTR, amount) and refunds. Package code already logs sign-ups, subscription payments, suspensions, password changes and customer deletions.
- **Monitoring** (`ka_ops.health_html`, page 208): reads `USER_SEGMENTS`, `APEX_WORKSPACE_SESSIONS`, `APEX_WORKSPACE_ACTIVITY_LOG` and the scheduler views. A job counts as late when its next run is more than 15 minutes overdue. Errors that start with "Access denied" are not counted.
- **Pilot tracker** (`KA_ADM_PILOT`, page 209): the setup steps match the Today checklist. States: Setting up, Stuck in setup (no order 3 days after sign-up), Active, Running daily (orders on at least 10 of the last 14 days), Gone quiet (no orders for 3 days), Paused.
- **Deleting a kitchen** (`ka_ops.purge_kitchen`, `database/tools/remove_kitchen.sql`): deletes child tables before parents. The kitchen's slug must be given as confirmation. The procedure does not commit; the script dry-runs unless told DELETE.
- **Not possible yet, needs the database ADMIN**: VPD policies (`EXECUTE ON DBMS_RLS`) and a separate development workspace.

## Party orders (M13, release 1.5)

Birthday, pooja, kitty-party and office orders for many guests (`KA_PARTY`, `database/13_party.sql`, pages 75-78). Owner and staff enter them; customers do not order parties through the bot.

- **Separate from daily orders**: tables `KA_PARTY_ORDERS`, `KA_PARTY_ITEMS`, `KA_PARTY_PAYMENTS`. Parties do not use the daily menu or its stock. A dish can be picked from the menu (name and price filled in) or typed, in plates, kg, pieces, litres, portions or boxes.
- **Status flow**: `ENQUIRY -> QUOTED -> CONFIRMED -> PREPARING -> DELIVERED`, plus `CANCELLED`. Quoting and confirming need at least one dish, and confirming needs a date that has not passed. Recording an advance confirms an enquiry or quote automatically.
- **Money**: total = dishes + extra charges - discount. `paid_amount` is the sum of the party's payments; a negative payment records a refund. The page shows a UPI QR code for the balance (`upi://pay`, straight to the kitchen's UPI ID).
- **Closing the kitchen**: a party can close the kitchen for regular orders on its date, for the whole day or one slot. `ka_party.sync` keeps one `KA_KITCHEN_CLOSURES` row per such party and removes it when the party is cancelled.
  - Trigger `KA_ORDERS_CLOSED_BI` refuses any regular order for a closed date or slot, whatever its source (staff page now, WhatsApp bot later).
  - `KA_V_DAILY_MENU_LIVE` shows those dishes as `CLOSED`, so the shared menu post leaves them out.
  - Orders booked before the closure are not cancelled; the party page warns how many there are.
- **WhatsApp**: quote (dishes, total, advance and UPI ID), confirmation, reminder, balance request and thank-you (with the Google review link), sent by click-to-chat (`wa.me`) like other customer messages.
- **Elsewhere**: Today (page 1) lists parties in the next 7 days, with a "Kitchen closed" tag. The prep list (page 53) adds the dishes of confirmed and cooking parties for the chosen date. A party's phone number links it to the customer record.

## Phase plan

Phase numbers follow the requirements document.

| Phase | Scope | Status |
|---|---|---|
| 0 | Foundations: schema, tenancy, login, roles, theme, Git | Done |
| 1 | Kitchen setup, daily menu, share post with tracked link | Done |
| 2 | WhatsApp ordering: Cloud API webhook, bot, message sender | Deferred: integration not ready |
| 3 | Payments: UPI / Razorpay / COD to Confirmed, UPI verification, expiry, refunds | Done, except the Razorpay payment link and webhook and the bank-alert auto-match (FR-6.5/6.6), which need the integrations |
| 4 | Kitchen operations: board, prep, packing, delivery partners, invoice | Done. A server-side PDF invoice needs a print server; the browser print / save as PDF is used meanwhile |
| 5 | Engagement: coupons, feedback, dashboards and reports | Done. Automatic feedback requests and owner alerts on WhatsApp wait for Phase 2 |
| 6 | SaaS layer: sign-up, subscription billing, super-admin console | Done. Payment is UPI plus admin confirmation until Razorpay is connected; WhatsApp Embedded Signup waits for Phase 2 |
| 7 | Pilot and go-live | Built: legal pages and consent record, audit triggers, system health, pilot tracker, kitchen deletion. Waiting: lawyer review, pilot kitchens, Meta app review (Phase 2), VPD and a development workspace (database ADMIN) |
