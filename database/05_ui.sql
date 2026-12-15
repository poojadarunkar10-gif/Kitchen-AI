-- =============================================================================
-- Kitchen AI - 05 UI fragments
-- HTML fragments for the dashboard and share preview. Rendered here (not in
-- page source) so they are testable from SQL and every value is escaped once.
-- CSS classes (ka-*) are defined in apex/.../static-files/css/kitchen-ai.css.
-- =============================================================================

create or replace package ka_ui authid definer as
    -- Greeting header for the Today page.
    function greeting return clob;
    -- KPI tiles for a date.
    function day_kpis (p_date in date) return clob;
    -- Go-live checklist (setup wizard progress, FR-1.5).
    function setup_checklist return clob;
    -- WhatsApp-style bubble preview of a post (WhatsApp *bold* / _italic_ markup).
    function wa_preview (p_text in clob) return clob;
    -- One-line summary of a date/slot on the Daily Menu page.
    function slot_summary (p_date in date, p_slot_id in number) return clob;
    -- Percentage helper for progress bars.
    function pct (p_part in number, p_total in number) return number deterministic;
end ka_ui;
/

create or replace package body ka_ui as
    function esc (p_text in varchar2) return varchar2 is
    begin
        return apex_escape.html(p_text);
    end esc;

    function money (p_amount in number) return varchar2 is
    begin
        return unistr('\20B9') || trim(to_char(nvl(p_amount, 0), 'fm99G99G99G990', 'NLS_NUMERIC_CHARACTERS=''.,'''));
    end money;

    function url (p_page in number, p_items in varchar2 default null, p_values in varchar2 default null) return varchar2 is
    begin
        return apex_page.get_url(p_page => p_page, p_items => p_items, p_values => p_values);
    end url;

    function pct (p_part in number, p_total in number) return number deterministic is
    begin
        return case when nvl(p_total, 0) = 0 then 0 else least(100, round(100 * nvl(p_part, 0) / p_total)) end;
    end pct;

    function greeting return clob is
        l_hour   number := to_number(to_char(ka_ctx.now, 'HH24'));
        l_name   varchar2(200) := regexp_substr(v('G_USER_NAME'), '^\S+');
        l_k      ka_v_kitchen%rowtype;
        l_status varchar2(200);
    begin
        select * into l_k from ka_v_kitchen;
        l_status := case l_k.status
                        when 'TRIAL'  then 'Trial - ' || l_k.plan_code || ' until ' || to_char(l_k.valid_till, 'fmDD Mon YYYY')
                        when 'ACTIVE' then initcap(l_k.plan_code) || ' plan - renews ' || to_char(l_k.valid_till, 'fmDD Mon YYYY')
                        when 'GRACE'  then 'Renewal due - grace period'
                        else initcap(l_k.status) end;
        return '<div class="ka-hello">'
            || '<div class="ka-hello__text">'
            || '<span class="ka-hello__eyebrow">' || esc(to_char(ka_ctx.now, 'fmDay, DD Month')) || '</span>'
            || '<h1 class="ka-hello__title">'
            || case when l_hour < 12 then 'Good morning' when l_hour < 17 then 'Good afternoon' else 'Good evening' end
            || case when l_name is not null then ', ' || esc(l_name) end || '</h1>'
            || '<p class="ka-hello__sub">' || esc(l_k.name) || '</p>'
            || '</div>'
            || '<span class="ka-chip ka-chip--' || lower(l_k.status) || '">' || esc(l_status) || '</span>'
            || '</div>';
    exception
        when no_data_found then
            return '<div class="ka-hello"><div class="ka-hello__text"><h1 class="ka-hello__title">Welcome to Kitchen AI</h1>'
                || '<p class="ka-hello__sub">You are signed in as a platform administrator.</p></div></div>';
    end greeting;

    function tile (p_label in varchar2, p_value in varchar2, p_hint in varchar2, p_icon in varchar2,
                   p_tone in varchar2 default 'brand') return varchar2 is
    begin
        return '<div class="ka-kpi ka-kpi--' || p_tone || '">'
            || '<span class="ka-kpi__icon fa ' || p_icon || '" aria-hidden="true"></span>'
            || '<span class="ka-kpi__label">' || esc(p_label) || '</span>'
            || '<span class="ka-kpi__value">' || esc(p_value) || '</span>'
            || '<span class="ka-kpi__hint">' || esc(p_hint) || '</span>'
            || '</div>';
    end tile;

    function day_kpis (p_date in date) return clob is
        l_orders   number; l_revenue number; l_to_verify number; l_cod number;
        l_planned  number; l_sold number; l_left number; l_items number;
    begin
        select count(case when status not in ('CANCELLED', 'EXPIRED') then 1 end),
               sum(case when status not in ('CANCELLED', 'EXPIRED', 'PENDING_PAYMENT') then total end),
               count(case when status = 'PAYMENT_TO_VERIFY' then 1 end),
               sum(case when pay_status = 'COD_DUE' then total end)
        into l_orders, l_revenue, l_to_verify, l_cod
        from ka_v_orders
        where menu_date = trunc(p_date);

        select count(*), sum(max_qty), sum(sold_qty),
               sum(case when live_status = 'OPEN' then remaining_qty end)
        into l_items, l_planned, l_sold, l_left
        from ka_v_daily_menu_live
        where menu_date = trunc(p_date);

        return '<div class="ka-kpis">'
            || tile('Orders', to_char(l_orders), case when l_to_verify > 0 then l_to_verify || ' payment(s) to verify'
                                                     else 'All payments clear' end, 'fa-receipt', 'brand')
            || tile('Revenue', money(l_revenue), case when l_cod > 0 then money(l_cod) || ' cash to collect'
                                                     else 'Confirmed orders' end, 'fa-wallet', 'green')
            || tile('Portions sold', nvl(l_sold, 0) || ' / ' || nvl(l_planned, 0),
                    pct(l_sold, l_planned) || '% of today''s menu', 'fa-cutlery', 'amber')
            || tile('Still available', to_char(nvl(l_left, 0)),
                    l_items || ' dish(es) on the menu', 'fa-clock-o', 'ink')
            || '</div>';
    end day_kpis;

    function setup_checklist return clob is
        type t_step is record (done boolean, title varchar2(100), hint varchar2(200), page number, owner_only boolean);
        type t_steps is table of t_step index by pls_integer;
        l_steps t_steps;
        l_done  pls_integer := 0;
        l_html  clob;
        l_k     ka_v_kitchen%rowtype;
        l_n     number;
        l_owner boolean := v('G_ROLE') = 'OWNER';

        procedure add (p_done boolean, p_title varchar2, p_hint varchar2, p_page number) is
            i pls_integer := l_steps.count + 1;
        begin
            l_steps(i).done := p_done; l_steps(i).title := p_title; l_steps(i).hint := p_hint; l_steps(i).page := p_page;
            if p_done then l_done := l_done + 1; end if;
        end;
    begin
        select * into l_k from ka_v_kitchen;
        add(l_k.fssai_no is not null and l_k.address is not null, 'Kitchen profile',
            'Name, address, FSSAI number and logo', 2);
        select count(*) into l_n from ka_v_slots where active = 'Y';
        add(l_n > 0, 'Meal slots', 'Breakfast, lunch, dinner with cut-off times', 3);
        select count(*) into l_n from ka_v_buildings where active = 'Y';
        add(l_n > 0, 'Delivery areas', 'Societies and buildings you deliver to', 5);
        select count(*) into l_n from ka_v_menu_items where active = 'Y';
        add(l_n >= 3, 'Menu items', 'At least 3 dishes with prices', 10);
        select count(*) into l_n from ka_v_kitchen_pay_config
         where (upi_enabled = 'Y' and upi_vpa is not null) or cod_enabled = 'Y' or rzp_enabled = 'Y';
        add(l_n > 0, 'Payment modes', 'UPI ID, Razorpay or cash on delivery', 32);
        select count(*) into l_n from ka_v_daily_menu where menu_date >= ka_ctx.today;
        add(l_n > 0, 'Plan a daily menu', 'Pick dishes and quantities for a slot', 20);
        select count(*) into l_n from ka_v_share_links;
        add(l_n > 0, 'Share your menu', 'Post it in your WhatsApp groups', 22);
        select count(*) into l_n from ka_v_orders;
        add(l_n > 0, 'Take a test order', 'Enter one order and follow it to Delivered', 51);

        if l_done = l_steps.count then
            return null;   -- fully set up: the region hides itself
        end if;

        l_html := '<div class="ka-setup">'
            || '<div class="ka-setup__head"><div><h2 class="ka-setup__title">Get ready to take orders</h2>'
            || '<p class="ka-setup__sub">' || l_done || ' of ' || l_steps.count || ' steps done</p></div>'
            || '<div class="ka-progress" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="'
            || pct(l_done, l_steps.count) || '"><span style="width:' || pct(l_done, l_steps.count) || '%"></span></div></div>'
            || '<ol class="ka-steps">';
        for i in 1 .. l_steps.count loop
            l_html := l_html || '<li class="ka-step' || case when l_steps(i).done then ' is-done' end || '">'
                || '<span class="ka-step__mark fa ' || case when l_steps(i).done then 'fa-check' else 'fa-circle-o' end
                || '" aria-hidden="true"></span>'
                || case when l_owner or l_steps(i).page in (10, 20, 22, 51)
                        then '<a class="ka-step__body" href="' || url(l_steps(i).page) || '">'
                        else '<span class="ka-step__body">' end
                || '<span class="ka-step__title">' || esc(l_steps(i).title) || '</span>'
                || '<span class="ka-step__hint">' || esc(l_steps(i).hint) || '</span>'
                || case when l_owner or l_steps(i).page in (10, 20, 22, 51) then '</a>' else '</span>' end
                || '</li>';
        end loop;
        return l_html || '</ol></div>';
    exception
        when no_data_found then
            return null;
    end setup_checklist;

    function slot_summary (p_date in date, p_slot_id in number) return clob is
        l_slot    ka_v_slots%rowtype;
        l_items   number; l_planned number; l_sold number; l_left number;
        l_closes  date;
        l_state   varchar2(10);
        l_label   varchar2(100);
    begin
        select * into l_slot from ka_v_slots where slot_id = p_slot_id;
        select count(*), nvl(sum(max_qty), 0), nvl(sum(sold_qty), 0),
               nvl(sum(case when live_status = 'OPEN' then remaining_qty end), 0)
        into l_items, l_planned, l_sold, l_left
        from ka_v_daily_menu_live
        where menu_date = trunc(p_date) and slot_id = p_slot_id;

        l_closes := trunc(p_date) + (to_number(substr(l_slot.cutoff_time, 1, 2)) * 60
                                   + to_number(substr(l_slot.cutoff_time, 4, 2))) / 1440;
        if l_items = 0 then
            l_state := 'empty';  l_label := 'Not planned';
        elsif l_closes <= ka_ctx.now then
            l_state := 'closed'; l_label := 'Orders closed';
        elsif l_left = 0 then
            l_state := 'sold_out'; l_label := 'Sold out';
        else
            l_state := 'open';   l_label := 'Open till ' || ltrim(to_char(l_closes, 'HH:MI AM'), '0');
        end if;

        return '<div class="ka-meta" style="padding:4px 2px 12px">'
            || '<div class="ka-meta__row"><span><span class="ka-status ka-status--' || l_state || '">' || esc(l_label)
            || '</span> &nbsp;' || l_items || ' dish(es) &middot; delivery '
            || esc(ltrim(to_char(to_date(l_slot.delivery_from, 'HH24:MI'), 'HH:MI AM'), '0')) || ' - '
            || esc(ltrim(to_char(to_date(l_slot.delivery_to, 'HH24:MI'), 'HH:MI AM'), '0')) || '</span>'
            || '<span><b>' || l_sold || '</b> of ' || l_planned || ' portions sold</span></div>'
            || '<div class="ka-progress"><span style="width:' || pct(l_sold, l_planned) || '%"></span></div>'
            || '</div>';
    exception
        when no_data_found then
            return '<p class="ka-pagehead__sub">Add a meal slot first in Kitchen Setup &rsaquo; Meal Slots.</p>';
    end slot_summary;

    function wa_preview (p_text in clob) return clob is
        l_html clob;
    begin
        if p_text is null then
            return '<div class="ka-wa ka-wa--empty"><span class="fa fa-comments" aria-hidden="true"></span>'
                || '<p>Choose a day and a group, then tap <b>Create post</b> to see the preview here.</p></div>';
        end if;
        l_html := apex_escape.html(p_text);
        -- WhatsApp formatting -> HTML (after escaping, so no markup can be injected).
        l_html := regexp_replace(l_html, '\*([^*' || chr(10) || ']+)\*', '<b>\1</b>');
        l_html := regexp_replace(l_html, '(^|[^[:alnum:]])_([^_' || chr(10) || ']+)_', '\1<i>\2</i>', 1, 0, 'm');
        l_html := regexp_replace(l_html, '(https://wa\.me/[^[:space:]<]+)', '<a href="\1" target="_blank" rel="noopener">\1</a>');
        l_html := replace(l_html, chr(10), '<br>');
        return '<div class="ka-wa"><div class="ka-wa__bubble">' || l_html
            || '<span class="ka-wa__time">' || to_char(ka_ctx.now, 'HH:MI AM') || '</span></div></div>';
    end wa_preview;
end ka_ui;
/
