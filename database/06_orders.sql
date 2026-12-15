-- =============================================================================
-- Kitchen AI - 06 Orders and payments (Phase 3: M4, M6, M7)
-- One API for every order source: staff entry in APEX today, the WhatsApp bot
-- in Phase 2. All reads and writes go through the tenant views (KA_V_*), so the
-- package can never touch another kitchen's rows.
--
-- Stock model (KA_DAILY_MENU):
--   reserved_qty  held by unpaid orders (PENDING_PAYMENT, PAYMENT_TO_VERIFY)
--   sold_qty      held by confirmed orders (CONFIRMED .. DELIVERED)
-- Status flow (FR-7.2):
--   PENDING_PAYMENT -> PAYMENT_TO_VERIFY -> CONFIRMED -> PREPARING -> IN_ROUTE -> DELIVERED
--   any state before DELIVERED -> CANCELLED;  unpaid past expiry -> EXPIRED
-- =============================================================================

-- -----------------------------------------------------------------------------
-- App-level settings (not tenant data) and public links.
-- APP_BASE_URL is captured from the first APEX request so links can also be
-- built outside APEX (scheduler, WhatsApp sender).
-- -----------------------------------------------------------------------------
declare
    l_n number;
begin
    select count(*) into l_n from user_tables where table_name = 'KA_APP_SETTINGS';
    if l_n = 0 then
        execute immediate 'create table ka_app_settings (
            name       varchar2(60)   not null,
            value      varchar2(4000),
            updated_on date,
            constraint ka_app_settings_pk primary key (name))';
    end if;
end;
/

create or replace package ka_link authid definer as
    -- https://host/ords/r/<workspace>/<app>/  (trailing slash)
    function base_url return varchar2;
    -- Public page link: base_url || page_alias || '?' || item || '=' || value  (no session, no checksum)
    function public_url (p_page_alias in varchar2, p_item in varchar2, p_value in varchar2) return varchar2;
end ka_link;
/

create or replace package body ka_link as
    function base_url return varchar2 is
        pragma autonomous_transaction;
        l_url varchar2(4000);
    begin
        if sys_context('APEX$SESSION', 'APP_SESSION') is not null then
            begin
                -- SCRIPT is "./ords/" or, on a friendly URL, "./ords/r/<ws>/<app>/": keep the part before /r/
                select rtrim(regexp_replace(apex_util.host_url('SCRIPT'), '/r/.*$', '/'), '/') || '/r/'
                       || lower(w.path_prefix) || '/' || lower(a.alias) || '/'
                  into l_url
                  from apex_applications a
                  join apex_workspaces w on w.workspace = a.workspace
                 where a.application_id = nv('APP_ID');
                -- no web request (scripts, jobs, apex_session): host is empty, keep the saved URL
                if not regexp_like(l_url, '^https?://[A-Za-z0-9.-]+[.][A-Za-z]') then
                    raise no_data_found;
                end if;
                merge into ka_app_settings s
                using (select 'APP_BASE_URL' name from dual) x on (s.name = x.name)
                when matched then update set s.value = l_url, s.updated_on = sysdate where s.value <> l_url or s.value is null
                when not matched then insert (name, value, updated_on) values ('APP_BASE_URL', l_url, sysdate);
                commit;
                return l_url;
            exception
                when others then
                    rollback;
            end;
        end if;
        select max(value) into l_url from ka_app_settings where name = 'APP_BASE_URL';
        commit;
        return l_url;
    end base_url;

    function public_url (p_page_alias in varchar2, p_item in varchar2, p_value in varchar2) return varchar2 is
    begin
        return base_url || lower(p_page_alias) || '?' || lower(p_item) || '=' || utl_url.escape(p_value, true, 'AL32UTF8');
    end public_url;
end ka_link;
/
create or replace package ka_order authid definer as
    -- Customer by WhatsApp number (any format); null when unknown.
    function find_customer (p_phone in varchar2) return number;
    -- Find or create a customer; updates the name when one is given.
    function upsert_customer (p_phone in varchar2, p_name in varchar2) return number;
    -- Reuse the customer's address for this building + flat, or create it; it becomes the default.
    function save_address (p_customer_id in number, p_building_id in number,
                           p_flat_no in varchar2, p_landmark in varchar2 default null) return number;

    -- Place an order. p_items is JSON: [{"dm":<daily_menu_id>,"qty":<n>}, ...]
    -- Validates cut-off, stock, delivery area, minimum order and payment mode.
    -- COD orders are confirmed at once; UPI/RZP orders hold stock until paid or expired.
    function place_order (p_customer_id        in number,
                          p_address_id         in number,
                          p_menu_date          in date,
                          p_slot_id            in number,
                          p_items              in clob,
                          p_pay_mode           in varchar2,
                          p_notes              in varchar2 default null,
                          p_source_link_id     in number   default null,
                          p_allow_after_cutoff in varchar2 default 'N',
                          p_coupon_code        in varchar2 default null) return number;

    -- Discount a coupon gives on a subtotal (items + packaging) for a customer (FR-9.1, FR-9.2).
    -- Raises a readable error when the coupon cannot be used.
    function coupon_discount (p_code in varchar2, p_customer_id in number, p_subtotal in number) return number;
    -- Name written to the status history instead of the signed-in user (e.g. a delivery partner).
    procedure set_actor (p_name in varchar2);

    -- upi://pay link with the order's unique amount and reference (FR-6.3).
    function upi_link (p_order_id in number) return varchar2;
    -- Customer says "I've paid" and gives the UTR (FR-6.4).
    procedure submit_utr (p_order_id in number, p_utr in varchar2);
    -- Owner confirms a UPI payment, or records a Razorpay payment by hand until the webhook exists.
    procedure confirm_payment (p_order_id in number, p_reference in varchar2 default null);
    -- Owner rejects a claimed payment; the order goes back to waiting for payment.
    procedure reject_payment (p_order_id in number, p_reason in varchar2);

    -- Next kitchen step: CONFIRMED -> PREPARING -> IN_ROUTE -> DELIVERED.
    procedure advance (p_order_id in number);
    procedure set_status (p_order_id in number, p_status in varchar2, p_note in varchar2 default null);
    -- COD: delivery partner or owner marks the cash as received (FR-6.7).
    procedure cash_collected (p_order_id in number);
    -- Cancel, release stock, and open a refund when money was received (FR-6.9).
    procedure cancel_order (p_order_id in number, p_reason in varchar2);
    -- Expire unpaid orders past their time (FR-6.8). Without a kitchen context
    -- (scheduler job) it runs for every kitchen.
    procedure expire_unpaid;
    -- Close a refund with the bank / UPI reference.
    procedure complete_refund (p_refund_id in number, p_reference in varchar2);
    -- DPDP: scrub a customer's personal data, keep order amounts for accounts (FR-4.4).
    procedure forget_customer (p_customer_id in number);

    function status_label (p_status in varchar2) return varchar2 deterministic;
    function next_status (p_status in varchar2) return varchar2 deterministic;
    function next_action_label (p_status in varchar2) return varchar2 deterministic;
    function pay_label (p_pay_status in varchar2, p_pay_mode in varchar2) return varchar2 deterministic;
    -- Customer-facing WhatsApp text for an order event (ORDER/CONFIRMED/PREPARING/IN_ROUTE/DELIVERED/CANCELLED/PAY_REMINDER).
    function customer_message (p_order_id in number, p_event in varchar2) return varchar2;
    -- Click-to-chat link to the customer with that text prefilled (works before the API is connected).
    function wa_chat_url (p_order_id in number, p_event in varchar2) return varchar2;
    -- Order number shown to people: "#7 . 09 Dec".
    function display_no (p_order_no in varchar2) return varchar2 deterministic;
end ka_order;
/

create or replace package body ka_order as

    g_actor     varchar2(255);   -- who to record in the status log (null = APEX user)
    c_pending   constant varchar2(100) := ',PENDING_PAYMENT,PAYMENT_TO_VERIFY,';
    c_confirmed constant varchar2(100) := ',CONFIRMED,PREPARING,IN_ROUTE,DELIVERED,';

    function is_pending (p_status in varchar2) return boolean is
    begin
        return instr(c_pending, ',' || p_status || ',') > 0;
    end is_pending;

    function is_confirmed (p_status in varchar2) return boolean is
    begin
        return instr(c_confirmed, ',' || p_status || ',') > 0;
    end is_confirmed;

    procedure fail (p_message in varchar2) is
    begin
        raise_application_error(-20300, p_message);
    end fail;

    function rupee return varchar2 is
    begin
        return unistr('\20B9');
    end rupee;

    function amt (p_amount in number) return varchar2 is
    begin
        return rupee || case when p_amount = trunc(p_amount) then to_char(p_amount, 'fm999999990')
                             else to_char(p_amount, 'fm999999990.00') end;
    end amt;

    function norm_phone (p_phone in varchar2) return varchar2 is
        l varchar2(30) := regexp_replace(p_phone, '[^0-9]', '');
    begin
        if length(l) = 12 and substr(l, 1, 2) = '91' then
            l := substr(l, 3);
        elsif length(l) = 11 and substr(l, 1, 1) = '0' then
            l := substr(l, 2);
        end if;
        return l;
    end norm_phone;

    function lock_order (p_order_id in number) return ka_v_orders%rowtype is
        l ka_v_orders%rowtype;
    begin
        select * into l from ka_v_orders where order_id = p_order_id for update;
        return l;
    exception
        when no_data_found then
            fail('Order not found.');
    end lock_order;

    function display_no (p_order_no in varchar2) return varchar2 deterministic is
    begin
        -- order_no is YYMMDD-NNN
        return '#' || to_number(substr(p_order_no, 8)) || ' ' || unistr('\00B7') || ' '
            || to_char(to_date(substr(p_order_no, 1, 6), 'YYMMDD'), 'fmDD Mon');
    exception
        when others then
            return '#' || p_order_no;
    end display_no;

    function status_label (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'PENDING_PAYMENT'   then 'Awaiting payment'
                   when 'PAYMENT_TO_VERIFY' then 'Payment to verify'
                   when 'CONFIRMED'         then 'Confirmed'
                   when 'PREPARING'         then 'Preparing'
                   when 'IN_ROUTE'          then 'Out for delivery'
                   when 'DELIVERED'         then 'Delivered'
                   when 'CANCELLED'         then 'Cancelled'
                   when 'EXPIRED'           then 'Expired'
                   else initcap(p_status) end;
    end status_label;

    function next_status (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'CONFIRMED' then 'PREPARING'
                   when 'PREPARING' then 'IN_ROUTE'
                   when 'IN_ROUTE'  then 'DELIVERED' end;
    end next_status;

    function next_action_label (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'CONFIRMED' then 'Start preparing'
                   when 'PREPARING' then 'Out for delivery'
                   when 'IN_ROUTE'  then 'Mark delivered' end;
    end next_action_label;

    function pay_label (p_pay_status in varchar2, p_pay_mode in varchar2) return varchar2 deterministic is
    begin
        return case p_pay_status
                   when 'PENDING'       then case p_pay_mode when 'RZP' then 'Online - unpaid' else 'UPI - unpaid' end
                   when 'TO_VERIFY'     then 'UPI - to verify'
                   when 'PAID'          then case p_pay_mode when 'RZP' then 'Paid online' else 'Paid by UPI' end
                   when 'COD_DUE'       then 'Cash on delivery'
                   when 'COD_COLLECTED' then 'Cash collected'
                   when 'REFUNDED'      then 'Refunded'
                   when 'FAILED'        then 'Payment failed'
                   else p_pay_status end;
    end pay_label;

    -- ------------------------------------------------------------------ log

    procedure set_actor (p_name in varchar2) is
    begin
        g_actor := p_name;
    end set_actor;

    procedure log_status (p_order_id in number, p_status in varchar2, p_note in varchar2 default null) is
    begin
        insert into ka_v_order_status_log (order_id, status, note, changed_by, changed_on)
        values (p_order_id, p_status, substr(p_note, 1, 200), coalesce(g_actor, ka_ctx.user_name), ka_ctx.now);
    end log_status;

    -- Queue the customer update for the WhatsApp sender (Phase 2). Only queued once
    -- the kitchen's number is connected, so nothing stale is sent later (FR-7.3).
    procedure notify (p_order_id in number, p_event in varchar2) is
        l_connected number;
        l_customer  number;
    begin
        select count(*) into l_connected from ka_v_kitchen_wa_config where status = 'CONNECTED';
        if l_connected = 0 then
            return;
        end if;
        select customer_id into l_customer from ka_v_orders where order_id = p_order_id;
        insert into ka_v_wa_messages (customer_id, direction, msg_type, body, status)
        values (l_customer, 'OUT', substr('ORDER_' || p_event, 1, 20), customer_message(p_order_id, p_event), 'QUEUED');
    end notify;

    -- Recompute the customer's lifetime figures from their orders (FR-4.3).
    procedure refresh_customer (p_customer_id in number) is
    begin
        update ka_v_customers c
           set (total_orders, total_spend, first_order_date, last_order_date) =
               (select count(*), nvl(sum(o.total), 0), min(o.menu_date), max(o.menu_date)
                  from ka_v_orders o
                 where o.customer_id = c.customer_id
                   and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED'))
         where c.customer_id = p_customer_id;
    end refresh_customer;

    -- ------------------------------------------------------------------ stock
    -- Move this order's quantities between buckets: p_from/p_to in ('NONE','RESERVED','SOLD').
    procedure move_stock (p_order_id in number, p_from in varchar2, p_to in varchar2) is
    begin
        for r in (select daily_menu_id, sum(qty) qty
                    from ka_v_order_items
                   where order_id = p_order_id and daily_menu_id is not null
                   group by daily_menu_id) loop
            update ka_v_daily_menu
               set reserved_qty = greatest(reserved_qty - case when p_from = 'RESERVED' then r.qty else 0 end
                                                        + case when p_to   = 'RESERVED' then r.qty else 0 end, 0),
                   sold_qty     = greatest(sold_qty     - case when p_from = 'SOLD' then r.qty else 0 end
                                                        + case when p_to   = 'SOLD' then r.qty else 0 end, 0)
             where daily_menu_id = r.daily_menu_id;
        end loop;
    end move_stock;

    -- ------------------------------------------------------------------ customers
    function find_customer (p_phone in varchar2) return number is
        l_id    number;
        l_phone varchar2(30) := norm_phone(p_phone);
    begin
        select customer_id into l_id
          from ka_v_customers
         where wa_phone = l_phone and deleted_on is null;
        return l_id;
    exception
        when no_data_found then
            return null;
    end find_customer;

    function upsert_customer (p_phone in varchar2, p_name in varchar2) return number is
        l_phone varchar2(30) := norm_phone(p_phone);
        l_id    number;
    begin
        if not regexp_like(l_phone, '^[6-9][0-9]{9}$') then
            fail('Enter a valid 10-digit mobile number.');
        end if;
        l_id := find_customer(l_phone);
        if l_id is null then
            insert into ka_v_customers (wa_phone, name, opt_in, opt_in_on)
            values (l_phone, trim(p_name), 'Y', ka_ctx.now)
            returning customer_id into l_id;
        elsif trim(p_name) is not null then
            update ka_v_customers set name = trim(p_name) where customer_id = l_id;
        end if;
        return l_id;
    end upsert_customer;

    function save_address (p_customer_id in number, p_building_id in number,
                           p_flat_no in varchar2, p_landmark in varchar2 default null) return number is
        l_id   number;
        l_flat varchar2(20) := upper(trim(p_flat_no));
        l_ok   number;
    begin
        if l_flat is null then
            fail('Enter the flat number.');
        end if;
        select count(*) into l_ok from ka_v_buildings where building_id = p_building_id and active = 'Y';
        if l_ok = 0 then
            fail('Choose a building you deliver to.');
        end if;
        begin
            select address_id into l_id
              from ka_v_customer_addresses
             where customer_id = p_customer_id and building_id = p_building_id and upper(flat_no) = l_flat
             fetch first 1 row only;
            update ka_v_customer_addresses
               set landmark = coalesce(trim(p_landmark), landmark)
             where address_id = l_id;
        exception
            when no_data_found then
                insert into ka_v_customer_addresses (customer_id, building_id, flat_no, landmark, is_default)
                values (p_customer_id, p_building_id, l_flat, trim(p_landmark), 'N')
                returning address_id into l_id;
        end;
        update ka_v_customer_addresses
           set is_default = case when address_id = l_id then 'Y' else 'N' end
         where customer_id = p_customer_id;
        return l_id;
    end save_address;

    -- ------------------------------------------------------------------ ordering
    function next_order_no (p_menu_date in date) return varchar2 is
        l_kid  number;
        l_max  varchar2(20);
        l_pref varchar2(7) := to_char(p_menu_date, 'YYMMDD') || '-';
    begin
        -- serialise numbering per kitchen
        select kitchen_id into l_kid from ka_v_kitchen for update;
        select max(order_no) into l_max from ka_v_orders where order_no like l_pref || '%';
        return l_pref || lpad(nvl(to_number(substr(l_max, 8)), 0) + 1, 3, '0');
    end next_order_no;

    -- Unique paise so a bank credit identifies one order (FR-6.3 / FR-6.5).
    function unique_upi_amount (p_total in number) return number is
        l_start pls_integer := trunc(dbms_random.value(1, 99));
        l_try   number;
        l_used  number;
    begin
        for i in 0 .. 98 loop
            l_try := trunc(p_total) + mod(l_start + i - 1, 99) / 100 + 0.01;
            select count(*) into l_used
              from ka_v_payments
             where unique_amount = l_try and status in ('INITIATED', 'TO_VERIFY');
            if l_used = 0 then
                return l_try;
            end if;
        end loop;
        return p_total;
    end unique_upi_amount;

    -- ------------------------------------------------------------------ coupons
    function find_coupon (p_code in varchar2) return ka_v_coupons%rowtype is
        l ka_v_coupons%rowtype;
    begin
        select * into l from ka_v_coupons where code = upper(trim(p_code));
        return l;
    exception
        when no_data_found then
            fail('Coupon ' || upper(trim(p_code)) || ' does not exist.');
    end find_coupon;

    function coupon_discount_x (p_code in varchar2, p_customer_id in number, p_subtotal in number,
                                p_exclude_order in number) return number is
        l      ka_v_coupons%rowtype := find_coupon(p_code);
        l_used number;
        l_prev number;
        l_disc number;
    begin
        if l.active = 'N' or ka_ctx.today not between l.valid_from and l.valid_to then
            fail('Coupon ' || l.code || ' is not valid today.');
        end if;
        if p_subtotal < nvl(l.min_order, 0) then
            fail('Coupon ' || l.code || ' needs a minimum order of ' || amt(l.min_order) || '.');
        end if;
        -- live usage only: cancelled / expired orders give the coupon back
        select count(*) into l_used
          from ka_v_coupon_usage u join ka_v_orders o on o.order_id = u.order_id
         where u.coupon_id = l.coupon_id and o.status not in ('CANCELLED', 'EXPIRED');
        if l.limit_total is not null and l_used >= l.limit_total then
            fail('Coupon ' || l.code || ' has been fully used.');
        end if;
        if p_customer_id is not null then
            select count(*) into l_used
              from ka_v_coupon_usage u join ka_v_orders o on o.order_id = u.order_id
             where u.coupon_id = l.coupon_id and u.customer_id = p_customer_id
               and o.status not in ('CANCELLED', 'EXPIRED');
            if l.limit_per_customer is not null and l_used >= l.limit_per_customer then
                fail('This customer has already used coupon ' || l.code || '.');
            end if;
            if l.coupon_type = 'FIRST_ORDER' then
                select count(*) into l_prev from ka_v_orders
                 where customer_id = p_customer_id and status not in ('CANCELLED', 'EXPIRED')
                   and order_id <> nvl(p_exclude_order, -1);
                if l_prev > 0 then
                    fail('Coupon ' || l.code || ' is only for a customer''s first order.');
                end if;
            end if;
        end if;
        -- FLAT and FIRST_ORDER take an amount off; PERCENT takes a share, capped by max_discount
        l_disc := case l.coupon_type
                      when 'PERCENT' then round(p_subtotal * l.value / 100, 2)
                      else l.value end;
        if l.max_discount is not null then
            l_disc := least(l_disc, l.max_discount);
        end if;
        return least(l_disc, p_subtotal);
    end coupon_discount_x;

    function coupon_discount (p_code in varchar2, p_customer_id in number, p_subtotal in number) return number is
    begin
        return coupon_discount_x(p_code, p_customer_id, p_subtotal, null);
    end coupon_discount;

    function new_token return varchar2 is
    begin
        return lower(rawtohex(sys_guid()) || dbms_random.string('X', 8));
    end new_token;

    function place_order (p_customer_id        in number,
                          p_address_id         in number,
                          p_menu_date          in date,
                          p_slot_id            in number,
                          p_items              in clob,
                          p_pay_mode           in varchar2,
                          p_notes              in varchar2 default null,
                          p_source_link_id     in number   default null,
                          p_allow_after_cutoff in varchar2 default 'N',
                          p_coupon_code        in varchar2 default null) return number is
        l_date      date := trunc(p_menu_date);
        l_order_id  number;
        l_cfg       ka_v_kitchen_pay_config%rowtype;
        l_building  number;
        l_soc       ka_v_societies%rowtype;
        l_bcharge   number;
        l_items_tot number := 0;
        l_pack_tot  number := 0;
        l_delivery  number := 0;
        l_fee       number := 0;
        l_total     number;
        l_lines     pls_integer := 0;
        l_status    varchar2(20);
        l_pay       varchar2(14);
        l_n         number;
        l_no        varchar2(20);
        l_disc      number := 0;
        l_coupon_id number;
        l_token     varchar2(64) := new_token;
        l_upi_amt   number;
    begin
        savepoint ka_place_order;   -- a failed order leaves nothing behind
        select count(*) into l_n from ka_v_kitchen where status in ('SUSPENDED', 'CANCELLED');
        if l_n > 0 then
            fail('This kitchen is not taking orders right now.');
        end if;
        -- who and where
        select count(*) into l_n from ka_v_customers where customer_id = p_customer_id and deleted_on is null;
        if l_n = 0 then
            fail('Customer not found.');
        end if;
        begin
            select a.building_id into l_building
              from ka_v_customer_addresses a
             where a.address_id = p_address_id and a.customer_id = p_customer_id;
        exception
            when no_data_found then fail('Choose the delivery address.');
        end;
        select s.*  into l_soc
          from ka_v_buildings b join ka_v_societies s on s.society_id = b.society_id
         where b.building_id = l_building;
        select b.delivery_charge into l_bcharge from ka_v_buildings b where b.building_id = l_building;
        if l_soc.active = 'N' then
            fail('Deliveries to ' || l_soc.name || ' are paused.');
        end if;

        -- payment settings
        begin
            select * into l_cfg from ka_v_kitchen_pay_config;
        exception
            when no_data_found then fail('Set up payments first (Kitchen Setup > Payments).');
        end;
        if p_pay_mode not in ('UPI', 'RZP', 'COD')
           or (p_pay_mode = 'UPI' and l_cfg.upi_enabled = 'N')
           or (p_pay_mode = 'RZP' and l_cfg.rzp_enabled = 'N')
           or (p_pay_mode = 'COD' and l_cfg.cod_enabled = 'N') then
            fail('This payment option is switched off for your kitchen.');
        end if;
        if p_pay_mode = 'UPI' and l_cfg.upi_vpa is null then
            fail('Add your UPI ID in Payments before taking UPI orders.');
        end if;

        l_status := case when p_pay_mode = 'COD' then 'CONFIRMED' else 'PENDING_PAYMENT' end;
        l_pay    := case when p_pay_mode = 'COD' then 'COD_DUE' else 'PENDING' end;
        l_no     := next_order_no(l_date);

        insert into ka_v_orders (order_no, customer_id, address_id, building_id, menu_date, slot_id, status,
                                 pay_mode, pay_status, source_link_id, notes, placed_on, confirmed_on, expires_on)
        values (l_no, p_customer_id, p_address_id, l_building, l_date, p_slot_id, l_status,
                p_pay_mode, l_pay, p_source_link_id, substr(trim(p_notes), 1, 400), ka_ctx.now,
                case when l_status = 'CONFIRMED' then ka_ctx.now end,
                case when l_status = 'PENDING_PAYMENT' then ka_ctx.now + l_cfg.payment_expiry_min / 1440 end)
        returning order_id into l_order_id;

        -- lines: validate and take stock (rows locked to stop overselling)
        for r in (select j.dm, sum(j.qty) qty
                    from json_table(p_items, '$[*]' columns (dm number path '$.dm', qty number path '$.qty')) j
                   where j.qty > 0
                   group by j.dm) loop
            declare
                l_m    ka_v_daily_menu_live%rowtype;
                l_pack number;
            begin
                select * into l_m from ka_v_daily_menu_live where daily_menu_id = r.dm;
                if l_m.menu_date <> l_date or l_m.slot_id <> p_slot_id then
                    fail(l_m.item_name || ' is not on this menu.');
                end if;
                if l_m.manual_status = 'CLOSED' then
                    fail(l_m.item_name || ' is closed for orders.');
                end if;
                if l_m.closes_at <= ka_ctx.now and nvl(p_allow_after_cutoff, 'N') <> 'Y' then
                    fail('Orders for ' || l_m.slot_name || ' closed at ' || l_m.cutoff_time || '.');
                end if;
                if r.qty <> trunc(r.qty) or r.qty > 99 then
                    fail('Check the quantity for ' || l_m.item_name || '.');
                end if;

                update ka_v_daily_menu
                   set reserved_qty = reserved_qty + case when l_status = 'CONFIRMED' then 0 else r.qty end,
                       sold_qty     = sold_qty     + case when l_status = 'CONFIRMED' then r.qty else 0 end
                 where daily_menu_id = r.dm
                   and max_qty - sold_qty - reserved_qty >= r.qty;
                if sql%rowcount = 0 then
                    select greatest(max_qty - sold_qty - reserved_qty, 0) into l_n
                      from ka_v_daily_menu where daily_menu_id = r.dm;
                    fail(case when l_n = 0 then l_m.item_name || ' is sold out.'
                              else 'Only ' || l_n || ' ' || l_m.item_name || ' left.' end);
                end if;

                select packaging_charge into l_pack from ka_v_menu_items where item_id = l_m.item_id;
                insert into ka_v_order_items (order_id, item_id, daily_menu_id, item_name, qty, price, packaging_charge, amount)
                values (l_order_id, l_m.item_id, r.dm, l_m.item_name, r.qty, l_m.price, nvl(l_pack, 0), r.qty * l_m.price);

                l_items_tot := l_items_tot + r.qty * l_m.price;
                l_pack_tot  := l_pack_tot + r.qty * nvl(l_pack, 0);
                l_lines     := l_lines + 1;
            exception
                when no_data_found then
                    fail('A dish in this order is no longer on the menu.');
            end;
        end loop;

        if l_lines = 0 then
            fail('Add at least one dish.');
        end if;
        if l_items_tot + l_pack_tot < l_soc.min_order_value then
            fail('Minimum order for ' || l_soc.name || ' is ' || amt(l_soc.min_order_value) || '.');
        end if;
        if trim(p_coupon_code) is not null then
            l_disc      := coupon_discount_x(p_coupon_code, p_customer_id, l_items_tot + l_pack_tot, l_order_id);
            l_coupon_id := find_coupon(p_coupon_code).coupon_id;
        end if;

        l_delivery := case when l_soc.free_delivery_above is not null
                                and l_items_tot + l_pack_tot >= l_soc.free_delivery_above then 0
                           else nvl(l_bcharge, l_soc.delivery_charge) end;
        if p_pay_mode = 'RZP' and l_cfg.rzp_fee_bearer = 'CUSTOMER' then
            l_fee := round((l_items_tot + l_pack_tot + l_delivery - l_disc) * l_cfg.rzp_fee_pct / 100, 2);
        end if;
        l_total := l_items_tot + l_pack_tot + l_delivery - l_disc + l_fee;

        if p_pay_mode = 'COD' and l_cfg.cod_max is not null and l_total > l_cfg.cod_max then
            fail('Cash on delivery is allowed up to ' || amt(l_cfg.cod_max) || '. Ask the customer to pay by UPI.');
        end if;

        update ka_v_orders
           set item_total = l_items_tot, packaging_total = l_pack_tot, delivery_charge = l_delivery,
               online_fee = l_fee, total = l_total, discount = l_disc, coupon_id = l_coupon_id,
               public_token = l_token
         where order_id = l_order_id;

        if l_coupon_id is not null then
            insert into ka_v_coupon_usage (coupon_id, order_id, customer_id, discount, used_on)
            values (l_coupon_id, l_order_id, p_customer_id, l_disc, ka_ctx.now);
            update ka_v_coupons set used_count = used_count + 1 where coupon_id = l_coupon_id;
        end if;

        if p_pay_mode = 'UPI' then
            l_upi_amt := unique_upi_amount(l_total);
        end if;
        insert into ka_v_payments (order_id, pay_mode, amount, unique_amount, fee, fee_bearer, status)
        values (l_order_id, p_pay_mode, l_total,
                l_upi_amt,
                case when p_pay_mode = 'RZP' then round((l_items_tot + l_pack_tot + l_delivery - l_disc) * l_cfg.rzp_fee_pct / 100, 2) else 0 end,
                case when p_pay_mode = 'RZP' then l_cfg.rzp_fee_bearer end,
                'INITIATED');

        if p_source_link_id is not null then
            update ka_v_share_links set orders = orders + 1 where link_id = p_source_link_id;
        end if;

        log_status(l_order_id, l_status, 'Order placed (' || p_pay_mode || ')');
        if l_status = 'CONFIRMED' then
            refresh_customer(p_customer_id);
        end if;
        notify(l_order_id, case when l_status = 'CONFIRMED' then 'CONFIRMED' else 'ORDER' end);
        return l_order_id;
    exception
        when others then
            rollback to ka_place_order;
            raise;
    end place_order;

    -- ------------------------------------------------------------------ payments
    function upi_link (p_order_id in number) return varchar2 is
        l_vpa   varchar2(100);
        l_name  varchar2(100);
        l_amt   number;
        l_no    varchar2(20);
    begin
        select c.upi_vpa, coalesce(c.upi_payee_name, k.name), coalesce(p.unique_amount, o.total), o.order_no
          into l_vpa, l_name, l_amt, l_no
          from ka_v_orders o
          join ka_v_kitchen k on 1 = 1
          join ka_v_kitchen_pay_config c on c.kitchen_id = k.kitchen_id
          left join ka_v_payments p on p.order_id = o.order_id and p.pay_mode = 'UPI'
                                   and p.status in ('INITIATED', 'TO_VERIFY')
         where o.order_id = p_order_id
         fetch first 1 row only;
        if l_vpa is null then
            return null;
        end if;
        return 'upi://pay?pa=' || utl_url.escape(l_vpa, true, 'AL32UTF8')
            || '&pn=' || utl_url.escape(l_name, true, 'AL32UTF8')
            || '&am=' || to_char(l_amt, 'fm999999990.00')
            || '&cu=INR'
            || '&tn=' || utl_url.escape('Order ' || l_no, true, 'AL32UTF8')
            || '&tr=' || utl_url.escape(l_no, true, 'AL32UTF8');
    exception
        when no_data_found then
            return null;
    end upi_link;

    procedure submit_utr (p_order_id in number, p_utr in varchar2) is
        l   ka_v_orders%rowtype := lock_order(p_order_id);
        l_utr varchar2(30) := upper(regexp_replace(p_utr, '\s', ''));
    begin
        if l.status <> 'PENDING_PAYMENT' or l.pay_mode <> 'UPI' then
            fail('This order is not waiting for a UPI payment.');
        end if;
        if not regexp_like(l_utr, '^[0-9A-Z]{8,22}$') then
            fail('UTR / transaction ID looks wrong. It is usually 12 digits.');
        end if;
        update ka_v_payments set utr = l_utr, status = 'TO_VERIFY'
         where order_id = p_order_id and pay_mode = 'UPI' and status = 'INITIATED';
        update ka_v_orders set status = 'PAYMENT_TO_VERIFY', pay_status = 'TO_VERIFY', expires_on = null
         where order_id = p_order_id;
        log_status(p_order_id, 'PAYMENT_TO_VERIFY', 'UTR ' || l_utr);
    end submit_utr;

    procedure confirm_payment (p_order_id in number, p_reference in varchar2 default null) is
        l ka_v_orders%rowtype := lock_order(p_order_id);
    begin
        if not is_pending(l.status) or l.pay_mode = 'COD' then
            fail('This order has no payment waiting for confirmation.');
        end if;
        update ka_v_payments
           set status = 'SUCCESS', verified_by = ka_ctx.user_name, verified_on = ka_ctx.now,
               utr = case when pay_mode = 'UPI' then coalesce(utr, upper(trim(p_reference))) else utr end,
               rzp_payment_id = case when pay_mode = 'RZP' then coalesce(rzp_payment_id, trim(p_reference)) else rzp_payment_id end
         where order_id = p_order_id and status in ('INITIATED', 'TO_VERIFY');
        move_stock(p_order_id, 'RESERVED', 'SOLD');
        update ka_v_orders
           set status = 'CONFIRMED', pay_status = 'PAID', confirmed_on = ka_ctx.now, expires_on = null
         where order_id = p_order_id;
        log_status(p_order_id, 'CONFIRMED', 'Payment confirmed' || case when p_reference is not null then ' (' || p_reference || ')' end);
        refresh_customer(l.customer_id);
        notify(p_order_id, 'CONFIRMED');
    end confirm_payment;

    procedure reject_payment (p_order_id in number, p_reason in varchar2) is
        l     ka_v_orders%rowtype := lock_order(p_order_id);
        l_exp number;
        l_amt number;
    begin
        if l.status <> 'PAYMENT_TO_VERIFY' then
            fail('There is no claimed payment to reject.');
        end if;
        select payment_expiry_min into l_exp from ka_v_kitchen_pay_config;
        update ka_v_payments set status = 'FAILED', verified_by = ka_ctx.user_name, verified_on = ka_ctx.now
         where order_id = p_order_id and status = 'TO_VERIFY';
        -- fresh attempt with a new unique amount
        l_amt := unique_upi_amount(l.total);
        insert into ka_v_payments (order_id, pay_mode, amount, unique_amount, status)
        values (p_order_id, 'UPI', l.total, l_amt, 'INITIATED');
        update ka_v_orders set status = 'PENDING_PAYMENT', pay_status = 'PENDING', expires_on = ka_ctx.now + l_exp / 1440
         where order_id = p_order_id;
        log_status(p_order_id, 'PENDING_PAYMENT', 'Payment not received: ' || p_reason);
        notify(p_order_id, 'PAY_REMINDER');
    end reject_payment;

    -- ------------------------------------------------------------------ kitchen flow
    procedure set_status (p_order_id in number, p_status in varchar2, p_note in varchar2 default null) is
        l ka_v_orders%rowtype := lock_order(p_order_id);
    begin
        if p_status = 'CANCELLED' then
            cancel_order(p_order_id, nvl(p_note, 'Cancelled by kitchen'));
            return;
        end if;
        if p_status not in ('PREPARING', 'IN_ROUTE', 'DELIVERED') or not is_confirmed(l.status) or l.status = 'DELIVERED' then
            fail('Cannot move an order that is ' || lower(status_label(l.status)) || ' to ' || lower(status_label(p_status)) || '.');
        end if;
        update ka_v_orders
           set status = p_status,
               delivered_on = case when p_status = 'DELIVERED' then ka_ctx.now else delivered_on end
         where order_id = p_order_id;
        log_status(p_order_id, p_status, p_note);
        notify(p_order_id, p_status);
    end set_status;

    procedure advance (p_order_id in number) is
        l_status varchar2(20);
    begin
        select status into l_status from ka_v_orders where order_id = p_order_id;
        if next_status(l_status) is null then
            fail(case when is_pending(l_status) then 'Confirm the payment first.'
                      else 'This order is already ' || lower(status_label(l_status)) || '.' end);
        end if;
        set_status(p_order_id, next_status(l_status));
    exception
        when no_data_found then
            fail('Order not found.');
    end advance;

    procedure cash_collected (p_order_id in number) is
        l ka_v_orders%rowtype := lock_order(p_order_id);
    begin
        if l.pay_status <> 'COD_DUE' then
            fail('This order has no cash to collect.');
        end if;
        update ka_v_payments set status = 'SUCCESS', verified_by = coalesce(g_actor, ka_ctx.user_name), verified_on = ka_ctx.now
         where order_id = p_order_id and pay_mode = 'COD' and status = 'INITIATED';
        update ka_v_orders set pay_status = 'COD_COLLECTED' where order_id = p_order_id;
        log_status(p_order_id, l.status, 'Cash collected');
    end cash_collected;

    procedure cancel_order (p_order_id in number, p_reason in varchar2) is
        l       ka_v_orders%rowtype := lock_order(p_order_id);
        l_pay   ka_v_payments%rowtype;
    begin
        if l.status in ('DELIVERED', 'CANCELLED', 'EXPIRED') then
            fail('A ' || lower(status_label(l.status)) || ' order cannot be cancelled.');
        end if;
        if trim(p_reason) is null then
            fail('Give a reason for cancelling.');
        end if;
        move_stock(p_order_id, case when is_pending(l.status) then 'RESERVED' else 'SOLD' end, 'NONE');

        -- money received -> refund to do
        if l.pay_status in ('PAID', 'COD_COLLECTED') then
            select * into l_pay from ka_v_payments
             where order_id = p_order_id and status = 'SUCCESS'
             order by payment_id desc fetch first 1 row only;
            insert into ka_v_refunds (order_id, payment_id, amount, reason, status)
            values (p_order_id, l_pay.payment_id, l_pay.amount, substr(p_reason, 1, 200), 'PENDING');
        else
            update ka_v_payments set status = 'FAILED'
             where order_id = p_order_id and status in ('INITIATED', 'TO_VERIFY');
            update ka_v_orders set pay_status = case when pay_status in ('PENDING', 'TO_VERIFY', 'COD_DUE') then 'FAILED' else pay_status end
             where order_id = p_order_id;
        end if;

        if l.coupon_id is not null then
            update ka_v_coupons set used_count = greatest(used_count - 1, 0) where coupon_id = l.coupon_id;
        end if;
        update ka_v_orders
           set status = 'CANCELLED', cancelled_on = ka_ctx.now, cancel_reason = substr(p_reason, 1, 200), expires_on = null
         where order_id = p_order_id;
        log_status(p_order_id, 'CANCELLED', p_reason);
        refresh_customer(l.customer_id);
        notify(p_order_id, 'CANCELLED');
    end cancel_order;

    procedure expire_kitchen is
        l_due number;
    begin
        -- cheap check first: page renders call this, and a FOR UPDATE cursor would
        -- otherwise hold a table lock for the rest of the request
        select count(*) into l_due from ka_v_orders
         where status = 'PENDING_PAYMENT' and expires_on <= ka_ctx.now and rownum = 1;
        if l_due = 0 then
            return;
        end if;
        for r in (select order_id, coupon_id from ka_v_orders
                   where status = 'PENDING_PAYMENT' and expires_on <= ka_ctx.now
                   for update skip locked) loop
            move_stock(r.order_id, 'RESERVED', 'NONE');
            if r.coupon_id is not null then
                update ka_v_coupons set used_count = greatest(used_count - 1, 0) where coupon_id = r.coupon_id;
            end if;
            update ka_v_payments set status = 'FAILED' where order_id = r.order_id and status = 'INITIATED';
            update ka_v_orders set status = 'EXPIRED', pay_status = 'FAILED', expires_on = null where order_id = r.order_id;
            log_status(r.order_id, 'EXPIRED', 'Not paid in time - stock released');
        end loop;
    end expire_kitchen;

    procedure expire_unpaid is
    begin
        if ka_ctx.kitchen_id is not null then
            expire_kitchen;
            return;
        end if;
        if sys_context('APEX$SESSION', 'APP_SESSION') is not null then
            return;   -- APEX session without a kitchen (platform admin): nothing to do
        end if;
        -- scheduler job: every kitchen that has overdue orders
        for k in (select distinct kitchen_id from ka_orders
                   where status = 'PENDING_PAYMENT' and expires_on <= ka_ctx.now) loop
            ka_ctx.set_kitchen(k.kitchen_id);
            begin
                expire_kitchen;
                commit;
            exception
                when others then
                    rollback;
            end;
        end loop;
        ka_ctx.clear;
    exception
        when others then
            ka_ctx.clear;
            raise;
    end expire_unpaid;

    procedure complete_refund (p_refund_id in number, p_reference in varchar2) is
        l_order  number;
        l_pay    number;
        l_status varchar2(10);
    begin
        select order_id, payment_id, status into l_order, l_pay, l_status
          from ka_v_refunds where refund_id = p_refund_id for update;
        if l_status <> 'PENDING' then
            fail('This refund is already closed.');
        end if;
        update ka_v_refunds set status = 'DONE', reference = substr(trim(p_reference), 1, 60) where refund_id = p_refund_id;
        update ka_v_payments set status = 'REFUNDED' where payment_id = l_pay;
        update ka_v_orders set pay_status = 'REFUNDED' where order_id = l_order;
        log_status(l_order, 'CANCELLED', 'Refund done' || case when p_reference is not null then ' (' || p_reference || ')' end);
    exception
        when no_data_found then
            fail('Refund not found.');
    end complete_refund;

    procedure forget_customer (p_customer_id in number) is
    begin
        update ka_v_customers
           set name = 'Deleted customer', wa_phone = 'DEL' || customer_id, wa_profile_name = null,
               notes = null, opt_in = 'N', deleted_on = ka_ctx.now
         where customer_id = p_customer_id and deleted_on is null;
        if sql%rowcount = 0 then
            fail('Customer not found or already deleted.');
        end if;
        update ka_v_orders set address_id = null, notes = null where customer_id = p_customer_id;
        delete from ka_v_customer_addresses where customer_id = p_customer_id;
        update ka_v_wa_messages set body = null where customer_id = p_customer_id;
        insert into ka_audit_log (kitchen_id, user_name, on_date, entity, entity_id, action, details)
        values (ka_ctx.kitchen_id, ka_ctx.user_name, ka_ctx.now, 'CUSTOMER', p_customer_id, 'FORGET', 'Personal data deleted on request');
    end forget_customer;

    -- ------------------------------------------------------------------ messages
    function customer_message (p_order_id in number, p_event in varchar2) return varchar2 is
        l      ka_v_orders%rowtype;
        l_k    ka_v_kitchen%rowtype;
        l_name varchar2(120);
        l_slot ka_v_slots%rowtype;
        l_upi  varchar2(100);
        l_due  number;
        l_txt  varchar2(4000);
        nl     constant varchar2(1) := chr(10);
        l_items varchar2(2000);

        function hhmi (p in varchar2) return varchar2 is
        begin
            return ltrim(to_char(to_date(p, 'HH24:MI'), 'HH:MI AM'), '0');
        end;
    begin
        select * into l from ka_v_orders where order_id = p_order_id;
        select * into l_k from ka_v_kitchen;
        select * into l_slot from ka_v_slots where slot_id = l.slot_id;
        select regexp_substr(nvl(name, 'there'), '^\S+') into l_name from ka_v_customers where customer_id = l.customer_id;
        select listagg(qty || ' x ' || item_name, nl) within group (order by order_item_id)
          into l_items from ka_v_order_items where order_id = p_order_id;

        l_txt := 'Hi ' || l_name || '! ';
        case
            when p_event in ('ORDER', 'PAY_REMINDER') then
                select c.upi_vpa into l_upi from ka_v_kitchen_pay_config c;
                select coalesce(max(unique_amount), l.total) into l_due
                  from ka_v_payments where order_id = p_order_id and status = 'INITIATED';
                l_txt := l_txt || case when p_event = 'ORDER' then 'Thanks for your order ' else 'We could not find your payment for order ' end
                      || '*' || display_no(l.order_no) || '* from ' || l_k.name || '.' || nl || nl
                      || l_items || nl || 'Total: *' || amt(l.total) || '*' || nl || nl;
                if l.pay_mode = 'UPI' then
                    l_txt := l_txt || 'Please pay *' || rupee || to_char(l_due, 'fm999999990.00') || '* (exact amount) to UPI ID *'
                          || l_upi || '* and reply with the UTR / transaction ID.';
                else
                    l_txt := l_txt || 'We will send you a payment link shortly.';
                end if;
            when p_event = 'CONFIRMED' then
                l_txt := l_txt || 'Your order *' || display_no(l.order_no) || '* is confirmed.' || nl || nl
                      || l_items || nl || 'Total: *' || amt(l.total) || '*'
                      || case when l.pay_status = 'COD_DUE' then ' (cash on delivery)' end || nl || nl
                      || 'Delivery: ' || to_char(l.menu_date, 'fmDy DD Mon') || ', '
                      || hhmi(l_slot.delivery_from) || ' - ' || hhmi(l_slot.delivery_to) || '.';
            when p_event = 'PREPARING' then
                l_txt := l_txt || 'Your order *' || display_no(l.order_no) || '* is being prepared.';
            when p_event = 'IN_ROUTE' then
                l_txt := l_txt || 'Your order *' || display_no(l.order_no) || '* is out for delivery'
                      || case when l.pay_status = 'COD_DUE' then '. Please keep *' || amt(l.total) || '* cash ready' end || '.';
            when p_event = 'DELIVERED' then
                l_txt := l_txt || 'Your order *' || display_no(l.order_no) || '* has been delivered. Enjoy your meal!'
                      || case when l.public_token is not null
                              then nl || nl || 'How was it? Rate your meal in one tap: '
                                   || ka_link.public_url('my-order', 'P65_T', l.public_token) end;
            when p_event = 'CANCELLED' then
                l_txt := l_txt || 'Your order *' || display_no(l.order_no) || '* has been cancelled'
                      || case when l.cancel_reason is not null then ' (' || l.cancel_reason || ')' end || '.'
                      || case when l.pay_status in ('PAID', 'COD_COLLECTED') then ' Your refund of ' || amt(l.total) || ' is on its way.' end;
            else
                l_txt := l_txt || 'Update on your order *' || display_no(l.order_no) || '*: ' || status_label(l.status) || '.';
        end case;
        return l_txt || nl || nl || '- ' || l_k.name;
    end customer_message;

    function wa_chat_url (p_order_id in number, p_event in varchar2) return varchar2 is
        l_phone varchar2(15);
    begin
        select c.wa_phone into l_phone
          from ka_v_orders o join ka_v_customers c on c.customer_id = o.customer_id
         where o.order_id = p_order_id and c.deleted_on is null;
        return 'https://wa.me/91' || l_phone || '?text='
            || utl_url.escape(customer_message(p_order_id, p_event), true, 'AL32UTF8');
    exception
        when no_data_found then
            return null;
    end wa_chat_url;
end ka_order;
/

-- -----------------------------------------------------------------------------
-- Read models for the order screens.
-- -----------------------------------------------------------------------------
create or replace view ka_v_order_list as
select o.order_id,
       o.kitchen_id,
       o.order_no,
       ka_order.display_no(o.order_no)                     as display_no,
       o.menu_date,
       o.slot_id,
       s.name                                              as slot_name,
       s.sort_order                                        as slot_sort,
       o.status,
       ka_order.status_label(o.status)                     as status_label,
       o.pay_mode,
       o.pay_status,
       ka_order.pay_label(o.pay_status, o.pay_mode)        as pay_label,
       o.item_total, o.packaging_total, o.delivery_charge, o.discount, o.online_fee, o.total,
       o.customer_id,
       c.name                                              as customer_name,
       c.wa_phone,
       o.building_id,
       b.name                                              as building_name,
       so.society_id,
       so.name                                             as society_name,
       a.flat_no,
       a.landmark,
       o.notes,
       o.placed_on,
       o.confirmed_on,
       o.delivered_on,
       o.cancelled_on,
       o.cancel_reason,
       o.expires_on,
       o.source_link_id,
       o.coupon_id,
       o.partner_id,
       dp.name                                             as partner_name,
       o.public_token,
       (select listagg(oi.qty || ' x ' || oi.item_name, ', ') within group (order by oi.order_item_id)
          from ka_v_order_items oi where oi.order_id = o.order_id)              as items_text,
       (select sum(oi.qty) from ka_v_order_items oi where oi.order_id = o.order_id) as item_count
from ka_v_orders o
join ka_v_customers c  on c.customer_id = o.customer_id
join ka_v_slots s      on s.slot_id = o.slot_id
left join ka_v_customer_addresses a on a.address_id = o.address_id
left join ka_v_buildings b          on b.building_id = o.building_id
left join ka_v_societies so         on so.society_id = b.society_id
left join ka_v_delivery_partners dp  on dp.partner_id = o.partner_id;

-- Prep summary: portions per dish per date/slot (FR-7.4).
create or replace view ka_v_prep_summary as
select o.menu_date,
       o.slot_id,
       oi.item_id,
       oi.item_name,
       sum(case when o.status in ('CONFIRMED', 'PREPARING') then oi.qty else 0 end)        as to_cook_qty,
       sum(case when o.status in ('IN_ROUTE', 'DELIVERED') then oi.qty else 0 end)         as done_qty,
       sum(case when o.status in ('PENDING_PAYMENT', 'PAYMENT_TO_VERIFY') then oi.qty else 0 end) as unpaid_qty,
       sum(case when o.status not in ('CANCELLED', 'EXPIRED') then oi.qty else 0 end)       as total_qty
from ka_v_orders o
join ka_v_order_items oi on oi.order_id = o.order_id
group by o.menu_date, o.slot_id, oi.item_id, oi.item_name;

-- -----------------------------------------------------------------------------
-- Expire unpaid orders every 5 minutes (FR-6.8). Page loads of the order board
-- also expire the current kitchen's orders, so this is a safety net.
-- -----------------------------------------------------------------------------
begin
    dbms_scheduler.drop_job('KA_EXPIRE_UNPAID', force => true);
exception
    when others then null;
end;
/
begin
    dbms_scheduler.create_job(
        job_name        => 'KA_EXPIRE_UNPAID',
        job_type        => 'PLSQL_BLOCK',
        job_action      => 'begin ka_order.expire_unpaid; end;',
        start_date      => systimestamp,
        repeat_interval => 'FREQ=MINUTELY;INTERVAL=5',
        enabled         => true,
        comments        => 'Kitchen AI: expire unpaid orders and release stock');
end;
/
