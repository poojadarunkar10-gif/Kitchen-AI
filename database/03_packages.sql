-- =============================================================================
-- Kitchen AI - 03 Packages and live views
-- =============================================================================

-- -----------------------------------------------------------------------------
-- KA_AUTH : custom authentication for owners, staff and super admins.
-- Passwords: salted SHA-512, iterated (STANDARD_HASH needs no grants; DBMS_CRYPTO
-- is not granted on this schema). Lockout after 5 failures for 15 minutes.
-- -----------------------------------------------------------------------------
create or replace package ka_auth authid definer as
    -- APEX custom authentication function.
    function authenticate (p_username in varchar2, p_password in varchar2) return boolean;
    -- APEX post-authentication procedure: sets G_ application items.
    procedure post_auth;
    -- Admin / onboarding: set a password for a login.
    procedure set_password (p_login in varchar2, p_password in varchar2, p_must_change in varchar2 default 'N');
    -- Self-service for the logged-in user.
    procedure change_password (p_old_password in varchar2, p_new_password in varchar2);
    -- Random readable password for new users.
    function random_password return varchar2;
end ka_auth;
/

create or replace package body ka_auth as
    c_iterations  constant pls_integer := 400;
    c_max_failed  constant pls_integer := 5;
    c_lock_min    constant pls_integer := 15;
    c_min_length  constant pls_integer := 8;

    function hash (p_password in varchar2, p_salt in varchar2) return varchar2 is
        l_hash varchar2(128) := p_salt || p_password;
    begin
        for i in 1 .. c_iterations loop
            select rawtohex(standard_hash(l_hash || p_salt, 'SHA512')) into l_hash from dual;
        end loop;
        return l_hash;
    end hash;

    function new_salt return varchar2 is
    begin
        return dbms_random.string('x', 32);
    end new_salt;

    procedure check_strength (p_password in varchar2) is
    begin
        if p_password is null or length(p_password) < c_min_length
           or not regexp_like(p_password, '[0-9]') or not regexp_like(p_password, '[A-Za-z]') then
            raise_application_error(-20012, 'Password must be at least 8 characters and contain letters and numbers.');
        end if;
    end check_strength;

    function authenticate (p_username in varchar2, p_password in varchar2) return boolean is
        l_user ka_users%rowtype;
        l_now  date := ka_ctx.now;
    begin
        begin
            select * into l_user from ka_users where login = lower(trim(p_username)) for update;
        exception
            when no_data_found then
                -- Burn comparable time so unknown logins are not distinguishable.
                l_user.password_hash := hash(p_password, new_salt);
                return false;
        end;

        if l_user.active = 'N' or l_user.password_hash is null then
            return false;
        end if;
        if l_user.locked_until is not null and l_user.locked_until > l_now then
            return false;
        end if;
        if l_user.kitchen_id is not null then
            declare
                l_status ka_kitchens.status%type;
                l_reason ka_kitchens.suspended_reason%type;
            begin
                select status, suspended_reason into l_status, l_reason from ka_kitchens where kitchen_id = l_user.kitchen_id;
                -- a kitchen paused for non-payment: only the owner may sign in, to renew
                if l_status = 'CANCELLED'
                   or (l_status = 'SUSPENDED' and (l_user.role <> 'OWNER' or nvl(l_reason, 'ADMIN') <> 'NON_PAYMENT')) then
                    return false;
                end if;
            end;
        end if;

        if hash(p_password, l_user.password_salt) = l_user.password_hash then
            update ka_users
               set failed_attempts = 0, locked_until = null, last_login_on = l_now
             where user_id = l_user.user_id;
            return true;
        end if;

        update ka_users
           set failed_attempts = failed_attempts + 1,
               locked_until    = case when failed_attempts + 1 >= c_max_failed
                                      then l_now + c_lock_min / 1440 end
         where user_id = l_user.user_id;
        return false;
    end authenticate;

    procedure post_auth is
        l_user ka_users%rowtype;
        l_kitchen_name ka_kitchens.name%type;
        l_status       ka_kitchens.status%type;
    begin
        select * into l_user from ka_users where login = lower(v('APP_USER'));
        if l_user.kitchen_id is not null then
            select name, status into l_kitchen_name, l_status from ka_kitchens where kitchen_id = l_user.kitchen_id;
        end if;
        apex_util.set_session_state('G_KITCHEN_ID',   l_user.kitchen_id);
        apex_util.set_session_state('G_USER_ID',      l_user.user_id);
        apex_util.set_session_state('G_ROLE',         l_user.role);
        apex_util.set_session_state('G_USER_NAME',    l_user.name);
        apex_util.set_session_state('G_KITCHEN_NAME', coalesce(l_kitchen_name, 'Kitchen AI Admin'));
        apex_util.set_session_state('G_MUST_CHANGE_PWD', l_user.must_change_pwd);
        apex_util.set_session_state('G_KITCHEN_STATUS', l_status);
    end post_auth;

    procedure set_password (p_login in varchar2, p_password in varchar2, p_must_change in varchar2 default 'N') is
        l_salt varchar2(32) := new_salt;
        l_hash varchar2(128);
    begin
        check_strength(p_password);
        l_hash := hash(p_password, l_salt);
        update ka_users
           set password_salt   = l_salt,
               password_hash   = l_hash,
               must_change_pwd = p_must_change,
               failed_attempts = 0,
               locked_until    = null
         where login = lower(trim(p_login))
           -- inside a kitchen session only that kitchen's users can be reset
           and (ka_ctx.kitchen_id is null or kitchen_id = ka_ctx.kitchen_id);
        if sql%rowcount = 0 then
            raise_application_error(-20010, 'No user found for login ' || p_login);
        end if;
    end set_password;

    procedure change_password (p_old_password in varchar2, p_new_password in varchar2) is
        l_user ka_users%rowtype;
    begin
        select * into l_user from ka_users where login = lower(v('APP_USER'));
        if hash(p_old_password, l_user.password_salt) <> l_user.password_hash then
            raise_application_error(-20011, 'Current password is not correct.');
        end if;
        set_password(l_user.login, p_new_password, 'N');
        apex_util.set_session_state('G_MUST_CHANGE_PWD', 'N');
    end change_password;

    function random_password return varchar2 is
    begin
        return 'Ka' || dbms_random.string('a', 5) || '@' || trunc(dbms_random.value(10, 99));
    end random_password;
end ka_auth;
/

-- -----------------------------------------------------------------------------
-- Live daily menu: availability, sold-out and cut-off status computed on read,
-- so "Sold out" and "Orders closed" are always correct with no job (FR-3.3).
-- -----------------------------------------------------------------------------
create or replace view ka_v_daily_menu_live as
select dm.daily_menu_id,
       dm.kitchen_id,
       dm.menu_date,
       dm.slot_id,
       s.name                                          as slot_name,
       s.sort_order                                    as slot_sort,
       s.cutoff_time,
       s.delivery_from,
       s.delivery_to,
       dm.item_id,
       i.name                                          as item_name,
       i.description                                   as item_description,
       c.name                                          as category_name,
       c.sort_order                                    as category_sort,
       i.veg_flag,
       i.photo_updated,
       dm.price,
       dm.max_qty,
       dm.sold_qty,
       dm.reserved_qty,
       greatest(dm.max_qty - dm.sold_qty - dm.reserved_qty, 0) as remaining_qty,
       dm.status                                       as manual_status,
       dm.menu_date + (to_number(substr(s.cutoff_time, 1, 2)) * 60
                     + to_number(substr(s.cutoff_time, 4, 2))) / 1440 as closes_at,
       case
           when dm.status = 'CLOSED' then 'CLOSED'
           -- kitchen closed that day or slot (party order, M13)
           when exists (select 1 from ka_v_kitchen_closures kc
                         where kc.closed_date = dm.menu_date
                           and (kc.slot_id is null or kc.slot_id = dm.slot_id)) then 'CLOSED'
           when dm.menu_date + (to_number(substr(s.cutoff_time, 1, 2)) * 60
                              + to_number(substr(s.cutoff_time, 4, 2))) / 1440 <= ka_ctx.now then 'CLOSED'
           when dm.sold_qty + dm.reserved_qty >= dm.max_qty then 'SOLD_OUT'
           else 'OPEN'
       end                                             as live_status,
       dm.sort_order
from ka_v_daily_menu dm
join ka_v_slots s
    on s.slot_id = dm.slot_id
join ka_v_menu_items i
    on i.item_id = dm.item_id
join ka_v_menu_categories c
    on c.category_id = i.category_id;

-- -----------------------------------------------------------------------------
-- KA_MENU : daily menu planning helpers (FR-3.2, FR-3.7).
-- -----------------------------------------------------------------------------
create or replace package ka_menu authid definer as
    -- Put every active menu item on a date/slot (skips items already there).
    function add_active_items (p_menu_date in date, p_slot_id in number) return number;
    -- Copy one day's menu (all slots, or one slot) to another day.
    function copy_day (p_from_date in date, p_to_date in date, p_slot_id in number default null) return number;
    -- Remove an item from a day when nothing is sold or reserved yet.
    procedure remove_item (p_daily_menu_id in number);
end ka_menu;
/

create or replace package body ka_menu as
    function add_active_items (p_menu_date in date, p_slot_id in number) return number is
    begin
        if p_menu_date < ka_ctx.today then
            raise_application_error(-20200, 'You cannot plan a menu for a past date.');
        end if;
        insert into ka_v_daily_menu (kitchen_id, menu_date, slot_id, item_id, price, max_qty, sort_order)
        select ka_ctx.kitchen_id, trunc(p_menu_date), p_slot_id, i.item_id, i.price, i.default_max_qty,
               c.sort_order * 1000 + i.sort_order
        from ka_v_menu_items i
        join ka_v_menu_categories c
            on c.category_id = i.category_id
        where i.active = 'Y'
          and c.active = 'Y'
          and not exists (select 1 from ka_v_daily_menu d
                          where d.menu_date = trunc(p_menu_date)
                            and d.slot_id = p_slot_id
                            and d.item_id = i.item_id);
        return sql%rowcount;
    end add_active_items;

    function copy_day (p_from_date in date, p_to_date in date, p_slot_id in number default null) return number is
    begin
        if p_to_date < ka_ctx.today then
            raise_application_error(-20200, 'You cannot plan a menu for a past date.');
        end if;
        insert into ka_v_daily_menu (kitchen_id, menu_date, slot_id, item_id, price, max_qty, sort_order)
        select ka_ctx.kitchen_id, trunc(p_to_date), d.slot_id, d.item_id, d.price, d.max_qty, d.sort_order
        from ka_v_daily_menu d
        join ka_v_menu_items i
            on i.item_id = d.item_id
        where d.menu_date = trunc(p_from_date)
          and (p_slot_id is null or d.slot_id = p_slot_id)
          and i.active = 'Y'
          and not exists (select 1 from ka_v_daily_menu x
                          where x.menu_date = trunc(p_to_date)
                            and x.slot_id = d.slot_id
                            and x.item_id = d.item_id);
        return sql%rowcount;
    end copy_day;

    procedure remove_item (p_daily_menu_id in number) is
    begin
        delete from ka_v_daily_menu
        where daily_menu_id = p_daily_menu_id
          and sold_qty = 0
          and reserved_qty = 0;
        if sql%rowcount = 0 then
            raise_application_error(-20201, 'This item already has orders. Close it instead of removing it.');
        end if;
    end remove_item;
end ka_menu;
/

-- -----------------------------------------------------------------------------
-- KA_SHARE : WhatsApp share posts with tracked tap-to-order links (FR-3.4..3.6).
-- Emoji and the rupee sign are built with UNISTR so this file stays ASCII.
-- -----------------------------------------------------------------------------
create or replace package ka_share authid definer as
    -- Create a tracked link and return its id.
    function create_link (p_label in varchar2, p_menu_date in date, p_slot_id in number,
                          p_post_type in varchar2 default 'MENU') return number;
    -- Kitchen's WhatsApp number in international format (91XXXXXXXXXX).
    function wa_number return varchar2;
    -- https://wa.me/... link that opens the kitchen chat with the ref code prefilled.
    function order_url (p_code in varchar2) return varchar2;
    -- Full post text (WhatsApp formatting) for a link.
    function post_text (p_link_id in number) return clob;
end ka_share;
/

create or replace package body ka_share as
    function e (p_code in varchar2) return varchar2 is
    begin
        return unistr(p_code);
    end e;

    function rupee return varchar2 is
    begin
        return unistr('\20B9');
    end rupee;

    function hhmi (p_time in varchar2) return varchar2 is
    begin
        return ltrim(to_char(to_date(p_time, 'HH24:MI'), 'HH:MI AM'), '0');
    end hhmi;

    function create_link (p_label in varchar2, p_menu_date in date, p_slot_id in number,
                          p_post_type in varchar2 default 'MENU') return number is
        l_code varchar2(12);
        l_id   number;
    begin
        loop
            l_code := dbms_random.string('X', 6);
            exit when not regexp_like(l_code, '[0O1I]');   -- avoid look-alike characters
        end loop;
        insert into ka_v_share_links (kitchen_id, code, label, menu_date, slot_id, post_type)
        values (ka_ctx.kitchen_id, l_code, p_label, trunc(p_menu_date), p_slot_id, p_post_type)
        returning link_id into l_id;
        return l_id;
    end create_link;

    function wa_number return varchar2 is
        l_num varchar2(15);
    begin
        select coalesce(w.display_number, k.mobile)
        into l_num
        from ka_v_kitchen k
        left join ka_v_kitchen_wa_config w
            on w.kitchen_id = k.kitchen_id;
        l_num := regexp_replace(l_num, '[^0-9]', '');
        return case when length(l_num) = 10 then '91' || l_num else l_num end;
    end wa_number;

    function order_url (p_code in varchar2) return varchar2 is
    begin
        return 'https://wa.me/' || wa_number || '?text='
            || utl_url.escape('Hi! I would like to order (ref: ' || p_code || ')', true, 'AL32UTF8');
    end order_url;

    function post_text (p_link_id in number) return clob is
        l_link     ka_v_share_links%rowtype;
        l_kitchen  ka_v_kitchen%rowtype;
        l_text     clob;
        l_cat      varchar2(100) := '#';
        l_slot     number := -1;
        l_items    pls_integer := 0;
        nl         constant varchar2(1) := chr(10);
    begin
        select * into l_link from ka_v_share_links where link_id = p_link_id;
        select * into l_kitchen from ka_v_kitchen;

        if l_link.post_type = 'LAST_CALL' then
            l_text := e('\23F3') || ' *Last call from ' || l_kitchen.name || '!*' || nl
                   || 'Only a few portions left for ' || to_char(l_link.menu_date, 'fmDy, DD Mon') || ':' || nl;
        else
            l_text := e('\D83C\DF71') || ' *' || l_kitchen.name || '*' || nl
                   || case when l_kitchen.tagline is not null then '_' || l_kitchen.tagline || '_' || nl end
                   || e('\D83D\DCC5') || ' Menu for *'
                   || case when l_link.menu_date = ka_ctx.today then 'today, '
                           when l_link.menu_date = ka_ctx.today + 1 then 'tomorrow, ' end
                   || to_char(l_link.menu_date, 'fmDy, DD Mon') || '*' || nl;
        end if;

        for r in (select m.slot_id, m.slot_name, m.cutoff_time, m.delivery_from, m.delivery_to,
                         m.category_name, m.item_name, m.price, m.veg_flag, m.remaining_qty, m.live_status
                  from ka_v_daily_menu_live m
                  where m.menu_date = l_link.menu_date
                    and (l_link.slot_id is null or m.slot_id = l_link.slot_id)
                    and m.live_status = 'OPEN'
                  order by m.slot_sort, m.category_sort, m.sort_order, m.item_name) loop
            if r.slot_id <> l_slot then
                l_slot := r.slot_id;
                l_cat  := '#';
                l_text := l_text || nl || e('\D83C\DF7D') || ' *' || upper(r.slot_name) || '*' || nl
                       || e('\23F0') || ' Order by ' || hhmi(r.cutoff_time) || ' | Delivery '
                       || hhmi(r.delivery_from) || ' - ' || hhmi(r.delivery_to) || nl;
            end if;
            if r.category_name <> l_cat then
                l_cat  := r.category_name;
                l_text := l_text || '_' || r.category_name || '_' || nl;
            end if;
            l_text := l_text
                   || case r.veg_flag when 'VEG' then e('\D83D\DFE2') when 'EGG' then e('\D83D\DFE1') else e('\D83D\DD34') end
                   || ' ' || r.item_name || ' - ' || rupee || to_char(r.price, 'fm99990')
                   || case when l_link.post_type = 'LAST_CALL' or r.remaining_qty <= 5
                           then ' _(only ' || r.remaining_qty || ' left)_' end
                   || nl;
            l_items := l_items + 1;
        end loop;

        if l_items = 0 then
            l_text := l_text || nl || '_Menu coming soon._' || nl;
        end if;

        l_text := l_text || nl || e('\D83D\DC49') || ' *Tap to order:* ' || order_url(l_link.code) || nl;
        if l_kitchen.fssai_no is not null then
            l_text := l_text || nl || 'FSSAI Lic. No. ' || l_kitchen.fssai_no;
        end if;
        return l_text;
    end post_text;
end ka_share;
/
