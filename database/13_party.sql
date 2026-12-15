-- =============================================================================
-- Kitchen AI - 13 Party / bulk orders (M13)
--
-- Birthday, pooja, kitty-party or office orders for 20-100+ people, booked by the
-- owner or staff (pages 75-78). They do not use the daily menu or its stock.
--
-- Status flow:  ENQUIRY -> QUOTED -> CONFIRMED -> PREPARING -> DELIVERED,  any state
--               before DELIVERED -> CANCELLED. Recording an advance confirms an
--               enquiry or quote automatically.
-- Closing the kitchen: a party with close_mode DAY or SLOT writes a row to
--               KA_KITCHEN_CLOSURES. While it exists, KA_ORDERS refuses regular
--               orders for that date (and slot), and KA_V_DAILY_MENU_LIVE shows the
--               dishes as CLOSED, so the share post leaves them out. Cancelling the
--               party removes the closure.
-- Money:        total = dishes + extra charges - discount. paid_amount is the sum of
--               KA_PARTY_PAYMENTS (a negative payment records a refund).
-- All reads and writes go through the tenant views (KA_V_*).
-- =============================================================================

-- Regular orders cannot be placed for a closed date or slot, whatever the source
-- (staff page today, WhatsApp bot in Phase 2).
create or replace trigger ka_orders_closed_bi
before insert on ka_orders for each row
declare
    l_reason varchar2(200);
begin
    select max(reason) into l_reason
      from ka_kitchen_closures
     where kitchen_id = coalesce(:new.kitchen_id, ka_ctx.kitchen_id)
       and closed_date = trunc(:new.menu_date)
       and (slot_id is null or slot_id = :new.slot_id);
    if l_reason is not null then
        raise_application_error(-20300, 'The kitchen is closed for regular orders on '
            || to_char(:new.menu_date, 'fmDD Mon') || ' (' || l_reason || ').');
    end if;
end;
/

create or replace package ka_party authid definer as
    -- Next party number for the current kitchen: P-0001, P-0002, ...
    function next_no return varchar2;
    -- Recalculate totals and paid amount, link the customer by phone, and
    -- write or remove the kitchen closure. Call after every change.
    procedure sync (p_party_id in number);
    -- Fails when dishes can no longer be changed (delivered or cancelled).
    procedure assert_editable (p_party_id in number);
    -- Y while dishes can still be changed.
    function is_editable (p_party_id in number) return varchar2;

    procedure advance (p_party_id in number);
    procedure confirm (p_party_id in number);
    procedure cancel (p_party_id in number, p_reason in varchar2);
    procedure add_payment (p_party_id in number, p_amount in number, p_mode in varchar2,
                           p_reference in varchar2 default null, p_note in varchar2 default null);

    function status_label (p_status in varchar2) return varchar2 deterministic;
    function next_status (p_status in varchar2) return varchar2 deterministic;
    function next_action_label (p_status in varchar2) return varchar2 deterministic;
    function occasion_label (p_occasion in varchar2) return varchar2 deterministic;
    function unit_label (p_unit in varchar2, p_qty in number default 2) return varchar2 deterministic;
    function pay_label (p_total in number, p_paid in number, p_advance in number) return varchar2 deterministic;
    function pay_tone (p_total in number, p_paid in number, p_advance in number) return varchar2 deterministic;
    function qty_text (p_qty in number) return varchar2 deterministic;

    -- Regular orders already booked for a date (and slot) that a closure would cover.
    function open_orders (p_date in date, p_slot_id in number default null) return number;
    -- upi://pay link for an amount, or null when the kitchen has no UPI ID.
    function upi_link (p_party_id in number, p_amount in number) return varchar2;

    -- WhatsApp text: QUOTE, CONFIRMED, REMINDER, BALANCE, THANKS.
    function message (p_party_id in number, p_event in varchar2) return varchar2;
    function wa_url (p_party_id in number, p_event in varchar2) return varchar2;

    -- HTML fragments (values escaped).
    function detail_html (p_party_id in number) return clob;
    function wa_actions_html (p_party_id in number) return clob;
    function upcoming_html (p_days in number default 7) return clob;
    -- Party dishes to cook on a date (prep list), grouped by party; null when none.
    function prep_html (p_date in date) return clob;
end ka_party;
/

create or replace package body ka_party as

    nl constant varchar2(1) := chr(10);

    procedure fail (p_message in varchar2) is
    begin
        raise_application_error(-20300, p_message);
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

    function hhmi (p in varchar2) return varchar2 is
    begin
        return ltrim(to_char(to_date(p, 'HH24:MI'), 'HH:MI AM'), '0');
    exception
        when others then return p;
    end hhmi;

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

    function get (p_party_id in number, p_lock in boolean default false) return ka_v_party_orders%rowtype is
        l ka_v_party_orders%rowtype;
    begin
        if p_lock then
            select * into l from ka_v_party_orders where party_id = p_party_id for update;
        else
            select * into l from ka_v_party_orders where party_id = p_party_id;
        end if;
        return l;
    exception
        when no_data_found then
            fail('Party order not found.');
    end get;

    -- ---------------------------------------------------------------- labels
    function status_label (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'ENQUIRY'   then 'Enquiry'
                   when 'QUOTED'    then 'Quote sent'
                   when 'CONFIRMED' then 'Confirmed'
                   when 'PREPARING' then 'Cooking'
                   when 'DELIVERED' then 'Delivered'
                   when 'CANCELLED' then 'Cancelled'
                   else initcap(p_status) end;
    end status_label;

    function next_status (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'ENQUIRY'   then 'QUOTED'
                   when 'QUOTED'    then 'CONFIRMED'
                   when 'CONFIRMED' then 'PREPARING'
                   when 'PREPARING' then 'DELIVERED' end;
    end next_status;

    function next_action_label (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'ENQUIRY'   then 'Mark quote sent'
                   when 'QUOTED'    then 'Confirm order'
                   when 'CONFIRMED' then 'Start cooking'
                   when 'PREPARING' then 'Mark delivered' end;
    end next_action_label;

    function occasion_label (p_occasion in varchar2) return varchar2 deterministic is
    begin
        return case p_occasion
                   when 'BIRTHDAY'    then 'Birthday'
                   when 'ANNIVERSARY' then 'Anniversary'
                   when 'KITTY'       then 'Kitty party'
                   when 'POOJA'       then 'Pooja / function'
                   when 'OFFICE'      then 'Office order'
                   when 'WEDDING'     then 'Wedding / engagement'
                   else 'Party' end;
    end occasion_label;

    function unit_label (p_unit in varchar2, p_qty in number default 2) return varchar2 deterministic is
        l_one boolean := p_qty = 1;
    begin
        return case p_unit
                   when 'PLATE'   then case when l_one then 'plate' else 'plates' end
                   when 'KG'      then 'kg'
                   when 'PIECE'   then case when l_one then 'piece' else 'pieces' end
                   when 'LITRE'   then case when l_one then 'litre' else 'litres' end
                   when 'PORTION' then case when l_one then 'portion' else 'portions' end
                   when 'BOX'     then case when l_one then 'box' else 'boxes' end
                   else lower(p_unit) end;
    end unit_label;

    function qty_text (p_qty in number) return varchar2 deterministic is
    begin
        return rtrim(rtrim(to_char(p_qty, 'fm999990.99'), '0'), '.');
    end qty_text;

    function pay_label (p_total in number, p_paid in number, p_advance in number) return varchar2 deterministic is
    begin
        return case when nvl(p_total, 0) = 0 and nvl(p_paid, 0) = 0 then 'No price yet'
                    when p_paid >= p_total and p_total > 0 then 'Paid in full'
                    when p_paid > 0 then 'Advance paid'
                    when p_advance > 0 then 'Advance due'
                    else 'Not paid' end;
    end pay_label;

    function pay_tone (p_total in number, p_paid in number, p_advance in number) return varchar2 deterministic is
    begin
        return case when p_paid >= p_total and p_total > 0 then 'paid'
                    when p_paid > 0 then 'verify'
                    else 'unpaid' end;
    end pay_tone;

    -- ------------------------------------------------------------------ core
    function next_no return varchar2 is
        l_n number;
    begin
        select nvl(max(to_number(substr(party_no, 3))), 0) + 1 into l_n
          from ka_v_party_orders
         where regexp_like(party_no, '^P-[0-9]+$');
        return 'P-' || lpad(l_n, 4, '0');
    end next_no;

    procedure sync (p_party_id in number) is
        l       ka_v_party_orders%rowtype := get(p_party_id, true);
        l_items number;
        l_paid  number;
        l_phone varchar2(30) := norm_phone(l.contact_phone);
        l_cust  number;
        l_slot  varchar2(60);
    begin
        if not regexp_like(l_phone, '^[6-9][0-9]{9}$') then
            fail('Enter a valid 10-digit mobile number.');
        end if;
        select nvl(sum(amount), 0) into l_items from ka_v_party_items where party_id = p_party_id;
        select nvl(sum(amount), 0) into l_paid  from ka_v_party_payments where party_id = p_party_id;

        -- the party appears in the customer's history; an existing name is kept
        l_cust := ka_order.find_customer(l_phone);
        if l_cust is null then
            l_cust := ka_order.upsert_customer(l_phone, l.contact_name);
        end if;

        update ka_v_party_orders
           set contact_phone = l_phone,
               customer_id   = l_cust,
               item_total    = l_items,
               total         = greatest(l_items + nvl(extra_charges, 0) - nvl(discount, 0), 0),
               paid_amount   = l_paid,
               close_slot_id = case when close_mode = 'SLOT' then close_slot_id end
         where party_id = p_party_id;

        -- closure follows the party: rewritten on every save, removed when cancelled
        delete from ka_v_kitchen_closures where party_id = p_party_id;
        if l.status <> 'CANCELLED' and l.close_mode in ('DAY', 'SLOT') then
            if l.close_mode = 'SLOT' then
                select max(name) into l_slot from ka_v_slots where slot_id = l.close_slot_id;
            end if;
            insert into ka_v_kitchen_closures (closed_date, slot_id, reason, party_id)
            values (trunc(l.event_date),
                    case when l.close_mode = 'SLOT' then l.close_slot_id end,
                    substr('Party order ' || l.party_no || ', ' || occasion_label(l.occasion)
                           || case when l.guests is not null then ', ' || l.guests || ' guests' end
                           || case when l_slot is not null then ', ' || l_slot || ' only' end, 1, 200),
                    p_party_id);
        end if;
    end sync;

    procedure assert_editable (p_party_id in number) is
        l ka_v_party_orders%rowtype := get(p_party_id);
    begin
        if l.status in ('DELIVERED', 'CANCELLED') then
            fail('This party order is ' || lower(status_label(l.status)) || '. Its dishes can no longer be changed.');
        end if;
    end assert_editable;

    function is_editable (p_party_id in number) return varchar2 is
        l_s varchar2(12);
    begin
        select max(status) into l_s from ka_v_party_orders where party_id = p_party_id;
        return case when l_s is not null and l_s not in ('DELIVERED', 'CANCELLED') then 'Y' else 'N' end;
    end is_editable;

    procedure set_status (p_party_id in number, p_status in varchar2) is
        l     ka_v_party_orders%rowtype := get(p_party_id, true);
        l_n   number;
    begin
        if l.status in ('DELIVERED', 'CANCELLED') then
            fail('This party order is already ' || lower(status_label(l.status)) || '.');
        end if;
        if p_status in ('QUOTED', 'CONFIRMED') then
            select count(*) into l_n from ka_v_party_items where party_id = p_party_id;
            if l_n = 0 then
                fail('Add the dishes first.');
            end if;
        end if;
        if p_status = 'CONFIRMED' and l.event_date < ka_ctx.today then
            fail('The party date has passed. Change the date before confirming.');
        end if;
        update ka_v_party_orders
           set status       = p_status,
               confirmed_on = case when p_status = 'CONFIRMED' then nvl(confirmed_on, ka_ctx.now) else confirmed_on end,
               delivered_on = case when p_status = 'DELIVERED' then ka_ctx.now else delivered_on end
         where party_id = p_party_id;
        sync(p_party_id);
    end set_status;

    procedure advance (p_party_id in number) is
        l ka_v_party_orders%rowtype := get(p_party_id);
    begin
        if next_status(l.status) is null then
            fail('There is no next step for this party order.');
        end if;
        set_status(p_party_id, next_status(l.status));
    end advance;

    procedure confirm (p_party_id in number) is
        l ka_v_party_orders%rowtype := get(p_party_id);
    begin
        if l.status not in ('ENQUIRY', 'QUOTED') then
            fail('Only an enquiry or a quote can be confirmed.');
        end if;
        set_status(p_party_id, 'CONFIRMED');
    end confirm;

    procedure cancel (p_party_id in number, p_reason in varchar2) is
        l ka_v_party_orders%rowtype := get(p_party_id, true);
    begin
        if l.status in ('DELIVERED', 'CANCELLED') then
            fail('This party order is already ' || lower(status_label(l.status)) || '.');
        end if;
        if trim(p_reason) is null then
            fail('Give a reason for cancelling.');
        end if;
        update ka_v_party_orders
           set status = 'CANCELLED', cancelled_on = ka_ctx.now, cancel_reason = substr(trim(p_reason), 1, 200)
         where party_id = p_party_id;
        sync(p_party_id);   -- removes the kitchen closure
    end cancel;

    procedure add_payment (p_party_id in number, p_amount in number, p_mode in varchar2,
                           p_reference in varchar2 default null, p_note in varchar2 default null) is
        l   ka_v_party_orders%rowtype := get(p_party_id, true);
        l_n number;
    begin
        if p_amount is null or p_amount = 0 then
            fail('Enter the amount received.');
        end if;
        if p_mode not in ('UPI', 'CASH', 'BANK', 'OTHER') then
            fail('Choose how the money was paid.');
        end if;
        if l.status = 'CANCELLED' and p_amount > 0 then
            fail('This party order is cancelled. Record refunds as a negative amount.');
        end if;
        if p_amount < 0 and l.paid_amount + p_amount < 0 then
            fail('The refund is more than the amount received (' || money(l.paid_amount) || ').');
        end if;
        insert into ka_v_party_payments (party_id, amount, pay_mode, reference, paid_on, note)
        values (p_party_id, p_amount, p_mode, substr(trim(p_reference), 1, 40), ka_ctx.now, substr(trim(p_note), 1, 200));
        sync(p_party_id);

        -- an advance confirms the booking, when it can be confirmed
        if p_amount > 0 and l.status in ('ENQUIRY', 'QUOTED') and l.event_date >= ka_ctx.today then
            select count(*) into l_n from ka_v_party_items where party_id = p_party_id;
            if l_n > 0 then
                set_status(p_party_id, 'CONFIRMED');
            end if;
        end if;
    end add_payment;

    function open_orders (p_date in date, p_slot_id in number default null) return number is
        l_n number;
    begin
        select count(*) into l_n
          from ka_v_orders
         where menu_date = trunc(p_date)
           and (p_slot_id is null or slot_id = p_slot_id)
           and status not in ('CANCELLED', 'EXPIRED');
        return l_n;
    end open_orders;

    function upi_link (p_party_id in number, p_amount in number) return varchar2 is
        l     ka_v_party_orders%rowtype := get(p_party_id);
        l_vpa varchar2(100);
        l_kn  varchar2(200);
    begin
        if nvl(p_amount, 0) <= 0 then
            return null;
        end if;
        select max(upi_vpa) into l_vpa from ka_v_kitchen_pay_config;
        select max(name) into l_kn from ka_v_kitchen;
        if l_vpa is null then
            return null;
        end if;
        return 'upi://pay?pa=' || utl_url.escape(l_vpa, true, 'AL32UTF8')
            || '&pn=' || utl_url.escape(l_kn, true, 'AL32UTF8')
            || '&am=' || to_char(p_amount, 'fm999999990.00', 'NLS_NUMERIC_CHARACTERS=''.,''')
            || '&cu=INR&tn=' || utl_url.escape('Party ' || l.party_no, true, 'AL32UTF8');
    end upi_link;

    -- -------------------------------------------------------------- messages
    function message (p_party_id in number, p_event in varchar2) return varchar2 is
        l       ka_v_party_orders%rowtype := get(p_party_id);
        l_kname varchar2(200);
        l_rev   varchar2(500);
        l_vpa   varchar2(100);
        l_txt   varchar2(32767);
        l_bal   number := l.total - l.paid_amount;
        l_when  varchar2(100) := to_char(l.event_date, 'fmDy, DD Mon') || ' at ' || hhmi(l.ready_time);
        l_where varchar2(500) := case when l.service_type = 'PICKUP' then 'Pickup from our kitchen'
                                      else 'Delivery' || case when l.venue is not null then ' to ' || l.venue end end;
    begin
        select max(name), max(google_review_url) into l_kname, l_rev from ka_v_kitchen;
        select max(upi_vpa) into l_vpa from ka_v_kitchen_pay_config;

        if p_event = 'QUOTE' then
            l_txt := '*Party order quote - ' || l_kname || '*' || nl
                  || 'Ref: ' || l.party_no || nl
                  || occasion_label(l.occasion) || case when l.guests is not null then ', ' || l.guests || ' guests' end || nl
                  || l_when || nl || l_where || nl || nl || '*Menu*' || nl;
            for r in (select item_name, qty, unit, price, amount, notes from ka_v_party_items
                       where party_id = p_party_id order by sort_order, party_item_id) loop
                l_txt := l_txt || '- ' || r.item_name || ': ' || qty_text(r.qty) || ' ' || unit_label(r.unit, r.qty)
                      || case when r.price > 0 then ' x ' || money(r.price) || ' = ' || money(r.amount) end
                      || case when r.notes is not null then ' (' || r.notes || ')' end || nl;
            end loop;
            l_txt := l_txt || nl || 'Dishes: ' || money(l.item_total) || nl
                  || case when l.extra_charges > 0 then nvl(l.extra_note, 'Extra charges') || ': ' || money(l.extra_charges) || nl end
                  || case when l.discount > 0 then 'Discount: -' || money(l.discount) || nl end
                  || '*Total: ' || money(l.total) || '*' || nl
                  || case when l.advance_due > 0 then nl || 'Advance to confirm: ' || money(l.advance_due)
                          || case when l_vpa is not null then nl || 'UPI ID: ' || l_vpa end || nl end
                  || nl || 'Reply YES to confirm your order.';
        elsif p_event = 'CONFIRMED' then
            l_txt := 'Hi ' || l.contact_name || ', your party order ' || l.party_no || ' is confirmed.' || nl
                  || occasion_label(l.occasion) || ', ' || l_when || nl || l_where || nl || nl
                  || 'Total: ' || money(l.total) || nl
                  || case when l.paid_amount > 0 then 'Received: ' || money(l.paid_amount) || nl end
                  || case when l_bal > 0 then 'Balance: ' || money(l_bal) || nl end
                  || nl || 'Thank you for choosing us!';
        elsif p_event = 'REMINDER' then
            l_txt := 'Hi ' || l.contact_name || ', a reminder about your party order ' || l.party_no || ':' || nl
                  || l_when || nl || l_where || nl
                  || case when l_bal > 0 then nl || 'Balance to pay: ' || money(l_bal)
                          || case when l_vpa is not null then ' (UPI ID: ' || l_vpa || ')' end || nl end
                  || nl || 'Please tell us if anything has changed.';
        elsif p_event = 'BALANCE' then
            l_txt := 'Hi ' || l.contact_name || ', the balance for your party order ' || l.party_no
                  || ' is ' || money(l_bal) || '.' || nl
                  || case when l_vpa is not null then 'You can pay to our UPI ID: ' || l_vpa || nl end
                  || 'Please share the UTR / screenshot after paying. Thank you!';
        elsif p_event = 'THANKS' then
            l_txt := 'Hi ' || l.contact_name || ', thank you for your party order! We hope you and your guests enjoyed the food.'
                  || case when l_rev is not null then nl || nl || 'We would love a review: ' || l_rev end;
        end if;
        return l_txt || nl || nl || '- ' || l_kname;
    end message;

    function wa_url (p_party_id in number, p_event in varchar2) return varchar2 is
        l ka_v_party_orders%rowtype := get(p_party_id);
    begin
        return 'https://wa.me/91' || norm_phone(l.contact_phone) || '?text='
            || utl_url.escape(message(p_party_id, p_event), true, 'AL32UTF8');
    end wa_url;

    -- ------------------------------------------------------------------ html
    function detail_html (p_party_id in number) return clob is
        l      ka_v_party_orders%rowtype;
        l_html clob;
        l_slot varchar2(60);
        l_open number;
        l_bal  number;
        l_dishes pls_integer := 0;

        function line (p_label varchar2, p_value varchar2, p_class varchar2 default null) return varchar2 is
        begin
            return '<div class="ka-order__sum' || case when p_class is not null then ' ' || p_class end || '"><span>'
                || esc(p_label) || '</span><span>' || p_value || '</span></div>';
        end;
    begin
        l := get(p_party_id);
        l_bal := l.total - l.paid_amount;
        if l.close_mode = 'SLOT' then
            select max(name) into l_slot from ka_v_slots where slot_id = l.close_slot_id;
        end if;

        l_html := '<div class="ka-order">'
            || '<div class="ka-order__hero"><div><span class="ka-order__eyebrow">'
            || esc(occasion_label(l.occasion) || case when l.guests is not null then ' ' || unistr('\00B7') || ' ' || l.guests || ' guests' end)
            || '</span><h1 class="ka-order__no">' || esc(to_char(l.event_date, 'fmDy, DD Mon') || ', ' || hhmi(l.ready_time)) || '</h1>'
            || '<span class="ka-order__placed">' || esc(l.party_no || ' ' || unistr('\00B7') || ' booked ' || to_char(l.created_on, 'fmDD Mon')) || '</span></div>'
            || '<div class="ka-order__chips"><span class="ka-ost ka-ost--' || lower(l.status) || '">' || esc(status_label(l.status)) || '</span>'
            || '<span class="ka-pay ka-pay--' || pay_tone(l.total, l.paid_amount, l.advance_due) || '">'
            || esc(pay_label(l.total, l.paid_amount, l.advance_due)) || '</span></div></div>'

            || '<div class="ka-order__who">'
            || '<div class="ka-order__avatar" aria-hidden="true">' || esc(upper(substr(l.contact_name, 1, 1))) || '</div>'
            || '<div><div class="ka-order__name">' || esc(l.contact_name) || '</div>'
            || '<a class="ka-order__phone" href="tel:+91' || esc(l.contact_phone) || '"><span class="fa fa-phone" aria-hidden="true"></span> +91 '
            || esc(l.contact_phone) || '</a>'
            || '<div class="ka-order__addr"><span class="fa ' || case when l.service_type = 'PICKUP' then 'fa-shopping-bag' else 'fa-map-marker' end
            || '" aria-hidden="true"></span> '
            || esc(case when l.service_type = 'PICKUP' then 'Pickup from the kitchen' else nvl(l.venue, 'Delivery address not added') end)
            || '</div></div></div>'
            || '<div class="ka-order__lines">';

        for r in (select item_name, qty, unit, price, amount, notes from ka_v_party_items
                   where party_id = p_party_id order by sort_order, party_item_id) loop
            l_dishes := l_dishes + 1;
            dbms_lob.append(l_html, '<div class="ka-order__line"><span class="ka-order__qty">' || esc(qty_text(r.qty)) || ' ' || esc(unit_label(r.unit, r.qty)) || '</span>'
                || '<span class="ka-order__item">' || esc(r.item_name)
                || '<small>' || case when r.price > 0 then esc(money(r.price) || ' per ' || unit_label(r.unit, 1)) else 'No price' end
                || case when r.notes is not null then ' ' || unistr('\00B7') || ' ' || esc(r.notes) end || '</small></span>'
                || '<span class="ka-order__amt">' || esc(money(r.amount)) || '</span></div>');
        end loop;
        if l_dishes = 0 then
            dbms_lob.append(l_html, '<div class="ka-note"><span class="fa fa-cutlery" aria-hidden="true"></span> No dishes yet. Add them below.</div>');
        end if;

        dbms_lob.append(l_html, '</div><div class="ka-order__sums">'
            || line('Dishes', esc(money(l.item_total)))
            || case when l.extra_charges > 0 then line(nvl(l.extra_note, 'Extra charges'), esc(money(l.extra_charges))) end
            || case when l.discount > 0 then line('Discount', '- ' || esc(money(l.discount))) end
            || line('Total', esc(money(l.total)), 'ka-order__sum--total')
            || case when l.advance_due > 0 then line('Advance asked', esc(money(l.advance_due))) end
            || line('Received', esc(money(l.paid_amount)))
            || case when l_bal > 0 and l.status <> 'CANCELLED' then line('Balance', '<strong>' || esc(money(l_bal)) || '</strong>', 'ka-order__sum--upi') end
            || '</div>');

        for p in (select amount, pay_mode, reference, paid_on, note from ka_v_party_payments
                   where party_id = p_party_id order by paid_on) loop
            dbms_lob.append(l_html, '<div class="ka-order__sum"><span>' || esc(to_char(p.paid_on, 'fmDD Mon') || ' ' || unistr('\00B7') || ' '
                || initcap(p.pay_mode) || case when p.reference is not null then ' ' || p.reference end
                || case when p.note is not null then ' (' || p.note || ')' end) || '</span><span>'
                || esc(case when p.amount < 0 then 'Refund ' || money(-p.amount) else money(p.amount) end) || '</span></div>');
        end loop;

        if l.close_mode in ('DAY', 'SLOT') and l.status <> 'CANCELLED' then
            dbms_lob.append(l_html, '<div class="ka-note ka-note--warn"><span class="fa fa-lock" aria-hidden="true"></span> Kitchen closed for regular orders on '
                || esc(to_char(l.event_date, 'fmDy, DD Mon') || case when l_slot is not null then ' (' || l_slot || ' only)' else ' (whole day)' end) || '.</div>');
            if l.status not in ('DELIVERED') then
                l_open := open_orders(l.event_date, case when l.close_mode = 'SLOT' then l.close_slot_id end);
                if l_open > 0 then
                    dbms_lob.append(l_html, '<div class="ka-note ka-note--bad"><span class="fa fa-exclamation-triangle" aria-hidden="true"></span> '
                        || l_open || ' regular order' || case when l_open > 1 then 's were' else ' was' end
                        || ' already booked for that time. They are not cancelled automatically: check the order board.</div>');
                end if;
            end if;
        end if;
        if l.notes is not null then
            dbms_lob.append(l_html, '<div class="ka-note"><span class="fa fa-comments" aria-hidden="true"></span> ' || esc(l.notes) || '</div>');
        end if;
        if l.status = 'CANCELLED' then
            dbms_lob.append(l_html, '<div class="ka-note ka-note--bad"><span class="fa fa-ban" aria-hidden="true"></span> Cancelled: '
                || esc(l.cancel_reason) || case when l.paid_amount > 0 then '. ' || esc(money(l.paid_amount))
                || ' was received: record any refund as a negative payment.' end || '</div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    exception
        when others then
            if sqlcode = -20300 then
                return '<div class="ka-empty"><p>Party order not found.</p></div>';
            end if;
            raise;
    end detail_html;

    function wa_actions_html (p_party_id in number) return clob is
        l      ka_v_party_orders%rowtype := get(p_party_id);
        l_html clob := '<div class="ka-wa-actions">';
        l_bal  number := l.total - l.paid_amount;

        procedure btn (p_event varchar2, p_label varchar2, p_hot boolean default false) is
        begin
            dbms_lob.append(l_html, '<a class="t-Button t-Button--stretch ka-btn-wa' || case when p_hot then ' t-Button--hot' end
                || '" target="_blank" rel="noopener" href="' || esc(wa_url(p_party_id, p_event)) || '">'
                || '<span class="t-Icon fa fa-whatsapp" aria-hidden="true"></span> <span class="t-Button-label">' || esc(p_label) || '</span></a>');
        end;
    begin
        if l.status in ('ENQUIRY', 'QUOTED') then
            btn('QUOTE', 'Send quote', l.status = 'ENQUIRY');
        end if;
        if l.status in ('CONFIRMED', 'PREPARING') then
            btn('CONFIRMED', 'Send confirmation');
            btn('REMINDER', 'Send reminder');
        end if;
        if l_bal > 0 and l.status not in ('CANCELLED') and l.total > 0 then
            btn('BALANCE', 'Ask for balance ' || money(l_bal));
        end if;
        if l.status = 'DELIVERED' then
            btn('THANKS', 'Send thank you');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end wa_actions_html;

    function upcoming_html (p_days in number default 7) return clob is
        l_html clob;
        l_n    pls_integer := 0;
    begin
        for r in (select party_id, party_no, contact_name, occasion, guests, event_date, ready_time, status,
                         total, paid_amount, close_mode
                    from ka_v_party_orders
                   where event_date between ka_ctx.today and ka_ctx.today + p_days
                     and status not in ('CANCELLED', 'DELIVERED')
                   order by event_date, ready_time) loop
            l_n := l_n + 1;
            if l_n = 1 then
                l_html := '<div class="ka-alerts">';
            end if;
            dbms_lob.append(l_html, '<div class="ka-alert-row"><div class="ka-alert-row__body"><a href="'
                || apex_page.get_url(p_page => 77, p_items => 'P77_PARTY_ID', p_values => r.party_id) || '"><strong>'
                || esc(case when r.event_date = ka_ctx.today then 'Today' when r.event_date = ka_ctx.today + 1 then 'Tomorrow'
                            else to_char(r.event_date, 'fmDy, DD Mon') end || ', ' || hhmi(r.ready_time)) || '</strong></a>'
                || '<p>' || esc(occasion_label(r.occasion) || case when r.guests is not null then ', ' || r.guests || ' guests' end
                || ' ' || unistr('\00B7') || ' ' || r.contact_name
                || case when r.total - r.paid_amount > 0 then ' ' || unistr('\00B7') || ' balance ' || money(r.total - r.paid_amount) end) || '</p></div>'
                || case when r.close_mode <> 'NONE' then '<span class="ka-ost ka-ost--cancelled"><span class="fa fa-lock" aria-hidden="true"></span> Kitchen closed</span>' end
                || '<span class="ka-ost ka-ost--' || lower(r.status) || '">' || esc(status_label(r.status)) || '</span></div>');
        end loop;
        if l_n > 0 then
            dbms_lob.append(l_html, '</div>');
        end if;
        return l_html;
    end upcoming_html;

    function prep_html (p_date in date) return clob is
        l_html  clob;
        l_party number := -1;
    begin
        for r in (select party_id, party_no, ready_time, occasion_label, guests, contact_name, item_name, qty_label, notes
                    from ka_v_party_prep
                   where event_date = trunc(p_date)
                   order by ready_time, party_id, sort_order, party_item_id) loop
            if l_party = -1 then
                l_html := '<h2 class="ka-section-title">Party orders</h2><div class="ka-prep">';
            end if;
            if r.party_id <> l_party then
                if l_party <> -1 then dbms_lob.append(l_html, '</div></section>'); end if;
                l_party := r.party_id;
                dbms_lob.append(l_html, '<section class="ka-prep__slot"><header class="ka-prep__head"><h3><a href="'
                    || apex_page.get_url(p_page => 77, p_items => 'P77_PARTY_ID', p_values => r.party_id) || '">'
                    || esc(r.occasion_label || case when r.guests is not null then ', ' || r.guests || ' guests' end) || '</a></h3><span>'
                    || esc('Ready by ' || hhmi(r.ready_time) || ' ' || unistr('\00B7') || ' ' || r.party_no || ', ' || r.contact_name) || '</span></header>'
                    || '<div class="ka-prep__rows"><div class="ka-prep__row ka-prep__row--head"><span>Dish</span><span>Quantity</span><span></span><span>Notes</span></div>');
            end if;
            dbms_lob.append(l_html, '<div class="ka-prep__row"><span class="ka-prep__dish">' || esc(r.item_name) || '</span>'
                || '<span class="ka-prep__big">' || esc(r.qty_label) || '</span><span></span>'
                || '<span class="ka-prep__muted">' || nvl(esc(r.notes), '-') || '</span></div>');
        end loop;
        if l_party <> -1 then
            dbms_lob.append(l_html, '</div></section></div>');
        end if;
        return l_html;
    end prep_html;

end ka_party;
/

-- -----------------------------------------------------------------------------
-- Read models for the party screens.
-- -----------------------------------------------------------------------------
create or replace view ka_v_party_list as
select p.party_id,
       p.kitchen_id,
       p.party_no,
       p.contact_name,
       p.contact_phone,
       p.occasion,
       ka_party.occasion_label(p.occasion)                        as occasion_label,
       p.event_date,
       p.ready_time,
       p.guests,
       p.service_type,
       p.venue,
       p.status,
       ka_party.status_label(p.status)                            as status_label,
       p.close_mode,
       p.total,
       p.paid_amount,
       p.total - p.paid_amount                                    as balance,
       ka_party.pay_label(p.total, p.paid_amount, p.advance_due)  as pay_label,
       (select count(*) from ka_v_party_items i where i.party_id = p.party_id) as dish_count
from ka_v_party_orders p;

-- Party dishes to cook per date (prep list): confirmed and cooking parties only.
create or replace view ka_v_party_prep as
select p.event_date,
       p.party_id,
       p.party_no,
       p.ready_time,
       ka_party.occasion_label(p.occasion) as occasion_label,
       p.guests,
       p.contact_name,
       i.item_name,
       i.qty,
       i.unit,
       ka_party.qty_text(i.qty) || ' ' || ka_party.unit_label(i.unit, i.qty) as qty_label,
       i.notes,
       i.sort_order,
       i.party_item_id
from ka_v_party_orders p
join ka_v_party_items i on i.party_id = p.party_id
where p.status in ('CONFIRMED', 'PREPARING');
