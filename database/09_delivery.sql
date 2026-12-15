-- =============================================================================
-- Kitchen AI - 09 Delivery (Phase 4, M8)
--
-- KA_DELIVERY
--   FR-8.1  partners and their secure links (token, expires in 30 days)
--   FR-8.2  assign orders to a partner by building or one by one
--   FR-8.3  route sheet text, sent to the partner on WhatsApp (click-to-chat)
--   FR-8.4  partner mobile page: no login, opened from the link. Shows the
--           partner's orders, call customer, picked up, delivered, cash collected.
--
-- The partner page is a PUBLIC APEX page. open_partner() validates the token
-- against the base table, then puts the partner's kitchen into G_KITCHEN_ID so
-- every view and package call stays tenant-scoped. Each action re-validates
-- the token and checks the order belongs to that partner.
-- Requires 06_orders.sql (KA_ORDER, KA_LINK).
-- =============================================================================

create or replace package ka_delivery authid definer as
    c_link_days constant pls_integer := 30;

    -- New token valid for c_link_days; the old link stops working.
    procedure issue_link (p_partner_id in number);
    -- Partner's page URL, issuing a fresh token when missing or expired.
    function link_for (p_partner_id in number) return varchar2;

    -- FR-8.2. p_partner_id null = unassign. Delivered orders are not touched.
    procedure assign_building (p_date in date, p_slot_id in number, p_building_id in number, p_partner_id in number);
    procedure assign_order (p_order_id in number, p_partner_id in number);

    -- FR-8.3 WhatsApp route sheet for one partner (null when nothing to deliver).
    function route_text (p_partner_id in number, p_date in date, p_slot_id in number default null) return clob;

    -- Owner page: buildings and orders with partner pickers, and a card per partner.
    function assign_board (p_date in date, p_slot_id in number default null) return clob;

    -- Partner page (FR-8.4).
    function open_partner (p_token in varchar2) return number;
    function partner_page (p_token in varchar2) return clob;
    procedure partner_action (p_token in varchar2, p_order_id in number, p_action in varchar2);
end ka_delivery;
/

create or replace package body ka_delivery as

    c_open constant varchar2(60) := ',CONFIRMED,PREPARING,IN_ROUTE,';

    procedure fail (p_message in varchar2) is
    begin
        raise_application_error(-20400, p_message);
    end fail;

    function esc (p in varchar2) return varchar2 is
    begin
        return apex_escape.html(p);
    end esc;

    function money (p in number) return varchar2 is
    begin
        return unistr('\20B9') || case when p = trunc(p) then trim(to_char(p, 'fm99G99G99G990', 'NLS_NUMERIC_CHARACTERS=''.,'''))
                                       else trim(to_char(p, 'fm99G99G99G990D00', 'NLS_NUMERIC_CHARACTERS=''.,''')) end;
    end money;

    function new_token return varchar2 is
    begin
        return lower(rawtohex(sys_guid()) || dbms_random.string('X', 8));
    end new_token;

    -- ------------------------------------------------------------------ links
    procedure issue_link (p_partner_id in number) is
        l_token varchar2(64) := new_token;
    begin
        update ka_v_delivery_partners
           set access_token = l_token,
               token_expires_on = ka_ctx.now + c_link_days
         where partner_id = p_partner_id;
        if sql%rowcount = 0 then
            fail('Delivery partner not found.');
        end if;
    end issue_link;

    function link_for (p_partner_id in number) return varchar2 is
        l_token   varchar2(64);
        l_expires date;
    begin
        select access_token, token_expires_on into l_token, l_expires
          from ka_v_delivery_partners where partner_id = p_partner_id;
        if l_token is null or l_expires is null or l_expires < ka_ctx.now + 1 then
            issue_link(p_partner_id);
            select access_token into l_token from ka_v_delivery_partners where partner_id = p_partner_id;
        end if;
        return ka_link.public_url('delivery', 'P60_T', l_token);
    exception
        when no_data_found then
            fail('Delivery partner not found.');
    end link_for;

    -- ------------------------------------------------------------------ assignment
    procedure check_partner (p_partner_id in number) is
        l_active varchar2(1);
    begin
        if p_partner_id is not null then
            select active into l_active from ka_v_delivery_partners where partner_id = p_partner_id;
            if l_active <> 'Y' then
                fail('This delivery partner is inactive.');
            end if;
        end if;
    exception
        when no_data_found then
            fail('Delivery partner not found.');
    end check_partner;

    procedure assign_building (p_date in date, p_slot_id in number, p_building_id in number, p_partner_id in number) is
    begin
        check_partner(p_partner_id);
        update ka_v_orders
           set partner_id = p_partner_id
         where menu_date = trunc(p_date)
           and (p_slot_id is null or slot_id = p_slot_id)
           and building_id = p_building_id
           and instr(c_open, ',' || status || ',') > 0;
        if sql%rowcount = 0 then
            fail('No open orders in this building to assign.');
        end if;
    end assign_building;

    procedure assign_order (p_order_id in number, p_partner_id in number) is
        l_status varchar2(20);
    begin
        check_partner(p_partner_id);
        select status into l_status from ka_v_orders where order_id = p_order_id for update;
        if instr(c_open, ',' || l_status || ',') = 0 then
            fail('Only confirmed orders that are not yet delivered can be assigned.');
        end if;
        update ka_v_orders set partner_id = p_partner_id where order_id = p_order_id;
    exception
        when no_data_found then
            fail('Order not found.');
    end assign_order;

    -- ------------------------------------------------------------------ route sheet
    function route_text (p_partner_id in number, p_date in date, p_slot_id in number default null) return clob is
        l_txt  clob;
        l_name varchar2(120);
        l_bld  number := -1;
        l_soc  number := -1;
        l_cod  number := 0;
        l_n    pls_integer := 0;
        nl     constant varchar2(1) := chr(10);
        l_slot varchar2(60);
        l_url  varchar2(4000);
    begin
        select name into l_name from ka_v_delivery_partners where partner_id = p_partner_id;
        if p_slot_id is not null then
            select name into l_slot from ka_v_slots where slot_id = p_slot_id;
        end if;
        for r in (select o.*
                    from ka_v_order_list o
                   where o.partner_id = p_partner_id
                     and o.menu_date = trunc(p_date)
                     and (p_slot_id is null or o.slot_id = p_slot_id)
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE')
                   order by o.slot_sort, o.society_name, o.building_name, o.flat_no) loop
            l_n := l_n + 1;
            if l_n = 1 then
                l_txt := 'Hi ' || l_name || ', your deliveries for ' || to_char(p_date, 'fmDy DD Mon')
                      || case when l_slot is not null then ' ' || unistr('\00B7') || ' ' || l_slot end || nl;
            end if;
            if r.society_id <> l_soc then
                l_soc := r.society_id; l_bld := -1;
                l_txt := l_txt || nl || unistr('\D83D\DCCD') || ' *' || r.society_name || '*' || nl;
            end if;
            if r.building_id <> l_bld then
                l_bld := r.building_id;
                l_txt := l_txt || '_' || r.building_name || '_' || nl;
            end if;
            l_txt := l_txt || r.flat_no || ' - ' || nvl(r.customer_name, 'Customer') || ' - ' || r.wa_phone || nl
                  || '   ' || r.items_text
                  || case when r.pay_status = 'COD_DUE' then nl || '   ' || unistr('\D83D\DCB0') || ' Collect *' || money(r.total) || '*' end || nl;
            if r.pay_status = 'COD_DUE' then
                l_cod := l_cod + r.total;
            end if;
        end loop;
        if l_n = 0 then
            return null;
        end if;
        l_url := link_for(p_partner_id);
        return l_txt || nl || l_n || ' order(s)'
            || case when l_cod > 0 then ' ' || unistr('\00B7') || ' cash to collect ' || money(l_cod) end
            || nl || nl || 'Open your list, call customers and mark deliveries here:' || nl || l_url;
    exception
        when no_data_found then
            fail('Delivery partner not found.');
    end route_text;

    -- ------------------------------------------------------------------ owner board
    function partner_options (p_selected in number, p_mixed in boolean default false) return varchar2 is
        l_html varchar2(32767);
    begin
        if p_mixed then
            l_html := '<option value="MIXED" selected>Mixed</option>';
        end if;
        l_html := l_html || '<option value=""' || case when p_selected is null and not p_mixed then ' selected' end || '>Not assigned</option>';
        for p in (select partner_id, name from ka_v_delivery_partners
                   where active = 'Y' or partner_id = p_selected order by name) loop
            l_html := l_html || '<option value="' || p.partner_id || '"'
                   || case when p.partner_id = p_selected and not p_mixed then ' selected' end || '>' || esc(p.name) || '</option>';
        end loop;
        return l_html;
    end partner_options;

    function assign_board (p_date in date, p_slot_id in number default null) return clob is
        l_html     clob := '<div class="ka-assign">';
        l_partners pls_integer;
        l_n        pls_integer := 0;
    begin
        select count(*) into l_partners from ka_v_delivery_partners where active = 'Y';

        -- partner cards: what each one carries and the route-sheet button
        dbms_lob.append(l_html, '<div class="ka-assign__partners">');
        for p in (select dp.partner_id, dp.name, dp.mobile,
                         count(o.order_id) n_orders,
                         count(case when o.status = 'DELIVERED' then 1 end) n_done,
                         nvl(sum(case when o.pay_status = 'COD_DUE' then o.total end), 0) cash
                    from ka_v_delivery_partners dp
                    left join ka_v_orders o
                      on o.partner_id = dp.partner_id
                     and o.menu_date = trunc(p_date)
                     and (p_slot_id is null or o.slot_id = p_slot_id)
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   where dp.active = 'Y'
                   group by dp.partner_id, dp.name, dp.mobile
                   order by dp.name) loop
            dbms_lob.append(l_html, '<div class="ka-pcard">'
                || '<span class="ka-pcard__avatar" aria-hidden="true">' || esc(upper(substr(p.name, 1, 1))) || '</span>'
                || '<div class="ka-pcard__body"><strong>' || esc(p.name) || '</strong>'
                || '<span class="ka-muted">' || p.n_orders || ' order(s)'
                || case when p.n_done > 0 then ' ' || unistr('\00B7') || ' ' || p.n_done || ' delivered' end
                || case when p.cash > 0 then ' ' || unistr('\00B7') || ' collect ' || money(p.cash) end || '</span></div>'
                || case when p.n_orders > p.n_done then
                       '<button type="button" class="t-Button t-Button--small ka-btn-wa js-route" data-id="' || p.partner_id
                       || '"><span class="fa fa-send" aria-hidden="true"></span> Send route</button>' end
                || '</div>');
        end loop;
        if l_partners = 0 then
            dbms_lob.append(l_html, '<p class="ka-note">Add a delivery partner first (Delivery Partners page).</p>');
        end if;
        dbms_lob.append(l_html, '</div>');

        -- buildings with their orders
        for b in (select o.building_id, o.society_name, o.building_name,
                         count(*) n_orders,
                         count(case when o.status = 'DELIVERED' then 1 end) n_done,
                         count(distinct nvl(o.partner_id, -1)) n_partners,
                         max(o.partner_id) partner_id,
                         nvl(sum(case when o.pay_status = 'COD_DUE' then o.total end), 0) cash
                    from ka_v_order_list o
                   where o.menu_date = trunc(p_date)
                     and (p_slot_id is null or o.slot_id = p_slot_id)
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   group by o.building_id, o.society_name, o.building_name
                   order by o.society_name, o.building_name) loop
            l_n := l_n + 1;
            dbms_lob.append(l_html, '<details class="ka-abld"' || case when b.n_partners > 1 then ' open' end || '>'
                || '<summary class="ka-abld__head">'
                || '<span class="ka-abld__name"><strong>' || esc(b.building_name) || '</strong><span class="ka-muted">'
                || esc(b.society_name) || ' ' || unistr('\00B7') || ' ' || b.n_orders || ' order(s)'
                || case when b.n_done > 0 then ', ' || b.n_done || ' delivered' end
                || case when b.cash > 0 then ' ' || unistr('\00B7') || ' collect ' || money(b.cash) end
                || '</span></span>'
                || case when b.n_done < b.n_orders then
                       '<label class="ka-abld__pick"><span class="u-vh">Partner for ' || esc(b.building_name) || '</span>'
                       || '<select class="js-assign" data-kind="B" data-id="' || b.building_id || '">'
                       || partner_options(b.partner_id, b.n_partners > 1) || '</select></label>'
                   else '<span class="ka-pay ka-pay--paid">All delivered</span>' end
                || '</summary><div class="ka-abld__orders">');
            for o in (select * from ka_v_order_list
                       where building_id = b.building_id
                         and menu_date = trunc(p_date)
                         and (p_slot_id is null or slot_id = p_slot_id)
                         and status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                       order by flat_no, order_no) loop
                dbms_lob.append(l_html, '<div class="ka-arow">'
                    || '<span class="ka-pack__flat">' || esc(o.flat_no) || '</span>'
                    || '<span class="ka-arow__body"><strong>' || esc(nvl(o.customer_name, 'Customer')) || '</strong> '
                    || '<span class="ka-muted">' || esc(o.display_no) || ' ' || unistr('\00B7') || ' ' || esc(o.status_label) || '</span>'
                    || '<span class="ka-pack__items">' || esc(o.items_text) || '</span></span>'
                    || case when o.status = 'DELIVERED' then '<span class="ka-muted">' || esc(nvl(o.partner_name, 'Delivered')) || '</span>'
                            else '<label><span class="u-vh">Partner for ' || esc(o.display_no) || '</span>'
                                 || '<select class="js-assign" data-kind="O" data-id="' || o.order_id || '">'
                                 || partner_options(o.partner_id) || '</select></label>' end
                    || '</div>');
            end loop;
            dbms_lob.append(l_html, '</div></details>');
        end loop;
        if l_n = 0 then
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-motorcycle" aria-hidden="true"></span>'
                || '<p>No confirmed orders for this date and slot yet.</p></div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end assign_board;

    -- ------------------------------------------------------------------ partner page
    function open_partner (p_token in varchar2) return number is
        l_partner number;
        l_kitchen number;
        l_name    varchar2(120);
        l_active  varchar2(1);
        l_expires date;
        l_status  varchar2(12);
    begin
        if p_token is null or length(p_token) < 32 then
            fail('This delivery link is not valid. Ask the kitchen to send it again.');
        end if;
        select p.partner_id, p.kitchen_id, p.name, p.active, p.token_expires_on, k.status
          into l_partner, l_kitchen, l_name, l_active, l_expires, l_status
          from ka_delivery_partners p
          join ka_kitchens k on k.kitchen_id = p.kitchen_id
         where p.access_token = p_token;
        if l_active <> 'Y' or l_status in ('SUSPENDED', 'CANCELLED') then
            fail('This delivery link is switched off. Please contact the kitchen.');
        end if;
        if l_expires < ka_ctx.now then
            fail('This delivery link has expired. Ask the kitchen to send a new one.');
        end if;
        -- a signed-in kitchen user keeps their own kitchen
        if v('G_ROLE') is not null and nv('G_KITCHEN_ID') <> l_kitchen then
            fail('Sign out of Kitchen AI to open another kitchen''s delivery link.');
        end if;
        if nv('G_KITCHEN_ID') is null or nv('G_KITCHEN_ID') <> l_kitchen then
            apex_util.set_session_state('G_KITCHEN_ID', l_kitchen);
        end if;
        ka_order.set_actor('Partner: ' || l_name);
        return l_partner;
    exception
        when no_data_found then
            fail('This delivery link is not valid. Ask the kitchen to send it again.');
    end open_partner;

    function partner_page (p_token in varchar2) return clob is
        l_partner number := open_partner(p_token);
        l_name    varchar2(120);
        l_kitchen varchar2(120);
        l_kmobile varchar2(15);
        l_html    clob;
        l_todo    pls_integer := 0;
        l_done    pls_integer := 0;
        l_cash    number := 0;
        l_bld     number := -1;
        l_today   date := ka_ctx.today;
        l_btns    varchar2(4000);
    begin
        select name into l_name from ka_v_delivery_partners where partner_id = l_partner;
        select name, mobile into l_kitchen, l_kmobile from ka_v_kitchen;
        select count(case when status <> 'DELIVERED' then 1 end),
               count(case when status = 'DELIVERED' then 1 end),
               nvl(sum(case when pay_status = 'COD_DUE' then total end), 0)
          into l_todo, l_done, l_cash
          from ka_v_orders
         where partner_id = l_partner
           and (menu_date = l_today or (menu_date = l_today - 1 and status = 'IN_ROUTE'))
           and status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED');

        l_html := '<div class="ka-dp">'
            || '<header class="ka-dp__head"><div><span class="ka-dp__kitchen">' || esc(l_kitchen) || '</span>'
            || '<h1 class="ka-dp__title">Hi ' || esc(l_name) || '</h1>'
            || '<span class="ka-muted">' || to_char(l_today, 'fmDay, DD Month') || '</span></div>'
            || '<a class="ka-dp__call" href="tel:+91' || esc(l_kmobile) || '"><span class="fa fa-phone" aria-hidden="true"></span> Kitchen</a></header>'
            || '<div class="ka-dp__stats">'
            || '<div><strong>' || l_todo || '</strong><span>to deliver</span></div>'
            || '<div><strong>' || l_done || '</strong><span>delivered</span></div>'
            || '<div><strong>' || money(l_cash) || '</strong><span>cash to collect</span></div></div>';

        for r in (select o.*
                    from ka_v_order_list o
                   where o.partner_id = l_partner
                     and (o.menu_date = l_today or (o.menu_date = l_today - 1 and o.status = 'IN_ROUTE'))
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   order by case when o.status = 'DELIVERED' then 1 else 0 end, o.slot_sort,
                            o.society_name, o.building_name, o.flat_no) loop
            if r.building_id <> l_bld then
                l_bld := r.building_id;
                dbms_lob.append(l_html, '<h2 class="ka-dp__bld"><span class="fa fa-building-o" aria-hidden="true"></span> '
                    || esc(r.building_name) || ' <span class="ka-muted">' || esc(r.society_name) || '</span></h2>');
            end if;
            l_btns := case
                          when r.status in ('CONFIRMED', 'PREPARING') then
                              '<button type="button" class="ka-dp__btn js-act" data-act="PICKED" data-id="' || r.order_id || '">Picked up</button>'
                          when r.status = 'IN_ROUTE' then
                              '<button type="button" class="ka-dp__btn ka-dp__btn--go js-act" data-act="DELIVERED" data-id="' || r.order_id
                              || '"><span class="fa fa-check" aria-hidden="true"></span> Delivered</button>'
                      end
                   || case when r.pay_status = 'COD_DUE' and r.status in ('IN_ROUTE', 'DELIVERED') then
                              '<button type="button" class="ka-dp__btn ka-dp__btn--cash js-act" data-act="CASH" data-id="' || r.order_id
                              || '" data-confirm="Collected ' || money(r.total) || ' in cash?">Cash ' || money(r.total) || ' collected</button>'
                      end;
            dbms_lob.append(l_html, '<article class="ka-dp__order' || case when r.status = 'DELIVERED' then ' is-done' end || '">'
                || '<div class="ka-dp__top"><span class="ka-dp__flat">' || esc(r.flat_no) || '</span>'
                || '<div class="ka-dp__who"><strong>' || esc(nvl(r.customer_name, 'Customer')) || '</strong>'
                || '<span class="ka-muted">' || esc(r.display_no) || ' ' || unistr('\00B7') || ' ' || esc(r.slot_name) || '</span></div>'
                || case when r.pay_status = 'COD_DUE' then '<span class="ka-pay ka-pay--cod">Collect ' || money(r.total) || '</span>'
                        when r.pay_status = 'COD_COLLECTED' then '<span class="ka-pay ka-pay--paid">Cash collected</span>'
                        when r.status = 'DELIVERED' then '<span class="ka-pay ka-pay--paid">Delivered</span>'
                        else '<span class="ka-pay ka-pay--paid">Paid</span>' end
                || '</div>'
                || '<p class="ka-dp__items">' || esc(r.items_text) || '</p>'
                || case when r.landmark is not null then '<p class="ka-muted">' || esc(r.landmark) || '</p>' end
                || case when r.notes is not null then '<p class="ka-pack__note">' || esc(r.notes) || '</p>' end
                || '<div class="ka-dp__actions">'
                || '<a class="ka-dp__btn ka-dp__btn--ghost" href="tel:+91' || esc(r.wa_phone) || '"><span class="fa fa-phone" aria-hidden="true"></span> Call</a>'
                || l_btns || '</div></article>');
        end loop;
        if l_todo + l_done = 0 then
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-motorcycle" aria-hidden="true"></span>'
                || '<p>No deliveries assigned to you right now. Pull down to refresh later.</p></div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end partner_page;

    procedure partner_action (p_token in varchar2, p_order_id in number, p_action in varchar2) is
        l_partner number := open_partner(p_token);
        l_owner   number;
        l_status  varchar2(20);
    begin
        select partner_id, status into l_owner, l_status from ka_v_orders where order_id = p_order_id;
        if l_owner is null or l_owner <> l_partner then
            fail('This order is no longer assigned to you.');
        end if;
        case p_action
            when 'PICKED' then
                if l_status = 'IN_ROUTE' then
                    return;
                end if;
                ka_order.set_status(p_order_id, 'IN_ROUTE');
            when 'DELIVERED' then
                if l_status = 'DELIVERED' then
                    return;
                end if;
                if l_status <> 'IN_ROUTE' then
                    ka_order.set_status(p_order_id, 'IN_ROUTE');
                end if;
                ka_order.set_status(p_order_id, 'DELIVERED');
            when 'CASH' then
                ka_order.cash_collected(p_order_id);
            else
                fail('Unknown action.');
        end case;
    exception
        when no_data_found then
            fail('Order not found.');
    end partner_action;

end ka_delivery;
/
