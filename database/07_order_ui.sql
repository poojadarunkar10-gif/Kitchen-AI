-- =============================================================================
-- Kitchen AI - 07 Order screens: HTML fragments + application error handler
-- Every value is escaped here; CSS lives in kitchen-ai.css (ka-board, ka-ocard,
-- ka-picker, ka-order, ka-timeline, ka-prep, ka-pack).
-- =============================================================================

-- APEX error handling function: business errors (ORA-20000..20999) are shown as
-- plain sentences; anything else keeps APEX's default, logged with a reference.
create or replace function ka_error_handler (p_error in apex_error.t_error)
return apex_error.t_error_result
authid definer
is
    l_result apex_error.t_error_result;
begin
    l_result := apex_error.init_error_result(p_error => p_error);
    if p_error.ora_sqlcode between -20999 and -20000 then
        l_result.message := nvl(regexp_replace(regexp_substr(p_error.ora_sqlerrm, 'ORA-20[0-9]{3}: [^' || chr(10) || ']+'),
                                               '^ORA-20[0-9]{3}: '), l_result.message);
        l_result.additional_info := null;
    elsif p_error.ora_sqlcode in (-1, -2290, -2291, -2292) then
        -- constraint violations: friendly text from the constraint name
        l_result.message := apex_error.get_first_ora_error_text(p_error => p_error);
    end if;
    return l_result;
end ka_error_handler;
/

create or replace package ka_order_ui authid definer as
    -- Kanban board (FR-7.1). p_pay: ALL / UNPAID / TO_VERIFY / COD_DUE / PAID
    function board (p_date in date, p_slot_id in number, p_building_id in number default null,
                    p_pay in varchar2 default 'ALL') return clob;
    -- Dish picker with +/- steppers for staff order entry.
    function menu_picker (p_date in date, p_slot_id in number) return clob;
    -- Order detail card (customer, address, lines, totals, payment).
    function order_detail (p_order_id in number) return clob;
    -- Status history.
    function timeline (p_order_id in number) return clob;
    -- Prep summary per slot (FR-7.4).
    function prep (p_date in date, p_slot_id in number default null, p_title in varchar2 default null) return clob;
    -- Building-wise packing list (FR-7.5).
    function packing (p_date in date, p_slot_id in number default null, p_society_id in number default null) return clob;
    -- Same list as WhatsApp text, for the route sheet share (FR-8.3 basis).
    function packing_text (p_date in date, p_slot_id in number default null, p_society_id in number default null) return clob;
    -- A customer's past orders.
    function customer_orders (p_customer_id in number) return clob;
    -- Payments summary for a date.
    function pay_summary (p_date in date) return clob;
end ka_order_ui;
/

create or replace package body ka_order_ui as

    function esc (p in varchar2) return varchar2 is
    begin
        return apex_escape.html(p);
    end esc;

    function money (p in number) return varchar2 is
    begin
        return unistr('\20B9') || case when p = trunc(p) then trim(to_char(p, 'fm99G99G99G990', 'NLS_NUMERIC_CHARACTERS=''.,'''))
                                       else trim(to_char(p, 'fm99G99G99G990D00', 'NLS_NUMERIC_CHARACTERS=''.,''')) end;
    end money;

    function hhmi (p_date in date) return varchar2 is
    begin
        return ltrim(to_char(p_date, 'HH:MI AM'), '0');
    end hhmi;

    function order_url (p_order_id in number) return varchar2 is
    begin
        return apex_page.get_url(p_page => 52, p_items => 'P52_ORDER_ID', p_values => p_order_id);
    end order_url;

    function pay_tone (p_pay_status in varchar2) return varchar2 is
    begin
        return case p_pay_status
                   when 'PAID' then 'paid' when 'COD_COLLECTED' then 'paid'
                   when 'TO_VERIFY' then 'verify' when 'COD_DUE' then 'cod'
                   when 'REFUNDED' then 'muted' when 'FAILED' then 'muted'
                   else 'unpaid' end;
    end pay_tone;

    function status_chip (p_status in varchar2) return varchar2 is
    begin
        return '<span class="ka-ost ka-ost--' || lower(p_status) || '">' || esc(ka_order.status_label(p_status)) || '</span>';
    end status_chip;

    function pay_chip (p_pay_status in varchar2, p_pay_mode in varchar2) return varchar2 is
    begin
        return '<span class="ka-pay ka-pay--' || pay_tone(p_pay_status) || '">'
            || esc(ka_order.pay_label(p_pay_status, p_pay_mode)) || '</span>';
    end pay_chip;

    -- ------------------------------------------------------------------ board
    function board (p_date in date, p_slot_id in number, p_building_id in number default null,
                    p_pay in varchar2 default 'ALL') return clob is
        type t_col is record (code varchar2(30), title varchar2(40), icon varchar2(30), statuses varchar2(100));
        type t_cols is table of t_col index by pls_integer;
        l_cols  t_cols;
        l_html  clob;
        l_n     pls_integer;
        l_closed pls_integer;

        procedure col (p_code varchar2, p_title varchar2, p_icon varchar2, p_statuses varchar2) is
            i pls_integer := l_cols.count + 1;
        begin
            l_cols(i).code := p_code; l_cols(i).title := p_title; l_cols(i).icon := p_icon; l_cols(i).statuses := p_statuses;
        end;
    begin
        col('pay',       'Payment',          'fa-wallet',      ',PAYMENT_TO_VERIFY,PENDING_PAYMENT,');
        col('confirmed', 'Confirmed',        'fa-check-circle', ',CONFIRMED,');
        col('preparing', 'Preparing',        'fa-fire',        ',PREPARING,');
        col('route',     'Out for delivery', 'fa-motorcycle',  ',IN_ROUTE,');
        col('done',      'Delivered',        'fa-check',       ',DELIVERED,');

        l_html := '<div class="ka-board">';
        for c in 1 .. l_cols.count loop
            l_n := 0;
            dbms_lob.append(l_html, '<section class="ka-col ka-col--' || l_cols(c).code || '">'
                || '<header class="ka-col__head"><span class="fa ' || l_cols(c).icon || '" aria-hidden="true"></span>'
                || '<span class="ka-col__title">' || l_cols(c).title || '</span>'
                || '<span class="ka-col__count" data-col="' || l_cols(c).code || '">#N#</span></header>'
                || '<div class="ka-col__body">');
            for r in (select o.*
                        from ka_v_order_list o
                       where o.menu_date = trunc(p_date)
                         and (p_slot_id is null or o.slot_id = p_slot_id)
                         and (p_building_id is null or o.building_id = p_building_id)
                         and instr(l_cols(c).statuses, ',' || o.status || ',') > 0
                         and (nvl(p_pay, 'ALL') = 'ALL'
                              or (p_pay = 'UNPAID' and o.pay_status = 'PENDING')
                              or (p_pay = 'TO_VERIFY' and o.pay_status = 'TO_VERIFY')
                              or (p_pay = 'COD_DUE' and o.pay_status = 'COD_DUE')
                              or (p_pay = 'PAID' and o.pay_status in ('PAID', 'COD_COLLECTED')))
                       order by case o.status when 'PAYMENT_TO_VERIFY' then 0 else 1 end,
                                o.slot_sort, o.society_name, o.building_name, o.flat_no, o.placed_on) loop
                l_n := l_n + 1;
                dbms_lob.append(l_html,
                    '<article class="ka-ocard' || case when r.status = 'PAYMENT_TO_VERIFY' then ' ka-ocard--alert' end || '">'
                    || '<a class="ka-ocard__link" href="' || order_url(r.order_id) || '">'
                    || '<div class="ka-ocard__top"><span class="ka-ocard__no">' || esc(regexp_substr(r.display_no, '^#[0-9]+')) || '</span>'
                    || case when p_slot_id is null then '<span class="ka-ocard__slot">' || esc(r.slot_name) || '</span>' end
                    || '<span class="ka-ocard__time">' || hhmi(r.placed_on) || '</span></div>'
                    || '<div class="ka-ocard__who">' || esc(nvl(r.customer_name, '+91 ' || r.wa_phone)) || '</div>'
                    || '<div class="ka-ocard__where"><span class="fa fa-map-marker" aria-hidden="true"></span> '
                    || esc(r.flat_no || ', ' || r.building_name || ' ' || unistr('\00B7') || ' ' || r.society_name) || '</div>'
                    || '<div class="ka-ocard__items">' || esc(r.items_text) || '</div>'
                    || '<div class="ka-ocard__foot">' || pay_chip(r.pay_status, r.pay_mode)
                    || '<span class="ka-price">' || money(r.total) || '</span></div>'
                    || '</a>'
                    || case when ka_order.next_status(r.status) is not null then
                           '<button type="button" class="t-Button t-Button--small t-Button--stretch ka-ocard__next js-advance" data-id="'
                           || r.order_id || '">' || esc(ka_order.next_action_label(r.status))
                           || ' <span class="fa fa-arrow-right" aria-hidden="true"></span></button>'
                       end
                    || '</article>');
            end loop;
            if l_n = 0 then
                dbms_lob.append(l_html, '<div class="ka-col__empty">No orders</div>');
            end if;
            dbms_lob.append(l_html, '</div></section>');
            l_html := replace(l_html, '<span class="ka-col__count" data-col="' || l_cols(c).code || '">#N#</span>',
                              '<span class="ka-col__count" data-col="' || l_cols(c).code || '">' || l_n || '</span>');
        end loop;

        select count(*) into l_closed
          from ka_v_orders
         where menu_date = trunc(p_date)
           and (p_slot_id is null or slot_id = p_slot_id)
           and (p_building_id is null or building_id = p_building_id)
           and status in ('CANCELLED', 'EXPIRED');
        dbms_lob.append(l_html, '</div>'
            || case when l_closed > 0 then '<p class="ka-board__note"><span class="fa fa-ban" aria-hidden="true"></span> '
                    || l_closed || ' cancelled or expired order(s) not shown.</p>' end);
        return l_html;
    end board;

    -- ------------------------------------------------------------------ picker
    function menu_picker (p_date in date, p_slot_id in number) return clob is
        l_html clob;
        l_cat  varchar2(100) := '#';
        l_n    pls_integer := 0;
        l_can  boolean;
        l_closed_at varchar2(20);
        l_pack number;
    begin
        l_html := '<div class="ka-picker">';
        for r in (select m.*, i.packaging_charge
                    from ka_v_daily_menu_live m
                    join ka_v_menu_items i on i.item_id = m.item_id
                   where m.menu_date = trunc(p_date) and m.slot_id = p_slot_id
                   order by m.category_sort, m.sort_order, m.item_name) loop
            l_n := l_n + 1;
            if l_n = 1 and r.closes_at <= ka_ctx.now then
                l_closed_at := r.cutoff_time;
            end if;
            if r.category_name <> l_cat then
                l_cat := r.category_name;
                dbms_lob.append(l_html, '<h3 class="ka-picker__cat">' || esc(r.category_name) || '</h3>');
            end if;
            -- after cut-off the dish can still be picked; the server asks for the override
            l_can := r.manual_status = 'OPEN' and r.remaining_qty > 0;
            dbms_lob.append(l_html,
                '<div class="ka-picker__row' || case when not l_can then ' is-off' end || '" data-dm="' || r.daily_menu_id
                || '" data-price="' || to_char(r.price, 'fm99999990.00') || '" data-pack="' || to_char(nvl(r.packaging_charge, 0), 'fm99990.00')
                || '" data-max="' || least(r.remaining_qty, 99) || '">'
                || '<div class="ka-picker__info"><div class="ka-picker__name"><span class="ka-veg ka-veg--' || r.veg_flag
                || '" title="' || esc(initcap(r.veg_flag)) || '"></span>' || esc(r.item_name) || '</div>'
                || '<div class="ka-picker__meta"><span class="ka-price">' || money(r.price) || '</span>'
                || case when r.remaining_qty = 0 then ' <span class="ka-status ka-status--sold_out">Sold out</span>'
                        when r.manual_status = 'CLOSED' then ' <span class="ka-status ka-status--closed">Closed</span>'
                        else ' <span class="ka-picker__left">' || r.remaining_qty || ' left</span>' end
                || '</div></div>'
                || case when l_can then
                       '<div class="ka-qty" role="group" aria-label="Quantity of ' || esc(r.item_name) || '">'
                       || '<button type="button" class="ka-qty__btn js-qty" data-step="-1" aria-label="Remove one"><span class="fa fa-minus" aria-hidden="true"></span></button>'
                       || '<span class="ka-qty__val" aria-live="polite">0</span>'
                       || '<button type="button" class="ka-qty__btn js-qty" data-step="1" aria-label="Add one"><span class="fa fa-plus" aria-hidden="true"></span></button>'
                       || '</div>' end
                || '</div>');
        end loop;
        if l_n = 0 then
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-cutlery" aria-hidden="true"></span>'
                || '<p>No dishes on this menu yet. Add them in Daily Menu.</p></div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        if l_closed_at is not null then
            l_html := '<div class="ka-note ka-note--warn"><span class="fa fa-clock-o" aria-hidden="true"></span> Orders for this slot closed at '
                   || esc(l_closed_at) || '. Switch on "Accept after cut-off" to take this order anyway.</div>' || l_html;
        end if;
        return l_html;
    end menu_picker;

    -- ------------------------------------------------------------------ detail
    function order_detail (p_order_id in number) return clob is
        l      ka_v_order_list%rowtype;
        l_p    ka_v_payments%rowtype;
        l_html clob;
        l_slot ka_v_slots%rowtype;

        function line (p_label varchar2, p_value varchar2, p_class varchar2 default null) return varchar2 is
        begin
            return '<div class="ka-order__sum' || case when p_class is not null then ' ' || p_class end || '"><span>'
                || esc(p_label) || '</span><span>' || p_value || '</span></div>';
        end;
    begin
        select * into l from ka_v_order_list where order_id = p_order_id;
        select * into l_slot from ka_v_slots where slot_id = l.slot_id;
        begin
            select * into l_p from ka_v_payments where order_id = p_order_id order by payment_id desc fetch first 1 row only;
        exception when no_data_found then null;
        end;

        l_html := '<div class="ka-order">'
            || '<div class="ka-order__hero"><div><span class="ka-order__eyebrow">' || esc(l.slot_name || ' ' || unistr('\00B7') || ' '
            || to_char(l.menu_date, 'fmDy, DD Mon') || ' ' || unistr('\00B7') || ' delivery ' || l_slot.delivery_from || '-' || l_slot.delivery_to) || '</span>'
            || '<h1 class="ka-order__no">' || esc(l.display_no) || '</h1>'
            || '<span class="ka-order__placed">Placed ' || esc(to_char(l.placed_on, 'fmDD Mon, HH:MI AM')) || '</span></div>'
            || '<div class="ka-order__chips">' || status_chip(l.status) || pay_chip(l.pay_status, l.pay_mode) || '</div></div>'

            || '<div class="ka-order__who">'
            || '<div class="ka-order__avatar" aria-hidden="true">' || esc(upper(substr(nvl(l.customer_name, '?'), 1, 1))) || '</div>'
            || '<div><div class="ka-order__name">' || esc(nvl(l.customer_name, 'Customer')) || '</div>'
            || '<a class="ka-order__phone" href="tel:+91' || esc(l.wa_phone) || '"><span class="fa fa-phone" aria-hidden="true"></span> +91 '
            || esc(l.wa_phone) || '</a>'
            || '<div class="ka-order__addr"><span class="fa fa-map-marker" aria-hidden="true"></span> '
            || esc(nvl(l.flat_no, '-') || ', ' || l.building_name || ', ' || l.society_name)
            || case when l.landmark is not null then ' (' || esc(l.landmark) || ')' end || '</div></div></div>'

            || '<div class="ka-order__lines">';
        for r in (select item_name, qty, price, amount from ka_v_order_items where order_id = p_order_id order by order_item_id) loop
            dbms_lob.append(l_html, '<div class="ka-order__line"><span class="ka-order__qty">' || r.qty || ' x</span>'
                || '<span class="ka-order__item">' || esc(r.item_name) || '<small>' || money(r.price) || ' each</small></span>'
                || '<span class="ka-order__amt">' || money(r.amount) || '</span></div>');
        end loop;
        dbms_lob.append(l_html, '</div><div class="ka-order__sums">'
            || line('Items', money(l.item_total))
            || case when l.packaging_total > 0 then line('Packaging', money(l.packaging_total)) end
            || line('Delivery', case when l.delivery_charge = 0 then 'Free' else money(l.delivery_charge) end)
            || case when l.discount > 0 then line('Discount', '- ' || money(l.discount)) end
            || case when l.online_fee > 0 then line('Online payment fee', money(l.online_fee)) end
            || line('Total', money(l.total), 'ka-order__sum--total')
            || case when l_p.unique_amount is not null and l.pay_status in ('PENDING', 'TO_VERIFY')
                    then line('UPI amount to pay', '<strong>' || money(l_p.unique_amount) || '</strong>', 'ka-order__sum--upi') end
            || case when l_p.utr is not null then line('UTR', esc(l_p.utr)) end
            || case when l_p.rzp_payment_id is not null then line('Payment ref.', esc(l_p.rzp_payment_id)) end
            || '</div>'
            || case when l.notes is not null then '<div class="ka-note"><span class="fa fa-comments" aria-hidden="true"></span> ' || esc(l.notes) || '</div>' end
            || case when l.status = 'PENDING_PAYMENT' and l.expires_on is not null then
                   '<div class="ka-note ka-note--warn"><span class="fa fa-clock-o" aria-hidden="true"></span> Unpaid orders expire at '
                   || esc(hhmi(l.expires_on)) || ' and the dishes go back on the menu.</div>' end
            || case when l.status = 'CANCELLED' then '<div class="ka-note ka-note--bad"><span class="fa fa-ban" aria-hidden="true"></span> Cancelled: '
                   || esc(l.cancel_reason) || '</div>' end
            || '</div>');
        return l_html;
    exception
        when no_data_found then
            return '<div class="ka-empty"><p>Order not found.</p></div>';
    end order_detail;

    function timeline (p_order_id in number) return clob is
        l_html clob := '<ol class="ka-timeline">';
    begin
        for r in (select status, note, changed_by, changed_on from ka_v_order_status_log
                   where order_id = p_order_id order by changed_on desc, log_id desc) loop
            dbms_lob.append(l_html, '<li class="ka-timeline__item ka-timeline__item--' || lower(r.status) || '">'
                || '<span class="ka-timeline__dot" aria-hidden="true"></span>'
                || '<div><div class="ka-timeline__title">' || esc(ka_order.status_label(r.status)) || '</div>'
                || case when r.note is not null then '<div class="ka-timeline__note">' || esc(r.note) || '</div>' end
                || '<div class="ka-timeline__meta">' || esc(to_char(r.changed_on, 'fmDD Mon, HH:MI AM') || ' ' || unistr('\00B7') || ' '
                || lower(r.changed_by)) || '</div></div></li>');
        end loop;
        dbms_lob.append(l_html, '</ol>');
        return l_html;
    end timeline;

    -- ------------------------------------------------------------------ prep
    function prep (p_date in date, p_slot_id in number default null, p_title in varchar2 default null) return clob is
        l_html clob;
        l_slot number := -1;
        l_any  boolean := false;
        l_max  number;
    begin
        l_html := case when p_title is not null then '<h2 class="ka-section-title">' || esc(p_title) || '</h2>' end
               || '<div class="ka-prep">';
        for r in (select p.slot_id, s.name slot_name, s.delivery_from, p.item_name, p.to_cook_qty, p.done_qty, p.unpaid_qty,
                         p.total_qty, max(p.total_qty) over (partition by p.slot_id) max_qty
                    from ka_v_prep_summary p join ka_v_slots s on s.slot_id = p.slot_id
                   where p.menu_date = trunc(p_date) and (p_slot_id is null or p.slot_id = p_slot_id)
                     and p.total_qty > 0
                   order by s.sort_order, p.to_cook_qty desc, p.item_name) loop
            if r.slot_id <> l_slot then
                if l_any then dbms_lob.append(l_html, '</div></section>'); end if;
                l_slot := r.slot_id; l_any := true;
                dbms_lob.append(l_html, '<section class="ka-prep__slot"><header class="ka-prep__head"><h3>' || esc(r.slot_name)
                    || '</h3><span>Delivery from ' || esc(r.delivery_from) || '</span></header>'
                    || '<div class="ka-prep__rows"><div class="ka-prep__row ka-prep__row--head"><span>Dish</span><span>To cook</span>'
                    || '<span>Sent</span><span>Unpaid</span></div>');
            end if;
            dbms_lob.append(l_html, '<div class="ka-prep__row"><span class="ka-prep__dish">' || esc(r.item_name)
                || '<span class="ka-progress"><span style="width:' || ka_ui.pct(r.to_cook_qty + r.done_qty, r.max_qty) || '%"></span></span></span>'
                || '<span class="ka-prep__big">' || r.to_cook_qty || '</span>'
                || '<span>' || r.done_qty || '</span>'
                || '<span class="ka-prep__muted">' || case when r.unpaid_qty > 0 then '+' || r.unpaid_qty else '-' end || '</span></div>');
        end loop;
        if l_any then
            dbms_lob.append(l_html, '</div></section>');
        else
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-cutlery" aria-hidden="true"></span><p>No orders yet for '
                || esc(to_char(p_date, 'fmDy, DD Mon')) || '.</p></div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end prep;

    -- ------------------------------------------------------------------ packing
    function packing (p_date in date, p_slot_id in number default null, p_society_id in number default null) return clob is
        l_html clob := '<div class="ka-pack">';
        l_soc  number := -1;
        l_bld  number := -1;
        l_n    pls_integer := 0;
    begin
        for r in (select o.*
                    from ka_v_order_list o
                   where o.menu_date = trunc(p_date)
                     and (p_slot_id is null or o.slot_id = p_slot_id)
                     and (p_society_id is null or o.society_id = p_society_id)
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   order by o.society_name, o.building_name, o.flat_no, o.order_no) loop
            l_n := l_n + 1;
            if r.society_id <> l_soc then
                if l_soc <> -1 then dbms_lob.append(l_html, '</div></section>'); end if;
                l_soc := r.society_id; l_bld := -1;
                dbms_lob.append(l_html, '<section class="ka-pack__soc"><h2 class="ka-pack__title"><span class="fa fa-map-marker" aria-hidden="true"></span> '
                    || esc(r.society_name) || '</h2><div>');
            end if;
            if r.building_id <> l_bld then
                l_bld := r.building_id;
                dbms_lob.append(l_html, '<h3 class="ka-pack__bld">' || esc(r.building_name) || '</h3>');
            end if;
            dbms_lob.append(l_html, '<div class="ka-pack__row' || case when r.status = 'DELIVERED' then ' is-done' end || '">'
                || '<span class="ka-pack__flat">' || esc(r.flat_no) || '</span>'
                || '<span class="ka-pack__body"><strong>' || esc(nvl(r.customer_name, 'Customer')) || '</strong> '
                || '<a href="tel:+91' || esc(r.wa_phone) || '">' || esc(r.wa_phone) || '</a>'
                || '<span class="ka-pack__items">' || esc(r.items_text) || '</span>'
                || case when r.notes is not null then '<span class="ka-pack__note">' || esc(r.notes) || '</span>' end || '</span>'
                || '<span class="ka-pack__pay">' || esc(regexp_substr(r.display_no, '^#[0-9]+')) || '<br>'
                || case when r.pay_status = 'COD_DUE' then '<strong class="ka-pay ka-pay--cod">Collect ' || money(r.total) || '</strong>'
                        else pay_chip(r.pay_status, r.pay_mode) end || '</span></div>');
        end loop;
        if l_n = 0 then
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-cubes" aria-hidden="true"></span><p>No confirmed orders to pack.</p></div>');
        else
            dbms_lob.append(l_html, '</div></section>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end packing;

    function packing_text (p_date in date, p_slot_id in number default null, p_society_id in number default null) return clob is
        l_txt  clob;
        l_soc  number := -1;
        l_bld  number := -1;
        l_cod  number := 0;
        l_n    pls_integer := 0;
        nl     constant varchar2(1) := chr(10);
        l_slot varchar2(60);
    begin
        if p_slot_id is not null then
            select name into l_slot from ka_v_slots where slot_id = p_slot_id;
        end if;
        l_txt := unistr('\D83D\DEF5') || ' *Delivery list ' || unistr('\00B7') || ' ' || to_char(p_date, 'fmDy DD Mon')
              || case when l_slot is not null then ' ' || unistr('\00B7') || ' ' || l_slot end || '*' || nl;
        for r in (select o.*
                    from ka_v_order_list o
                   where o.menu_date = trunc(p_date)
                     and (p_slot_id is null or o.slot_id = p_slot_id)
                     and (p_society_id is null or o.society_id = p_society_id)
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE')
                   order by o.society_name, o.building_name, o.flat_no) loop
            l_n := l_n + 1;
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
        return l_txt || nl || l_n || ' order(s)' || case when l_cod > 0 then ' ' || unistr('\00B7') || ' cash to collect ' || money(l_cod) end;
    end packing_text;

    -- ------------------------------------------------------------------ customers / payments
    function customer_orders (p_customer_id in number) return clob is
        l_html clob := '<div class="ka-olist">';
        l_n    pls_integer := 0;
    begin
        for r in (select * from ka_v_order_list where customer_id = p_customer_id order by placed_on desc fetch first 20 rows only) loop
            l_n := l_n + 1;
            dbms_lob.append(l_html, '<a class="ka-olist__row" href="' || order_url(r.order_id) || '">'
                || '<span class="ka-olist__no">' || esc(r.display_no) || '</span>'
                || '<span class="ka-olist__items">' || esc(r.items_text) || '</span>'
                || status_chip(r.status) || '<span class="ka-price">' || money(r.total) || '</span></a>');
        end loop;
        if l_n = 0 then
            dbms_lob.append(l_html, '<p class="ka-muted">No orders yet.</p>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end customer_orders;

    function pay_summary (p_date in date) return clob is
        l_upi number; l_rzp number; l_cod_in number; l_cod_due number; l_verify number; l_unpaid number; l_ref number;
    begin
        select nvl(sum(case when pay_mode = 'UPI' and pay_status = 'PAID' then total end), 0),
               nvl(sum(case when pay_mode = 'RZP' and pay_status = 'PAID' then total end), 0),
               nvl(sum(case when pay_status = 'COD_COLLECTED' and status <> 'CANCELLED' then total end), 0),
               nvl(sum(case when pay_status = 'COD_DUE' and status <> 'CANCELLED' then total end), 0),
               count(case when pay_status = 'TO_VERIFY' then 1 end),
               nvl(sum(case when status = 'PENDING_PAYMENT' then total end), 0)
          into l_upi, l_rzp, l_cod_in, l_cod_due, l_verify, l_unpaid
          from ka_v_orders
         where menu_date = trunc(p_date);
        select nvl(sum(amount), 0) into l_ref from ka_v_refunds where status = 'PENDING';
        return '<div class="ka-kpis">'
            || '<div class="ka-kpi ka-kpi--green"><span class="ka-kpi__icon fa fa-qrcode" aria-hidden="true"></span><span class="ka-kpi__label">UPI received</span>'
            || '<span class="ka-kpi__value">' || money(l_upi) || '</span><span class="ka-kpi__hint">'
            || case when l_verify > 0 then l_verify || ' to verify' else 'All verified' end || '</span></div>'
            || '<div class="ka-kpi ka-kpi--brand"><span class="ka-kpi__icon fa fa-credit-card" aria-hidden="true"></span><span class="ka-kpi__label">Online received</span>'
            || '<span class="ka-kpi__value">' || money(l_rzp) || '</span><span class="ka-kpi__hint">Razorpay</span></div>'
            || '<div class="ka-kpi ka-kpi--amber"><span class="ka-kpi__icon fa fa-money" aria-hidden="true"></span><span class="ka-kpi__label">Cash</span>'
            || '<span class="ka-kpi__value">' || money(l_cod_in) || '</span><span class="ka-kpi__hint">' || money(l_cod_due) || ' still to collect</span></div>'
            || '<div class="ka-kpi ka-kpi--ink"><span class="ka-kpi__icon fa fa-undo" aria-hidden="true"></span><span class="ka-kpi__label">Refunds pending</span>'
            || '<span class="ka-kpi__value">' || money(l_ref) || '</span><span class="ka-kpi__hint">' || money(l_unpaid) || ' awaiting payment</span></div>'
            || '</div>';
    end pay_summary;
end ka_order_ui;
/
