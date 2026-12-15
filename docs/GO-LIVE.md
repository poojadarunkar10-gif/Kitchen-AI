# Kitchen AI - pilot and go-live runbook

For whoever runs the Kitchen AI platform day to day (AI Apex Studio). Pages are in app 26100; "admin" means signing in as the super admin.

## 1. Before the first pilot kitchen

Do these once, in this order.

| # | Step | Where |
|---|---|---|
| 1 | Sign in as `admin@kitchenai.app` and change the seed password. If it is lost, reset it with `exec ka_auth.set_password('admin@kitchenai.app', '<new>', 'Y')` | Change Password (top bar) |
| 2 | Fill in **Platform settings**: business name and address, support email and phone, **UPI ID** for subscription payments (use a business or merchant UPI ID; UPI apps may flag personal IDs), GSTIN if registered | Admin > Platform Settings |
| 3 | Fill in the **Legal and privacy** settings: grievance officer name and email (required by the DPDP Act), city for legal disputes | Admin > Platform Settings |
| 4 | Have a lawyer review the **Privacy Policy** and **Terms of Service** (`.../kitchen-ai/privacy`, `.../kitchen-ai/terms`). Change the text in `database/12_golive.sql` (`ka_ops.legal_html`), re-run that script, set new version dates, then switch on "Legal text reviewed by a lawyer". Until then both pages show a "Draft for review" notice. | Lawyer, then Platform Settings |
| 5 | Confirm with the CA: GST on kitchen receipts (5% included) and on Kitchen AI invoices (18% included when a GSTIN is set) | CA |
| 6 | Decide about the demo kitchen "Annapurna Home Kitchen": keep it for demos, or delete it with `tools/remove_kitchen.sql` (section 5) | |
| 7 | Ask the database ADMIN for the hardening grants in section 6 | Database ADMIN |
| 8 | Check **System Health**: every tile green | Admin > System Health |

## 2. Onboarding a pilot kitchen

1. Send the owner the sign-up link (`.../kitchen-ai/signup`), or sit with them while they sign up. They get a 14-day free trial.
2. Walk through the setup checklist on their **Today** page: profile with FSSAI number, meal slots, delivery areas, at least 3 dishes, payment modes, a daily menu, sharing the menu, a test order.
3. Run one full lunch slot together: orders on the board, prep list, packing list, assign the delivery partner, mark delivered.
4. Add a support note on their account page (Admin > Kitchens > kitchen) with what was agreed.

## 3. Daily routine during the pilot (10 minutes)

| Check | Where | Act when |
|---|---|---|
| Health tiles | Admin > System Health | Any tile amber or red (see section 4) |
| Kitchens that need attention | Admin > Pilot, filter "Needs attention" | "Stuck in setup" (no order 3 days after sign-up) or "Gone quiet" (no orders for 3 days): call the owner |
| Subscription payments to confirm | Admin > Platform | Match the amount in your bank or UPI app, then confirm or mark "not received" |
| Renewals due | Admin > Platform | Send the WhatsApp reminder from the kitchen's page |

Weekly: read the **Audit Log** for unexpected changes to a kitchen's UPI ID or payment settings, and note storage use on System Health.

**Pilot success** (requirements, Phase 7): pilot kitchens run daily. The Pilot page calls a kitchen "Running daily" when it had orders on at least 10 of the last 14 days.

## 4. When something is wrong

| Symptom | What to do |
|---|---|
| "Background jobs: Check" on System Health | Look at the jobs table on the same page. A failed run shows the error in `user_scheduler_job_run_details`. A late job: run it once with `exec dbms_scheduler.run_job('KA_EXPIRE_UNPAID', true)`, then `exec dbms_scheduler.disable('KA_EXPIRE_UNPAID')` and `exec dbms_scheduler.enable('KA_EXPIRE_UNPAID')`. If both jobs are late at once, check the database's status in the OCI console (maintenance or a stopped instance). |
| "Database objects: invalid" | `exec dbms_utility.compile_schema(user, false)`, then check again. |
| Page errors listed | The message names the page and component. Errors that start with "Access denied" are normal (someone opened a page they may not use) and are not counted. |
| Storage over 50% of 20 GB, or "90% under" above 3 s | Plan the move to a paid Autonomous Database before onboarding more kitchens (requirements: monitor, upgrade before paid launch). |
| A kitchen owner is locked out | Five wrong passwords lock the login for 15 minutes. The owner can reset staff passwords; for the owner, use `ka_auth.set_password` as in step 1. |

## 5. Closing a kitchen and deleting its data

The Terms promise to delete a closed kitchen's data 30 days after closing.

1. Suspend the kitchen (Admin > Kitchens > kitchen > Suspend) and add a support note with the closing date.
2. If tax law still requires them, export its orders and payments first, for example with SQLcl: `set sqlformat csv`, `spool orders.csv`, `select * from ka_orders where kitchen_id = <id>;` (and the same for `ka_payments`).
3. After 30 days, dry run, then delete:

```sql
sql -name "<connection>" @tools/remove_kitchen.sql <kitchen_id> <slug> DRYRUN
sql -name "<connection>" @tools/remove_kitchen.sql <kitchen_id> <slug> DELETE
```

The slug must match the kitchen, or nothing is deleted. The deletion itself stays in the audit log.

## 6. Hardening that needs the database ADMIN

| Item | Why | Ask for |
|---|---|---|
| Virtual Private Database | The requirements ask for VPD on top of the current isolation (tenant views, triggers, authorization schemes). This schema cannot create policies yet. | `grant execute on dbms_rls to WKSP_CLOUDKITCHEN;` Then the policies are added as a separate, tested step. |
| Separate development workspace | The requirements ask for separate development and production workspaces. Today everything runs in `CLOUDKITCHEN`. | A second workspace, for example `CLOUDKITCHEN_DEV` with its own schema. Build there, then `apex export` / `apex import` into production. |

## 7. Backups and restore test

- Autonomous Database takes automatic backups.
- **Every quarter**, prove a restore works: in the OCI console, create a clone of the database from a backup, sign in to the app on the clone, open a few pages, then delete the clone. If your tier does not offer clone-from-backup, export the schema with Data Pump instead and import it into a test schema.
- Keep the APEXlang source and `database/` scripts in Git; they rebuild the app and schema from scratch (`README.md`).

## 8. Go-live gates (requirements, Phase 7)

| Gate | Status |
|---|---|
| Pilot kitchens run daily | Track on Admin > Pilot |
| Privacy Policy and Terms published | Published as drafts; lawyer review pending (section 1, step 4) |
| Meta app review approved | Waits for the WhatsApp integration (Phase 2) |
| Decide on a paid database tier | Before paid launch, from System Health trends |
