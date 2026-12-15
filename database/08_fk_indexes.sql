-- =============================================================================
-- Kitchen AI - 08 Foreign-key indexes
-- Every foreign key column gets an index. Without one, deleting or re-keying a
-- parent row takes a table lock on the child and blocks other users (seen while
-- testing Phase 3). Safe to re-run: existing indexes are skipped.
-- =============================================================================
alter session set ddl_lock_timeout = 30;

declare
    procedure ix (p_table in varchar2, p_column in varchar2) is
        l_name varchar2(128) := substr(p_table || '_' || replace(p_column, '_ID', ''), 1, 120) || '_FKI';
        l_n    number;
    begin
        select count(*) into l_n
          from user_ind_columns
         where table_name = p_table and column_name = p_column and column_position = 1;
        if l_n = 0 then
            execute immediate 'create index ' || l_name || ' on ' || p_table || ' (' || p_column || ')';
            dbms_output.put_line('created ' || l_name);
        end if;
    end ix;
begin
    ix('KA_BANK_ALERTS',           'MATCHED_ORDER_ID');
    ix('KA_COUPON_USAGE',          'COUPON_ID');
    ix('KA_COUPON_USAGE',          'CUSTOMER_ID');
    ix('KA_COUPON_USAGE',          'ORDER_ID');
    ix('KA_CUSTOMER_ADDRESSES',    'BUILDING_ID');
    ix('KA_DAILY_MENU',            'ITEM_ID');
    ix('KA_DAILY_MENU',            'SLOT_ID');
    ix('KA_FEEDBACK',              'CUSTOMER_ID');
    ix('KA_FEEDBACK',              'ORDER_ID');
    ix('KA_KITCHENS',              'PLAN_CODE');
    ix('KA_KITCHEN_SUBSCRIPTIONS', 'PLAN_CODE');
    ix('KA_ORDERS',                'ADDRESS_ID');
    ix('KA_ORDERS',                'BUILDING_ID');
    ix('KA_ORDERS',                'COUPON_ID');
    ix('KA_ORDERS',                'PARTNER_ID');
    ix('KA_ORDERS',                'SLOT_ID');
    ix('KA_ORDERS',                'SOURCE_LINK_ID');
    ix('KA_ORDER_ITEMS',           'DAILY_MENU_ID');
    ix('KA_ORDER_ITEMS',           'ITEM_ID');
    ix('KA_REFUNDS',               'ORDER_ID');
    ix('KA_REFUNDS',               'PAYMENT_ID');
    ix('KA_SHARE_LINKS',           'SLOT_ID');
    ix('KA_WA_MESSAGES',           'CUSTOMER_ID');
    ix('KA_WA_SESSIONS',           'CUSTOMER_ID');
    ix('KA_PARTY_ORDERS',          'CUSTOMER_ID');
    ix('KA_PARTY_ORDERS',          'CLOSE_SLOT_ID');
    ix('KA_PARTY_ITEMS',           'PARTY_ID');
    ix('KA_PARTY_ITEMS',           'ITEM_ID');
    ix('KA_PARTY_PAYMENTS',        'PARTY_ID');
    ix('KA_KITCHEN_CLOSURES',      'SLOT_ID');
    ix('KA_KITCHEN_CLOSURES',      'PARTY_ID');
    -- tenant key: needed so deleting a kitchen does not lock whole child tables
    ix('KA_BANK_ALERTS',           'KITCHEN_ID');
    ix('KA_BUILDINGS',             'KITCHEN_ID');
    ix('KA_COUPON_USAGE',          'KITCHEN_ID');
    ix('KA_CUSTOMER_ADDRESSES',    'KITCHEN_ID');
    ix('KA_DELIVERY_PARTNERS',     'KITCHEN_ID');
    ix('KA_FEEDBACK',              'KITCHEN_ID');
    ix('KA_KITCHEN_SUBSCRIPTIONS', 'KITCHEN_ID');
    ix('KA_ORDER_ITEMS',           'KITCHEN_ID');
    ix('KA_ORDER_STATUS_LOG',      'KITCHEN_ID');
    ix('KA_PAYMENTS',              'KITCHEN_ID');
    ix('KA_REFUNDS',               'KITCHEN_ID');
    ix('KA_USERS',                 'KITCHEN_ID');
    ix('KA_WA_MESSAGES',           'KITCHEN_ID');
    ix('KA_PARTY_ITEMS',           'KITCHEN_ID');
    ix('KA_PARTY_PAYMENTS',        'KITCHEN_ID');
end;
/
