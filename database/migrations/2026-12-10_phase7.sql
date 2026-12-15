-- Kitchen AI - migration for databases installed before Phase 7.
-- 12_golive.sql adds the consent columns, then 11_saas.sql (which records them at sign-up) is recompiled.
set define off
@@../12_golive.sql
@@../11_saas.sql
exec dbms_utility.compile_schema(user, false)
