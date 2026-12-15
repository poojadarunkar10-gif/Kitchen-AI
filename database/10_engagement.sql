-- =============================================================================
-- Kitchen AI - 10 Engagement (Phase 4 receipt, Phase 5 M9-M11)
--
-- KA_ENGAGE
--   FR-7.6   order receipt: FSSAI number, and a GST break-up when the kitchen
--            has a GSTIN. ASSUMPTION (confirm with the CA): food prices are GST
--            inclusive at 5% (CGST 2.5% + SGST 2.5%, restaurant service without
--            ITC); the break-up is computed back from the order total.
--   M10      feedback: one rating per order, from the customer's order link or
--            recorded by staff. 4-5 stars -> Google review link; 1-3 -> owner
--            alert on Home until acknowledged.
--   M9       coupon usage report (the discount itself is applied by KA_ORDER).
--   M11      dashboard: KPIs, revenue trend, top dishes, slot and building,
--            payment split, Razorpay fees by who bore them, cash to collect,
--            repeat customers, coupon usage, share-link performance.
--
-- Customer order page: PUBLIC APEX page "my-order?p65_t=<token>". open_order()
-- validates the order token and sets G_KITCHEN_ID, exactly like the partner
-- page in 09_delivery.sql.
-- Charts are plain HTML/CSS: one saffron hue, value labels in ink, a hover /
-- focus tooltip on every mark, and a table view under each chart.
-- =============================================================================

create or replace package ka_engage authid definer as
    c_gst_rate constant number := 5;   -- percent, inclusive (see header)

    -- FR-7.6
    function receipt (p_order_id in number) return clob;

    -- Customer order page
    function open_order (p_token in varchar2) return number;
    function public_order (p_token in varchar2) return clob;
    function can_rate (p_token in varchar2) return varchar2;

    -- M10
    procedure submit_feedback (p_order_id in number, p_rating in number, p_comments in varchar2);
    procedure submit_public_feedback (p_token in varchar2, p_rating in number, p_comments in varchar2);
    procedure ack_feedback (p_feedback_id in number);
    function low_ratings return clob;                     -- Home alert (unacknowledged 1-3 stars)
    function low_rating_count return number;
    function feedback_summary (p_from in date, p_to in date) return clob;
    function feedback_list (p_from in date, p_to in date, p_filter in varchar2 default 'ALL') return clob;

    -- M11 (and the M9 coupon usage panel)
    function dashboard (p_from in date, p_to in date) return clob;
    -- Range pills -> dates: TODAY, 7D, 30D, MONTH, YEAR, CUSTOM.
    function range_from (p_range in varchar2, p_from in varchar2) return date;
    function range_to (p_range in varchar2, p_to in varchar2) return date;
end ka_engage;
/

create or replace package body ka_engage as

    c_live constant varchar2(60) := ',CONFIRMED,PREPARING,IN_ROUTE,DELIVERED,';
    nl     constant varchar2(1)  := chr(10);

    procedure fail (p_message in varchar2) is
    begin
        raise_application_error(-20500, p_message);
    end fail;

    function esc (p in varchar2) return varchar2 is
    begin
        return apex_escape.html(p);
    end esc;

    function money (p in number) return varchar2 is
    begin
        return unistr('\20B9') || case when nvl(p, 0) = trunc(nvl(p, 0)) then trim(to_char(nvl(p, 0), 'fm99G99G99G990', 'NLS_NUMERIC_CHARACTERS=''.,'''))
                                       else trim(to_char(p, 'fm99G99G99G990D00', 'NLS_NUMERIC_CHARACTERS=''.,''')) end;
    end money;

    function money2 (p in number) return varchar2 is
    begin
        return unistr('\20B9') || trim(to_char(nvl(p, 0), 'fm99G99G99G990D00', 'NLS_NUMERIC_CHARACTERS=''.,'''));
    end money2;

    -- compact money for axis labels: 1.2k, 3.4L
    function money_short (p in number) return varchar2 is
    begin
        return unistr('\20B9') || case
                   when p >= 100000 then rtrim(rtrim(to_char(p / 100000, 'fm9990D0', 'NLS_NUMERIC_CHARACTERS=''.,'''), '0'), '.') || 'L'
                   when p >= 1000   then rtrim(rtrim(to_char(p / 1000,   'fm9990D0', 'NLS_NUMERIC_CHARACTERS=''.,'''), '0'), '.') || 'k'
                   else to_char(round(p)) end;
    end money_short;

    function pct (p_part in number, p_whole in number) return varchar2 is
    begin
        if nvl(p_whole, 0) = 0 then
            return '0%';
        end if;
        return round(100 * p_part / p_whole) || '%';
    end pct;

    function stars (p_rating in number) return varchar2 is
    begin
        return '<span class="ka-stars" aria-label="' || p_rating || ' out of 5">'
            || rpad(unistr('\2605'), p_rating, unistr('\2605'))
            || '<span class="ka-stars__off">' || rpad(unistr('\2605'), 5 - p_rating, unistr('\2605')) || '</span></span>';
    end stars;

    function order_url (p_order_id in number) return varchar2 is
    begin
        return apex_page.get_url(p_page => 52, p_items => 'P52_ORDER_ID', p_values => p_order_id);
    end order_url;

    -- ------------------------------------------------------------------ chart pieces
    function tile (p_label in varchar2, p_value in varchar2, p_hint in varchar2 default null) return varchar2 is
    begin
        return '<div class="ka-tile"><span class="ka-tile__label">' || esc(p_label) || '</span>'
            || '<strong class="ka-tile__value">' || esc(p_value) || '</strong>'
            || case when p_hint is not null then '<span class="ka-tile__hint">' || esc(p_hint) || '</span>' end || '</div>';
    end tile;

    function panel_open (p_title in varchar2, p_sub in varchar2 default null, p_wide in boolean default false) return varchar2 is
    begin
        return '<section class="ka-panel' || case when p_wide then ' ka-panel--wide' end || '">'
            || '<header class="ka-panel__head"><h2 class="ka-panel__title">' || esc(p_title) || '</h2>'
            || case when p_sub is not null then '<p class="ka-panel__sub">' || esc(p_sub) || '</p>' end || '</header>';
    end panel_open;

    function no_data (p_text in varchar2) return varchar2 is
    begin
        return '<p class="ka-chart__empty">' || esc(p_text) || '</p>';
    end no_data;

    -- one ranked horizontal bar: label | track | value (value text in ink, never the bar colour)
    function hbar (p_label in varchar2, p_value in number, p_max in number, p_value_txt in varchar2,
                   p_tip in varchar2 default null) return varchar2 is
        l_w number := case when nvl(p_max, 0) = 0 then 0 else greatest(round(100 * p_value / p_max, 1), 1) end;
    begin
        return '<div class="ka-hbar" tabindex="0" data-tip="' || esc(nvl(p_tip, p_label || ': ' || p_value_txt)) || '">'
            || '<span class="ka-hbar__label">' || esc(p_label) || '</span>'
            || '<span class="ka-hbar__track"><span class="ka-hbar__fill" style="width:' || to_char(l_w, 'fm990D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || '%"></span></span>'
            || '<span class="ka-hbar__val">' || esc(p_value_txt) || '</span></div>';
    end hbar;

    -- ------------------------------------------------------------------ receipt
    function receipt (p_order_id in number) return clob is
        o      ka_v_order_list%rowtype;
        k      ka_v_kitchen%rowtype;
        l_html clob;
        l_taxable number;
        l_gst     number;
        l_cgst    number;
        l_paid_on date;
        l_ref     varchar2(60);
    begin
        select * into o from ka_v_order_list where order_id = p_order_id;
        select * into k from ka_v_kitchen;
        select max(verified_on), max(nvl(utr, rzp_payment_id)) into l_paid_on, l_ref
          from ka_v_payments where order_id = p_order_id and status = 'SUCCESS';

        l_html := '<article class="ka-receipt">'
            || '<header class="ka-receipt__head"><div><h2 class="ka-receipt__kitchen">' || esc(k.name) || '</h2>'
            || case when k.address is not null then '<p>' || esc(k.address) || case when k.city is not null then ', ' || esc(k.city) end
                    || case when k.pincode is not null then ' ' || esc(k.pincode) end || '</p>' end
            || '<p>Phone +91 ' || esc(k.mobile) || '</p>'
            || case when k.gstin is not null then '<p>GSTIN ' || esc(k.gstin) || '</p>' end
            || case when k.fssai_no is not null then '<p class="ka-receipt__fssai"><span class="ka-fssai">fssai</span> Lic. No. ' || esc(k.fssai_no) || '</p>' end
            || '</div><div class="ka-receipt__meta"><strong>' || case when k.gstin is not null then 'Tax invoice' else 'Receipt' end || '</strong>'
            || '<span>' || esc(o.order_no) || '</span>'
            || '<span>' || to_char(o.placed_on, 'DD Mon YYYY, HH:MI AM') || '</span></div></header>'
            || '<div class="ka-receipt__to"><span class="ka-muted">Billed to</span><strong>' || esc(nvl(o.customer_name, 'Customer')) || '</strong>'
            || case when o.flat_no is not null then '<span>' || esc(o.flat_no || ', ' || o.building_name || ', ' || o.society_name) || '</span>' end
            || '<span>' || esc(o.slot_name) || ' ' || unistr('\00B7') || ' ' || to_char(o.menu_date, 'fmDy DD Mon YYYY') || '</span></div>'
            || '<table class="ka-receipt__lines"><thead><tr><th scope="col">Item</th><th scope="col" class="u-tR">Qty</th>'
            || '<th scope="col" class="u-tR">Rate</th><th scope="col" class="u-tR">Amount</th></tr></thead><tbody>';
        for l in (select item_name, qty, price, packaging_charge, amount from ka_v_order_items
                   where order_id = p_order_id order by order_item_id) loop
            dbms_lob.append(l_html, '<tr><td>' || esc(l.item_name) || '</td><td class="u-tR">' || l.qty || '</td>'
                || '<td class="u-tR">' || money2(l.price) || '</td><td class="u-tR">' || money2(l.qty * l.price) || '</td></tr>');
        end loop;
        dbms_lob.append(l_html, '</tbody><tfoot>'
            || '<tr><td colspan="3">Items</td><td class="u-tR">' || money2(o.item_total) || '</td></tr>'
            || case when o.packaging_total > 0 then '<tr><td colspan="3">Packaging</td><td class="u-tR">' || money2(o.packaging_total) || '</td></tr>' end
            || case when o.delivery_charge > 0 then '<tr><td colspan="3">Delivery</td><td class="u-tR">' || money2(o.delivery_charge) || '</td></tr>' end
            || case when o.discount > 0 then '<tr><td colspan="3">Discount</td><td class="u-tR">-' || money2(o.discount) || '</td></tr>' end
            || case when o.online_fee > 0 then '<tr><td colspan="3">Online payment fee</td><td class="u-tR">' || money2(o.online_fee) || '</td></tr>' end
            || '<tr class="ka-receipt__total"><td colspan="3">Total</td><td class="u-tR">' || money2(o.total) || '</td></tr></tfoot></table>');

        if k.gstin is not null then
            l_taxable := round(o.total * 100 / (100 + c_gst_rate), 2);
            l_gst     := o.total - l_taxable;
            l_cgst    := round(l_gst / 2, 2);
            dbms_lob.append(l_html, '<table class="ka-receipt__gst"><caption>GST included in the total</caption><tbody>'
                || '<tr><td>Taxable value</td><td class="u-tR">' || money2(l_taxable) || '</td></tr>'
                || '<tr><td>CGST ' || to_char(c_gst_rate / 2, 'fm90D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || '%</td><td class="u-tR">' || money2(l_cgst) || '</td></tr>'
                || '<tr><td>SGST ' || to_char(c_gst_rate / 2, 'fm90D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || '%</td><td class="u-tR">' || money2(l_gst - l_cgst) || '</td></tr>'
                || '</tbody></table>');
        end if;

        dbms_lob.append(l_html, '<footer class="ka-receipt__foot"><span>' || esc(o.pay_label)
            || case when o.pay_mode is not null then ' ' || unistr('\00B7') || ' ' || case o.pay_mode when 'UPI' then 'UPI' when 'RZP' then 'Online' else 'Cash on delivery' end end
            || case when l_paid_on is not null then ' ' || unistr('\00B7') || ' ' || to_char(l_paid_on, 'DD Mon, HH:MI AM') end
            || case when l_ref is not null then ' ' || unistr('\00B7') || ' Ref ' || esc(l_ref) end || '</span>'
            || case when o.status in ('CANCELLED', 'EXPIRED') then '<strong class="ka-receipt__void">' || esc(o.status_label) || '</strong>' end
            || '<span class="ka-muted">Thank you for ordering from ' || esc(k.name) || '.</span></footer></article>');
        return l_html;
    exception
        when no_data_found then
            fail('Order not found.');
    end receipt;

    -- ------------------------------------------------------------------ customer order page
    function open_order (p_token in varchar2) return number is
        l_order   number;
        l_kitchen number;
        l_status  varchar2(12);
    begin
        if p_token is null or length(p_token) < 32 then
            fail('This order link is not valid.');
        end if;
        select o.order_id, o.kitchen_id, k.status into l_order, l_kitchen, l_status
          from ka_orders o join ka_kitchens k on k.kitchen_id = o.kitchen_id
         where o.public_token = p_token;
        if l_status in ('SUSPENDED', 'CANCELLED') then
            fail('This kitchen is not taking orders right now.');
        end if;
        if v('G_ROLE') is not null and nv('G_KITCHEN_ID') <> l_kitchen then
            fail('Sign out of Kitchen AI to open another kitchen''s order link.');
        end if;
        if nv('G_KITCHEN_ID') is null or nv('G_KITCHEN_ID') <> l_kitchen then
            apex_util.set_session_state('G_KITCHEN_ID', l_kitchen);
        end if;
        return l_order;
    exception
        when no_data_found then
            fail('This order link is not valid.');
    end open_order;

    function can_rate (p_token in varchar2) return varchar2 is
        l_order  number;
        l_status varchar2(20);
        l_n      number;
    begin
        l_order := open_order(p_token);
        select status into l_status from ka_v_orders where order_id = l_order;
        select count(*) into l_n from ka_v_feedback where order_id = l_order;
        return case when l_status = 'DELIVERED' and l_n = 0 then 'Y' else 'N' end;
    exception
        when others then
            return 'N';
    end can_rate;

    function public_order (p_token in varchar2) return clob is
        l_order  number := open_order(p_token);
        o        ka_v_order_list%rowtype;
        k        ka_v_kitchen%rowtype;
        l_fb     ka_v_feedback%rowtype;
        l_html   clob;
        l_step   pls_integer;
        l_upi    varchar2(4000);
        type t_steps is varray(5) of varchar2(20);
        l_steps  t_steps := t_steps('Placed', 'Confirmed', 'Preparing', 'On the way', 'Delivered');
    begin
        select * into o from ka_v_order_list where order_id = l_order;
        select * into k from ka_v_kitchen;
        begin
            select * into l_fb from ka_v_feedback where order_id = l_order;
        exception
            when no_data_found then null;
        end;

        l_step := case o.status when 'PENDING_PAYMENT' then 1 when 'PAYMENT_TO_VERIFY' then 1 when 'CONFIRMED' then 2
                                when 'PREPARING' then 3 when 'IN_ROUTE' then 4 when 'DELIVERED' then 5 else 0 end;

        l_html := '<div class="ka-my">'
            || '<header class="ka-my__brand"><span class="ka-logo__mark" aria-hidden="true">' || esc(upper(substr(k.name, 1, 1))) || '</span>'
            || '<div><strong>' || esc(k.name) || '</strong>' || case when k.tagline is not null then '<span class="ka-muted">' || esc(k.tagline) || '</span>' end
            || '</div><a class="ka-dp__call" href="tel:+91' || esc(k.mobile) || '"><span class="fa fa-phone" aria-hidden="true"></span> Call</a></header>'
            || '<section class="ka-my__status"><span class="ka-muted">Order ' || esc(o.display_no) || '</span>'
            || '<h1 class="ka-my__title">' || esc(case o.status
                                                     when 'PENDING_PAYMENT'   then 'Waiting for payment'
                                                     when 'PAYMENT_TO_VERIFY' then 'Checking your payment'
                                                     when 'IN_ROUTE'          then 'On the way to you'
                                                     else o.status_label end) || '</h1>'
            || '<p class="ka-muted">' || esc(o.slot_name) || ' ' || unistr('\00B7') || ' ' || to_char(o.menu_date, 'fmDay DD Mon') || '</p>';
        if l_step > 0 then
            dbms_lob.append(l_html, '<ol class="ka-track">');
            for i in 1 .. l_steps.count loop
                dbms_lob.append(l_html, '<li class="ka-track__step' || case when i < l_step then ' is-done' when i = l_step then ' is-current' end || '"'
                    || case when i = l_step then ' aria-current="step"' end || '><span class="ka-track__dot" aria-hidden="true"></span>'
                    || esc(l_steps(i)) || '</li>');
            end loop;
            dbms_lob.append(l_html, '</ol>');
        end if;
        if o.status = 'PENDING_PAYMENT' and o.pay_mode = 'UPI' then
            l_upi := ka_order.upi_link(l_order);
            dbms_lob.append(l_html, '<a class="ka-my__pay" href="' || esc(l_upi) || '">Pay ' || money(o.total) || ' by UPI</a>'
                || '<p class="ka-muted">Opens your UPI app. Your order is confirmed once the kitchen sees the payment.</p>');
        end if;
        if o.status in ('CANCELLED', 'EXPIRED') and o.cancel_reason is not null then
            dbms_lob.append(l_html, '<p class="ka-note">' || esc(o.cancel_reason) || '</p>');
        end if;
        dbms_lob.append(l_html, '</section>');

        -- feedback outcome (the form itself is the APEX region below this one)
        if l_fb.feedback_id is not null then
            dbms_lob.append(l_html, '<section class="ka-my__thanks"><p class="ka-my__stars">' || stars(l_fb.rating) || '</p>'
                || case when l_fb.rating >= 4 then
                        '<h2>Thank you!</h2><p>We are glad you enjoyed it.</p>'
                        || case when k.google_review_url is not null then
                               '<a class="ka-my__pay" href="' || esc(k.google_review_url) || '" target="_blank" rel="noopener">'
                               || '<span class="fa fa-star" aria-hidden="true"></span> Share it on Google</a>'
                               || '<p class="ka-muted">A short review helps a small kitchen a lot.</p>' end
                        else '<h2>Thank you for telling us</h2><p>We are sorry it was not great. The owner has your note and will get in touch.</p>' end
                || '</section>');
        end if;

        dbms_lob.append(l_html, receipt(l_order));
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end public_order;

    -- ------------------------------------------------------------------ feedback
    procedure submit_feedback (p_order_id in number, p_rating in number, p_comments in varchar2) is
        l_status   varchar2(20);
        l_customer number;
        l_url      varchar2(500);
        l_n        number;
    begin
        if p_rating is null or p_rating not in (1, 2, 3, 4, 5) then
            fail('Choose a rating from 1 to 5 stars.');
        end if;
        select status, customer_id into l_status, l_customer from ka_v_orders where order_id = p_order_id;
        if l_status <> 'DELIVERED' then
            fail('Feedback can be given once the order is delivered.');
        end if;
        select count(*) into l_n from ka_v_feedback where order_id = p_order_id;
        if l_n > 0 then
            fail('This order already has feedback. Thank you!');
        end if;
        select google_review_url into l_url from ka_v_kitchen;
        insert into ka_v_feedback (order_id, customer_id, rating, comments, review_link_sent, owner_alerted, ack)
        values (p_order_id, l_customer, p_rating, substr(trim(p_comments), 1, 1000),
                case when p_rating >= 4 and l_url is not null then 'Y' else 'N' end,
                case when p_rating <= 3 then 'Y' else 'N' end,
                case when p_rating <= 3 then 'N' else 'Y' end);
    exception
        when no_data_found then
            fail('Order not found.');
        when dup_val_on_index then
            fail('This order already has feedback. Thank you!');
    end submit_feedback;

    procedure submit_public_feedback (p_token in varchar2, p_rating in number, p_comments in varchar2) is
        l_order number := open_order(p_token);
    begin
        submit_feedback(l_order, p_rating, p_comments);
    end submit_public_feedback;

    procedure ack_feedback (p_feedback_id in number) is
    begin
        update ka_v_feedback set ack = 'Y' where feedback_id = p_feedback_id;
        if sql%rowcount = 0 then
            fail('Feedback not found.');
        end if;
    end ack_feedback;

    function low_rating_count return number is
        l_n number;
    begin
        select count(*) into l_n from ka_v_feedback where rating <= 3 and ack = 'N';
        return l_n;
    end low_rating_count;

    function low_ratings return clob is
        l_html clob := '<div class="ka-alerts">';
    begin
        for r in (select f.feedback_id, f.rating, f.comments, f.created_on, o.order_id, o.display_no, o.customer_name, o.wa_phone, o.items_text
                    from ka_v_feedback f join ka_v_order_list o on o.order_id = f.order_id
                   where f.rating <= 3 and f.ack = 'N'
                   order by f.created_on desc fetch first 5 rows only) loop
            dbms_lob.append(l_html, '<div class="ka-alert-row">'
                || stars(r.rating)
                || '<div class="ka-alert-row__body"><strong>' || esc(nvl(r.customer_name, 'Customer')) || '</strong> '
                || '<a href="' || order_url(r.order_id) || '">' || esc(r.display_no) || '</a>'
                || '<span class="ka-muted"> ' || unistr('\00B7') || ' ' || esc(r.items_text) || '</span>'
                || case when r.comments is not null then '<p>' || esc(r.comments) || '</p>' end || '</div>'
                || '<a class="t-Button t-Button--small" href="tel:+91' || esc(r.wa_phone) || '"><span class="fa fa-phone" aria-hidden="true"></span> Call</a>'
                || '<button type="button" class="t-Button t-Button--small js-act" data-act="ACK" data-id="' || r.feedback_id || '">Mark as handled</button>'
                || '</div>');
        end loop;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end low_ratings;

    function feedback_summary (p_from in date, p_to in date) return clob is
        l_html  clob := '<div class="ka-dash">';
        l_n     number; l_avg number; l_good number; l_low number;
        l_max   number;
        l_rows  pls_integer := 0;
        l_tbl   clob;
    begin
        select count(*), round(avg(f.rating), 1), count(case when f.rating >= 4 then 1 end), count(case when f.rating <= 3 then 1 end)
          into l_n, l_avg, l_good, l_low
          from ka_v_feedback f join ka_v_orders o on o.order_id = f.order_id
         where o.menu_date between p_from and p_to;
        dbms_lob.append(l_html, '<div class="ka-tiles">'
            || tile('Average rating', case when l_n = 0 then '-' else to_char(l_avg, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' / 5' end)
            || tile('Ratings', to_char(l_n))
            || tile('Happy (4-5 stars)', pct(l_good, l_n))
            || tile('Low (1-3 stars)', to_char(l_low), case when low_rating_count > 0 then low_rating_count || ' not handled yet' end)
            || '</div>');

        -- by dish: average rating of orders that contained the dish
        dbms_lob.append(l_html, panel_open('Rating by dish', 'Average rating of orders that had the dish'));
        l_tbl := '<details class="ka-tableview"><summary>Show as table</summary><table><thead><tr><th scope="col">Dish</th>'
              || '<th scope="col" class="u-tR">Average</th><th scope="col" class="u-tR">Ratings</th></tr></thead><tbody>';
        for r in (select oi.item_name, round(avg(f.rating), 1) avg_rating, count(*) n
                    from ka_v_feedback f
                    join ka_v_orders o       on o.order_id = f.order_id
                    join ka_v_order_items oi on oi.order_id = f.order_id
                   where o.menu_date between p_from and p_to
                   group by oi.item_name
                   order by avg_rating desc, n desc, oi.item_name fetch first 12 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.item_name, r.avg_rating, 5, to_char(r.avg_rating, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' (' || r.n || ')',
                r.item_name || ': ' || to_char(r.avg_rating, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' stars from ' || r.n || ' rating(s)'));
            dbms_lob.append(l_tbl, '<tr><td>' || esc(r.item_name) || '</td><td class="u-tR">' || to_char(r.avg_rating, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''')
                || '</td><td class="u-tR">' || r.n || '</td></tr>');
        end loop;
        if l_rows = 0 then
            dbms_lob.append(l_html, no_data('No ratings in this period.'));
        else
            dbms_lob.append(l_html, l_tbl || '</tbody></table></details>');
        end if;
        dbms_lob.append(l_html, '</section>');

        -- by day
        l_rows := 0;
        dbms_lob.append(l_html, panel_open('Rating by day', 'Average rating of each day''s orders'));
        l_tbl := '<details class="ka-tableview"><summary>Show as table</summary><table><thead><tr><th scope="col">Day</th>'
              || '<th scope="col" class="u-tR">Average</th><th scope="col" class="u-tR">Ratings</th></tr></thead><tbody>';
        for r in (select o.menu_date, round(avg(f.rating), 1) avg_rating, count(*) n
                    from ka_v_feedback f join ka_v_orders o on o.order_id = f.order_id
                   where o.menu_date between p_from and p_to
                   group by o.menu_date order by o.menu_date desc fetch first 14 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(to_char(r.menu_date, 'fmDy DD Mon'), r.avg_rating, 5,
                to_char(r.avg_rating, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' (' || r.n || ')'));
            dbms_lob.append(l_tbl, '<tr><td>' || to_char(r.menu_date, 'fmDy DD Mon') || '</td><td class="u-tR">'
                || to_char(r.avg_rating, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || '</td><td class="u-tR">' || r.n || '</td></tr>');
        end loop;
        if l_rows = 0 then
            dbms_lob.append(l_html, no_data('No ratings in this period.'));
        else
            dbms_lob.append(l_html, l_tbl || '</tbody></table></details>');
        end if;
        dbms_lob.append(l_html, '</section></div>');
        return l_html;
    end feedback_summary;

    function feedback_list (p_from in date, p_to in date, p_filter in varchar2 default 'ALL') return clob is
        l_html clob := '<div class="ka-fblist">';
        l_n    pls_integer := 0;
    begin
        for r in (select f.feedback_id, f.rating, f.comments, f.created_on, f.ack, f.review_link_sent,
                         o.order_id, o.display_no, o.customer_name, o.items_text, o.menu_date
                    from ka_v_feedback f join ka_v_order_list o on o.order_id = f.order_id
                   where o.menu_date between p_from and p_to
                     and (p_filter = 'ALL'
                          or (p_filter = 'LOW' and f.rating <= 3)
                          or (p_filter = 'OPEN' and f.rating <= 3 and f.ack = 'N')
                          or (p_filter = 'HIGH' and f.rating >= 4))
                   order by f.created_on desc fetch first 100 rows only) loop
            l_n := l_n + 1;
            dbms_lob.append(l_html, '<article class="ka-fb' || case when r.rating <= 3 and r.ack = 'N' then ' is-open' end || '">'
                || '<div class="ka-fb__top">' || stars(r.rating)
                || '<span class="ka-muted">' || to_char(r.created_on, 'fmDD Mon, HH:MI AM') || '</span></div>'
                || '<p class="ka-fb__who"><strong>' || esc(nvl(r.customer_name, 'Customer')) || '</strong> '
                || '<a href="' || order_url(r.order_id) || '">' || esc(r.display_no) || '</a></p>'
                || '<p class="ka-muted">' || esc(r.items_text) || '</p>'
                || case when r.comments is not null then '<blockquote class="ka-fb__quote">' || esc(r.comments) || '</blockquote>' end
                || '<div class="ka-fb__foot">'
                || case when r.review_link_sent = 'Y' then '<span class="ka-pay ka-pay--paid">Google review link shown</span>' end
                || case when r.rating <= 3 and r.ack = 'N' then
                        '<button type="button" class="t-Button t-Button--small js-act" data-act="ACK" data-id="' || r.feedback_id || '">Mark as handled</button>'
                        when r.rating <= 3 then '<span class="ka-pay ka-pay--muted">Handled</span>' end
                || '</div></article>');
        end loop;
        if l_n = 0 then
            dbms_lob.append(l_html, '<div class="ka-empty"><span class="fa fa-star-o" aria-hidden="true"></span>'
                || '<p>No feedback here yet. Customers rate their meal from the link in the delivered message.</p></div>');
        end if;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end feedback_list;

    -- ------------------------------------------------------------------ dashboard
    function range_from (p_range in varchar2, p_from in varchar2) return date is
        l_today date := ka_ctx.today;
    begin
        return case nvl(p_range, '7D')
                   when 'TODAY' then l_today
                   when '7D'    then l_today - 6
                   when '30D'   then l_today - 29
                   when 'MONTH' then trunc(l_today, 'MM')
                   when 'YEAR'  then trunc(l_today, 'YYYY')
                   else nvl(to_date(p_from, 'DD-MON-YYYY'), l_today - 6) end;
    end range_from;

    function range_to (p_range in varchar2, p_to in varchar2) return date is
    begin
        return case when nvl(p_range, '7D') = 'CUSTOM' then nvl(to_date(p_to, 'DD-MON-YYYY'), ka_ctx.today) else ka_ctx.today end;
    end range_to;

    function dashboard (p_from in date, p_to in date) return clob is
        l_html   clob := '<div class="ka-dash">';
        l_tbl    clob;
        l_orders number; l_rev number; l_disc number; l_cust number; l_repeat number; l_avg number; l_ratings number;
        l_cod_due number; l_unpaid number;
        l_max    number;
        l_rows   pls_integer;
        l_days   number := p_to - p_from + 1;
        l_mon    varchar2(1) := case when p_to - p_from + 1 > 62 then 'Y' else 'N' end;
        l_ticks  varchar2(400);
    begin
        if p_to < p_from then
            fail('The end date must be on or after the start date.');
        end if;

        -- KPIs --------------------------------------------------------------
        select count(*), nvl(sum(total), 0), nvl(sum(discount), 0), count(distinct customer_id),
               count(case when rn > 1 then 1 end)
          into l_orders, l_rev, l_disc, l_cust, l_repeat
          from (select o.total, o.discount, o.customer_id, o.menu_date,
                       row_number() over (partition by o.customer_id order by o.menu_date, o.placed_on, o.order_id) rn
                  from ka_v_orders o
                 where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   and o.menu_date <= p_to)
         where menu_date between p_from and p_to;
        select round(avg(f.rating), 1), count(*) into l_avg, l_ratings
          from ka_v_feedback f join ka_v_orders o on o.order_id = f.order_id
         where o.menu_date between p_from and p_to;
        select nvl(sum(case when pay_status = 'COD_DUE' and status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') then total end), 0),
               nvl(sum(case when status in ('PENDING_PAYMENT', 'PAYMENT_TO_VERIFY') then total end), 0)
          into l_cod_due, l_unpaid
          from ka_v_orders where menu_date between p_from and p_to;

        dbms_lob.append(l_html, '<div class="ka-tiles">'
            || tile('Revenue', money(l_rev), l_orders || ' order(s)')
            || tile('Average order', money(case when l_orders > 0 then round(l_rev / l_orders) else 0 end))
            || tile('Repeat orders', pct(l_repeat, l_orders), l_cust || ' customer(s)')
            || tile('Discounts given', money(l_disc))
            || tile('Cash to collect', money(l_cod_due), case when l_unpaid > 0 then money(l_unpaid) || ' still unpaid' end)
            || tile('Rating', case when l_ratings = 0 then '-' else to_char(l_avg, 'fm0D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || ' / 5' end,
                    case when l_ratings > 0 then l_ratings || ' rating(s)' end)
            || '</div><div class="ka-dash__grid">');

        -- Revenue trend (columns), skipped for a single day ------------------
        if l_days > 1 then
            dbms_lob.append(l_html, panel_open('Revenue ' || case when l_mon = 'Y' then 'by month' else 'by day' end,
                to_char(p_from, 'fmDD Mon YYYY') || ' to ' || to_char(p_to, 'fmDD Mon YYYY'), true));
            select max(rev) into l_max from (
                select sum(o.total) rev from ka_v_orders o
                 where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                 group by case when l_mon = 'Y' then trunc(o.menu_date, 'MM') else o.menu_date end);
            if nvl(l_max, 0) = 0 then
                dbms_lob.append(l_html, no_data('No confirmed orders in this period.'));
            else
                l_ticks := '<div class="ka-vchart__grid" aria-hidden="true"><span data-v="' || money_short(l_max) || '"></span>'
                        || '<span data-v="' || money_short(l_max / 2) || '"></span><span data-v="' || unistr('\20B9') || '0"></span></div>';
                dbms_lob.append(l_html, '<div class="ka-vchart" role="img" aria-label="Revenue '
                    || case when l_mon = 'Y' then 'by month' else 'by day' end || ', highest ' || money(l_max) || '. Table below.">'
                    || l_ticks || '<div class="ka-vchart__plot">');
                l_tbl := '<details class="ka-tableview"><summary>Show as table</summary><table><thead><tr><th scope="col">'
                      || case when l_mon = 'Y' then 'Month' else 'Day' end || '</th><th scope="col" class="u-tR">Orders</th>'
                      || '<th scope="col" class="u-tR">Revenue</th></tr></thead><tbody>';
                for r in (select d.bucket,
                                 count(o.order_id) n,
                                 nvl(sum(o.total), 0) rev
                            from (select case when l_mon = 'Y' then add_months(trunc(p_from, 'MM'), level - 1) else p_from + level - 1 end bucket
                                    from dual
                                 connect by level <= case when l_mon = 'Y' then months_between(trunc(p_to, 'MM'), trunc(p_from, 'MM')) + 1 else l_days end) d
                            left join ka_v_orders o
                              on o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                             and o.menu_date between p_from and p_to
                             and (case when l_mon = 'Y' then trunc(o.menu_date, 'MM') else o.menu_date end) = d.bucket
                           group by d.bucket order by d.bucket) loop
                    dbms_lob.append(l_html, '<div class="ka-vbar" tabindex="0" data-tip="'
                        || esc(to_char(r.bucket, case when l_mon = 'Y' then 'fmMon YYYY' else 'fmDy DD Mon' end) || ': ' || money(r.rev) || ', ' || r.n || ' order(s)') || '">'
                        || '<span class="ka-vbar__bar" style="height:' || to_char(round(100 * r.rev / l_max, 1), 'fm990D0', 'NLS_NUMERIC_CHARACTERS=''.,''') || '%"></span>'
                        || '<span class="ka-vbar__x">' || to_char(r.bucket, case when l_mon = 'Y' then 'Mon' else 'fmDD' end) || '</span></div>');
                    dbms_lob.append(l_tbl, '<tr><td>' || to_char(r.bucket, case when l_mon = 'Y' then 'fmMon YYYY' else 'fmDy DD Mon' end)
                        || '</td><td class="u-tR">' || r.n || '</td><td class="u-tR">' || money(r.rev) || '</td></tr>');
                end loop;
                dbms_lob.append(l_html, '</div></div>' || l_tbl || '</tbody></table></details>');
            end if;
            dbms_lob.append(l_html, '</section>');
        end if;

        -- Top dishes -----------------------------------------------------------
        dbms_lob.append(l_html, panel_open('Top dishes', 'Portions sold'));
        l_rows := 0; l_max := null;
        for r in (select oi.item_name, sum(oi.qty) qty, sum(oi.amount) amt, max(sum(oi.qty)) over () mx
                    from ka_v_order_items oi join ka_v_orders o on o.order_id = oi.order_id
                   where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                   group by oi.item_name order by qty desc, oi.item_name fetch first 8 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.item_name, r.qty, r.mx, to_char(r.qty), r.item_name || ': ' || r.qty || ' portion(s), ' || money(r.amt)));
        end loop;
        if l_rows = 0 then dbms_lob.append(l_html, no_data('No dishes sold in this period.')); end if;
        dbms_lob.append(l_html, '</section>');

        -- Orders by slot -------------------------------------------------------
        dbms_lob.append(l_html, panel_open('Orders by slot'));
        l_rows := 0;
        for r in (select s.name, count(o.order_id) n, nvl(sum(o.total), 0) rev, max(count(o.order_id)) over () mx
                    from ka_v_orders o join ka_v_slots s on s.slot_id = o.slot_id
                   where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                   group by s.name, s.sort_order order by s.sort_order) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.name, r.n, r.mx, to_char(r.n), r.name || ': ' || r.n || ' order(s), ' || money(r.rev)));
        end loop;
        if l_rows = 0 then dbms_lob.append(l_html, no_data('No orders in this period.')); end if;
        dbms_lob.append(l_html, '</section>');

        -- Orders by building ---------------------------------------------------
        dbms_lob.append(l_html, panel_open('Orders by building', 'Top 10'));
        l_rows := 0;
        for r in (select so.name || ' - ' || b.name label, count(o.order_id) n, nvl(sum(o.total), 0) rev, max(count(o.order_id)) over () mx
                    from ka_v_orders o join ka_v_buildings b on b.building_id = o.building_id
                    join ka_v_societies so on so.society_id = b.society_id
                   where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                   group by so.name, b.name order by n desc, label fetch first 10 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.label, r.n, r.mx, to_char(r.n), r.label || ': ' || r.n || ' order(s), ' || money(r.rev)));
        end loop;
        if l_rows = 0 then dbms_lob.append(l_html, no_data('No orders in this period.')); end if;
        dbms_lob.append(l_html, '</section>');

        -- Payments: split by mode, Razorpay fees by who bore them -------------
        dbms_lob.append(l_html, panel_open('Revenue by payment mode'));
        l_rows := 0;
        for r in (select case o.pay_mode when 'UPI' then 'UPI' when 'RZP' then 'Online (Razorpay)' when 'COD' then 'Cash on delivery' else 'Other' end label,
                         nvl(sum(o.total), 0) rev, count(*) n, max(nvl(sum(o.total), 0)) over () mx, sum(sum(o.total)) over () tot
                    from ka_v_orders o
                   where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                   group by o.pay_mode order by rev desc) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.label, r.rev, r.mx, money(r.rev) || ' ' || unistr('\00B7') || ' ' || pct(r.rev, r.tot),
                r.label || ': ' || money(r.rev) || ' from ' || r.n || ' order(s)'));
        end loop;
        if l_rows = 0 then dbms_lob.append(l_html, no_data('No payments in this period.')); end if;
        l_rows := 0;
        for r in (select nvl(p.fee_bearer, 'KITCHEN') bearer, nvl(sum(p.fee), 0) fee, count(*) n
                    from ka_v_payments p join ka_v_orders o on o.order_id = p.order_id
                   where p.pay_mode = 'RZP' and p.status in ('SUCCESS', 'REFUNDED') and o.menu_date between p_from and p_to
                   group by nvl(p.fee_bearer, 'KITCHEN') order by bearer) loop
            if l_rows = 0 then
                dbms_lob.append(l_html, '<dl class="ka-dl"><dt class="ka-dl__head">Razorpay fees</dt>');
            end if;
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, '<div><dt>Paid by ' || case r.bearer when 'CUSTOMER' then 'customers' else 'kitchen' end || '</dt>'
                || '<dd>' || money2(r.fee) || ' <span class="ka-muted">(' || r.n || ' payment(s))</span></dd></div>');
        end loop;
        if l_rows > 0 then dbms_lob.append(l_html, '</dl>'); end if;
        dbms_lob.append(l_html, '</section>');

        -- Coupon usage (M9) ----------------------------------------------------
        dbms_lob.append(l_html, panel_open('Coupon usage'));
        l_rows := 0;
        for r in (select c.code, count(*) n, sum(u.discount) disc, sum(o.total) rev, max(count(*)) over () mx
                    from ka_v_coupon_usage u
                    join ka_v_coupons c on c.coupon_id = u.coupon_id
                    join ka_v_orders o  on o.order_id = u.order_id
                   where o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED') and o.menu_date between p_from and p_to
                   group by c.code order by n desc, c.code fetch first 8 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_html, hbar(r.code, r.n, r.mx, r.n || ' ' || unistr('\00B7') || ' -' || money(r.disc),
                r.code || ': used ' || r.n || ' time(s), ' || money(r.disc) || ' off, ' || money(r.rev) || ' in orders'));
        end loop;
        if l_rows = 0 then dbms_lob.append(l_html, no_data('No coupons used in this period.')); end if;
        dbms_lob.append(l_html, '</section>');

        -- Share-link performance ----------------------------------------------
        dbms_lob.append(l_html, panel_open('Menu link performance', 'Opens, orders and revenue from each shared menu link', true));
        l_rows := 0;
        l_tbl := '<div class="ka-tablewrap"><table class="ka-table"><thead><tr><th scope="col">Link</th><th scope="col">Menu</th>'
              || '<th scope="col" class="u-tR">Opens</th><th scope="col" class="u-tR">Orders</th><th scope="col" class="u-tR">Conversion</th>'
              || '<th scope="col" class="u-tR">Revenue</th></tr></thead><tbody>';
        for r in (select l.label, l.menu_date, s.name slot_name, l.clicks,
                         count(o.order_id) n, nvl(sum(o.total), 0) rev
                    from ka_v_share_links l
                    left join ka_v_slots s on s.slot_id = l.slot_id
                    left join ka_v_orders o
                      on o.source_link_id = l.link_id
                     and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')
                   where nvl(l.menu_date, trunc(l.created_on)) between p_from and p_to
                   group by l.link_id, l.label, l.menu_date, s.name, l.clicks
                   order by rev desc, l.clicks desc fetch first 10 rows only) loop
            l_rows := l_rows + 1;
            dbms_lob.append(l_tbl, '<tr><td>' || esc(r.label) || '</td><td>' || esc(to_char(r.menu_date, 'fmDD Mon') || ' ' || r.slot_name) || '</td>'
                || '<td class="u-tR">' || r.clicks || '</td><td class="u-tR">' || r.n || '</td>'
                || '<td class="u-tR">' || case when r.clicks > 0 then pct(r.n, r.clicks) else '-' end || '</td>'
                || '<td class="u-tR">' || money(r.rev) || '</td></tr>');
        end loop;
        if l_rows = 0 then
            dbms_lob.append(l_html, no_data('No menu links shared in this period.'));
        else
            dbms_lob.append(l_html, l_tbl || '</tbody></table></div>');
        end if;
        dbms_lob.append(l_html, '</section></div></div>');
        return l_html;
    end dashboard;

end ka_engage;
/
