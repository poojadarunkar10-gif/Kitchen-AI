# Kitchen AI

Multi-tenant SaaS for home and cloud kitchens: daily menus, ordering through WhatsApp, payments and delivery.
It is built on Oracle APEX 26.1 and Autonomous Database. The application source is APEXlang, kept in Git.

| | |
|---|---|
| Workspace / schema | `CLOUDKITCHEN` / `WKSP_CLOUDKITCHEN` |
| Application | ID **26100**, alias `kitchen-ai` |
| URL | https://gfb8de5adaa5155-apexa.adb.ap-mumbai-1.oraclecloudapps.com/ords/r/cloudkitchen/kitchen-ai/ |
| Tooling | SQLcl 26.3+ (`apex validate` / `apex import` / `apex export`) |

## Layout

```
database/   install.sql runs 01..13 in order
  01_tables.sql     all KA_ tables
  02_security.sql   KA_CTX, tenant triggers, KA_V_* views
  03_packages.sql   KA_AUTH, KA_MENU, KA_SHARE, KA_V_DAILY_MENU_LIVE
  04_seed.sql       plans, super admin, demo kitchen (prints initial passwords)
  05_ui.sql         KA_UI: HTML fragments for the dashboard
  06_orders.sql     KA_ORDER: orders, stock, payments, refunds, expiry job
  07_order_ui.sql   KA_ORDER_UI: board, picker, order, prep, packing; app error handler
  08_fk_indexes.sql indexes on every foreign key
  09_delivery.sql   KA_DELIVERY: partners, secure links, assignment, route sheet, partner page
  10_engagement.sql KA_ENGAGE: receipt (GST/FSSAI), customer order page, feedback, dashboards
  11_saas.sql       KA_SAAS: sign-up, plans, subscription payments and invoices, trial/grace/suspension job, admin console
  12_golive.sql     KA_OPS: Privacy Policy and Terms, audit triggers, system health, pilot tracker, kitchen deletion
  13_party.sql      KA_PARTY: party / bulk orders, closed days (blocks regular orders), WhatsApp quote and reminders
  tools/           remove_kitchen.sql (delete all data of one kitchen; dry run by default)
  migrations/      upgrade scripts for databases installed before a phase (2026-12-09_phase4_5.sql, 2026-12-10_phase6.sql, 2026-12-10_phase7.sql, 2026-12-15_party_orders.sql)
apex/kitchen-ai/    APEXlang application (pages/, shared-components/)
docs/               architecture and phase plan
```

## Install on a new schema

```sql
-- 1. database objects + seed (run from database/)
sql -name "<connection>" @install.sql
-- 2. application
apex validate -input apex/kitchen-ai
apex import   -input apex/kitchen-ai -workspace CLOUDKITCHEN -id 26100
```

App IDs are unique per APEX instance. ID 100 is taken by another workspace on this instance, so use 26100.
The seed script prints each user's initial password once. All seeded users must change their password at first sign-in.

New kitchens sign up themselves at `.../kitchen-ai/welcome` (landing page) or `.../kitchen-ai/signup`.
The super admin (`admin@kitchenai.app`) lands on the platform console. Before taking real payments, fill in Platform settings (page 207): UPI ID, business address and, if registered, GSTIN.

## Change the app

1. Edit the `.apx` files.
2. Run `apex validate -input apex/kitchen-ai`.
3. Run `apex import ... -id 26100`.

If someone changes the app in App Builder, export it first so Git stays the source of truth:
`apex export -applicationid 26100 -exptype APEXLANG`.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design and the phase plan.
See [docs/GO-LIVE.md](docs/GO-LIVE.md) for the pilot and go-live runbook.

See [docs/TESTING.md](docs/TESTING.md) for the test plan (laptop, iPhone and Android).
