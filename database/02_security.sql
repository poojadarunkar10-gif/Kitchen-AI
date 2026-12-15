-- =============================================================================
-- Kitchen AI - 02 Tenant security
--
-- Why this design: the parsing schema has no EXECUTE on DBMS_RLS (VPD) and no
-- CREATE ANY CONTEXT on Autonomous DB, so tenant isolation is enforced with
-- objects the schema can own itself:
--
--   KA_CTX            resolves the current kitchen. Inside an APEX session it
--                     ONLY trusts the application item G_KITCHEN_ID, which is
--                     set by post-authentication and is session-state
--                     protected (cannot be set from the browser). Outside APEX
--                     (ORDS webhooks, scheduler jobs) code calls
--                     ka_ctx.set_kitchen() and ka_ctx.clear() explicitly.
--   KA_V_* views      one per tenant table: rows of the current kitchen only,
--                     WITH CHECK OPTION so writes cannot target another kitchen.
--                     ALL owner/staff APEX pages read and write these views.
--   KA_*_BIU triggers stamp KITCHEN_ID on insert, forbid changing it, and keep
--                     the audit columns. Application code never sets either.
--
-- When ADMIN grants EXECUTE ON DBMS_RLS, a VPD policy can be added on the base
-- tables as an extra layer without changing any page (see docs/ARCHITECTURE.md).
-- =============================================================================

create or replace package ka_ctx authid definer as
    -- Current kitchen for this request; null when there is no tenant context.
    function kitchen_id return number;
    -- Current user name (APEX user, else database user).
    function user_name return varchar2;
    -- Current date/time in the kitchen's time zone (India for the pilot).
    function now return date;
    function today return date;
    -- For non-APEX callers only (ORDS handlers, jobs). Always pair with clear().
    procedure set_kitchen (p_kitchen_id in number);
    procedure clear;
end ka_ctx;
/

create or replace package body ka_ctx as
    g_kitchen_id number;

    function in_apex return boolean is
    begin
        return sys_context('APEX$SESSION', 'APP_SESSION') is not null;
    end in_apex;

    function kitchen_id return number is
    begin
        -- An APEX request never falls back to the package variable: pooled
        -- database sessions are shared, so only session state is trusted there.
        if in_apex then
            return nv('G_KITCHEN_ID');
        end if;
        return g_kitchen_id;
    end kitchen_id;

    function user_name return varchar2 is
    begin
        return coalesce(sys_context('APEX$SESSION', 'APP_USER'), sys_context('USERENV', 'SESSION_USER'));
    end user_name;

    function now return date is
    begin
        return cast(systimestamp at time zone 'Asia/Kolkata' as date);
    end now;

    function today return date is
    begin
        return trunc(now);
    end today;

    procedure set_kitchen (p_kitchen_id in number) is
    begin
        g_kitchen_id := p_kitchen_id;
    end set_kitchen;

    procedure clear is
    begin
        g_kitchen_id := null;
    end clear;
end ka_ctx;
/

-- -----------------------------------------------------------------------------
-- Generate audit/tenant triggers and tenant views for every KA_ table.
-- Re-runnable: uses CREATE OR REPLACE.
-- -----------------------------------------------------------------------------
declare
    -- Tables that carry KITCHEN_ID but must not be auto-stamped / auto-viewed
    -- the generic way.
    function is_tenant_table (p_table in varchar2) return boolean is
    begin
        return p_table not in ('KA_KITCHENS', 'KA_USERS', 'KA_WA_INBOX', 'KA_AUDIT_LOG', 'KA_PLANS', 'KA_SUPPORT_NOTES', 'KA_APP_SETTINGS');
    end;

    function has_col (p_table in varchar2, p_col in varchar2) return boolean is
        l_cnt pls_integer;
    begin
        select count(*) into l_cnt from user_tab_columns where table_name = p_table and column_name = p_col;
        return l_cnt > 0;
    end;

    function col_list (p_table in varchar2, p_exclude in varchar2 default null) return varchar2 is
        l_cols varchar2(32767);
    begin
        for c in (select column_name from user_tab_columns
                  where table_name = p_table
                    and (p_exclude is null or instr(',' || p_exclude || ',', ',' || column_name || ',') = 0)
                  order by column_id) loop
            l_cols := l_cols || case when l_cols is not null then ', ' end || lower(c.column_name);
        end loop;
        return l_cols;
    end;
begin
    for t in (select table_name from user_tables where table_name like 'KA\_%' escape '\' order by table_name) loop
        if t.table_name in ('KA_AUDIT_LOG', 'KA_APP_SETTINGS') then
            continue;
        end if;

        -- 1. Audit + tenant stamping trigger -----------------------------------
        execute immediate
            'create or replace trigger ' || lower(substr(t.table_name, 1, 124)) || '_biu' || chr(10) ||
            'before insert or update on ' || lower(t.table_name) || ' for each row' || chr(10) ||
            'begin' || chr(10) ||
            '    if inserting then' || chr(10) ||
            '        :new.created_on := ka_ctx.now;' || chr(10) ||
            '        :new.created_by := ka_ctx.user_name;' || chr(10) ||
            case when is_tenant_table(t.table_name) and has_col(t.table_name, 'KITCHEN_ID') then
            '        :new.kitchen_id := coalesce(:new.kitchen_id, ka_ctx.kitchen_id);' || chr(10) ||
            '        if :new.kitchen_id is null then' || chr(10) ||
            '            raise_application_error(-20100, ''No kitchen context for ' || t.table_name || ''');' || chr(10) ||
            '        end if;' || chr(10) ||
            '        if ka_ctx.kitchen_id is not null and :new.kitchen_id <> ka_ctx.kitchen_id then' || chr(10) ||
            '            raise_application_error(-20101, ''Cross-kitchen insert blocked on ' || t.table_name || ''');' || chr(10) ||
            '        end if;' || chr(10)
            end ||
            '    elsif updating then' || chr(10) ||
            case when is_tenant_table(t.table_name) and has_col(t.table_name, 'KITCHEN_ID') then
            '        if :new.kitchen_id <> :old.kitchen_id then' || chr(10) ||
            '            raise_application_error(-20102, ''Kitchen of a record cannot be changed'');' || chr(10) ||
            '        end if;' || chr(10)
            end ||
            '        :new.created_on := :old.created_on;' || chr(10) ||
            '        :new.created_by := :old.created_by;' || chr(10) ||
            '    end if;' || chr(10) ||
            '    :new.updated_on := ka_ctx.now;' || chr(10) ||
            '    :new.updated_by := ka_ctx.user_name;' || chr(10) ||
            'end;';

        -- 2. Tenant view ---------------------------------------------------------
        if is_tenant_table(t.table_name) and has_col(t.table_name, 'KITCHEN_ID') then
            execute immediate
                'create or replace view ka_v_' || lower(substr(t.table_name, 4)) || ' as' || chr(10) ||
                'select ' || col_list(t.table_name) || chr(10) ||
                'from ' || lower(t.table_name) || chr(10) ||
                'where kitchen_id = (select ka_ctx.kitchen_id from dual)' || chr(10) ||
                'with check option';
        end if;
    end loop;
end;
/

-- The kitchen's own master row (profile page). One row: the current kitchen.
create or replace view ka_v_kitchen as
select kitchen_id, name, slug, owner_name, mobile, email, address, city, pincode, fssai_no, gstin, tagline,
       logo, logo_mimetype, logo_filename, logo_updated, open_time, close_time, google_review_url,
       status, suspended_reason, plan_code, valid_till, timezone, created_on, created_by, updated_on, updated_by
from ka_kitchens
where kitchen_id = (select ka_ctx.kitchen_id from dual)
with check option;

-- Staff management: the kitchen's users WITHOUT password columns.
create or replace view ka_v_users as
select user_id, kitchen_id, name, login, mobile, role, must_change_pwd, failed_attempts,
       locked_until, last_login_on, active, created_on, created_by, updated_on, updated_by
from ka_users
where kitchen_id = (select ka_ctx.kitchen_id from dual)
  and role in ('OWNER', 'STAFF')
with check option;

-- Users of a kitchen are stamped too (owner creates staff), but SUPER_ADMIN rows
-- legitimately have no kitchen, so KA_USERS gets its own trigger.
create or replace trigger ka_users_biu
before insert or update on ka_users for each row
begin
    :new.login := lower(trim(:new.login));
    if inserting then
        :new.created_on := ka_ctx.now;
        :new.created_by := ka_ctx.user_name;
        if :new.role <> 'SUPER_ADMIN' then
            :new.kitchen_id := coalesce(:new.kitchen_id, ka_ctx.kitchen_id);
        end if;
    else
        :new.created_on := :old.created_on;
        :new.created_by := :old.created_by;
    end if;
    :new.updated_on := ka_ctx.now;
    :new.updated_by := ka_ctx.user_name;
end;
/
