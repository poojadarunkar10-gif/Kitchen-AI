-- Kitchen AI - migration for databases installed before Phases 4-5.
-- Adds columns, then regenerates the tenant views (02) so they expose them.
-- Fresh installs get these columns from 01_tables.sql and skip this file.
set define off
declare
    procedure add_col (p_table varchar2, p_col varchar2, p_ddl varchar2) is
        l_n number;
    begin
        select count(*) into l_n from user_tab_columns where table_name = p_table and column_name = p_col;
        if l_n = 0 then
            execute immediate 'alter table ' || p_table || ' add (' || p_ddl || ')';
        end if;
    end;
    procedure add_con (p_table varchar2, p_con varchar2, p_ddl varchar2) is
        l_n number;
    begin
        select count(*) into l_n from user_constraints where constraint_name = p_con;
        if l_n = 0 then
            execute immediate 'alter table ' || p_table || ' add constraint ' || p_con || ' ' || p_ddl;
        end if;
    end;
begin
    add_col('KA_ORDERS',   'PUBLIC_TOKEN', 'public_token varchar2(64)');
    add_con('KA_ORDERS',   'KA_ORDERS_UK2', 'unique (public_token)');
    add_col('KA_FEEDBACK', 'ACK', 'ack varchar2(1) default ''N'' not null');
    add_con('KA_FEEDBACK', 'KA_FEEDBACK_CK2', 'check (ack in (''Y'',''N''))');
    add_con('KA_FEEDBACK', 'KA_FEEDBACK_UK1', 'unique (order_id)');
end;
/
@@../02_security.sql
