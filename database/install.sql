-- Kitchen AI - database install. Run from this folder with SQLcl:
--   sql -name "<saved connection>" @install.sql
whenever sqlerror exit failure rollback
set define off
set feedback on
set serveroutput on
prompt === 01 tables
@@01_tables.sql
prompt === 02 tenant security
@@02_security.sql
prompt === 03 packages and live views
@@03_packages.sql
prompt === 04 seed data
@@04_seed.sql
prompt === 05 ui fragments
@@05_ui.sql
prompt === 06 orders and payments (package, views, expiry job)
@@06_orders.sql
prompt === 07 order screens and error handler
@@07_order_ui.sql
prompt === 08 foreign-key indexes
@@08_fk_indexes.sql
prompt === 09 delivery partners and assignment
@@09_delivery.sql
prompt === 10 receipt, feedback, coupons report, dashboards
@@10_engagement.sql
prompt === 11 SaaS: sign-up, subscriptions, admin console, daily job
@@11_saas.sql
prompt === 12 go-live: legal, audit, health, pilot
@@12_golive.sql
prompt === 13 party / bulk orders
@@13_party.sql
prompt === invalid objects (should be none)
select object_type, object_name from user_objects where status <> 'VALID' order by 1, 2;
exit
