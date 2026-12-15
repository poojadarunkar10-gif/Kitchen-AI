-- =============================================================================
-- Kitchen AI - 11 SaaS layer (Phase 6: M1 onboarding and subscription, M12 console)
--
-- KA_SAAS
--   FR-1.1/1.2  public sign-up: creates the kitchen (TRIAL), its owner login,
--               default payment settings, and a pending plan request.
--   FR-1.3      plans from KA_PLANS. Until Razorpay is connected the owner pays
--               the platform by UPI and enters the UTR; a super admin verifies it.
--               Razorpay will call mark_paid() from its webhook later.
--   FR-1.6      daily job: TRIAL/ACTIVE past valid_till -> GRACE; GRACE past the
--               grace days -> SUSPENDED (NON_PAYMENT). A paid renewal reactivates.
--               Owners of a kitchen suspended for non-payment can still sign in,
--               but only reach the subscription page.
--   FR-12.x     admin views and actions: kitchens, payments, invoices, usage,
--               suspend / reactivate / extend, support notes.
--
-- Settings live in KA_APP_SETTINGS (platform name, GSTIN, UPI ID, trial and
-- grace days). Admin code checks G_ROLE = SUPER_ADMIN itself, on top of page
-- authorization. Super-admin pages read the KA_ADM_* views (all kitchens).
-- =============================================================================

declare
    l_n number;
begin
    select count(*) into l_n from user_sequences where sequence_name = 'KA_INVOICE_SEQ';
    if l_n = 0 then
        execute immediate 'create sequence ka_invoice_seq start with 1 nocache';
    end if;
end;
/

merge into ka_app_settings s
using (select 'PLATFORM_NAME' name, 'AI Apex Studio' value from dual union all
       select 'PLATFORM_ADDRESS', null from dual union all
       select 'PLATFORM_GSTIN', null from dual union all
       select 'PLATFORM_EMAIL', null from dual union all
       select 'PLATFORM_PHONE', null from dual union all
       select 'PLATFORM_UPI_ID', null from dual union all
       select 'SAAS_GST_RATE', '18' from dual union all
       select 'TRIAL_DAYS', '14' from dual union all
       select 'GRACE_DAYS', '7' from dual) x
on (s.name = x.name)
when not matched then insert (name, value, updated_on) values (x.name, x.value, sysdate);
commit;

create or replace package ka_saas authid definer as
    -- settings
    function setting (p_name in varchar2, p_default in varchar2 default null) return varchar2;
    procedure set_setting (p_name in varchar2, p_value in varchar2);

    -- FR-1.1 / 1.2 (public)
    function pricing_html (p_cta_url in varchar2 default null) return clob;
    function signup (p_kitchen_name in varchar2, p_owner_name in varchar2, p_mobile in varchar2, p_email in varchar2,
                     p_address in varchar2, p_city in varchar2, p_pincode in varchar2, p_fssai in varchar2,
                     p_gstin in varchar2, p_plan_code in varchar2, p_password in varchar2) return number;

    -- Owner: account and renewal (current kitchen)
    function account_banner return varchar2;
    function account_card return clob;
    function open_request return number;
    function request_plan (p_plan_code in varchar2) return number;
    function pay_box (p_subscription_id in number) return clob;
    function platform_upi_link (p_subscription_id in number) return varchar2;
    procedure submit_reference (p_subscription_id in number, p_reference in varchar2);
    function kitchen_status return varchar2;
    function invoice (p_subscription_id in number) return clob;

    -- FR-1.6
    procedure daily_run;

    -- Super admin (FR-12)
    procedure mark_paid (p_subscription_id in number, p_method in varchar2, p_reference in varchar2,
                         p_paid_on in date default null);
    procedure reject_payment (p_subscription_id in number, p_reason in varchar2);
    function record_payment (p_kitchen_id in number, p_plan_code in varchar2, p_method in varchar2,
                             p_reference in varchar2) return number;
    procedure suspend (p_kitchen_id in number, p_reason in varchar2);
    procedure reactivate (p_kitchen_id in number);
    procedure extend (p_kitchen_id in number, p_days in number, p_note in varchar2);
    procedure add_note (p_kitchen_id in number, p_note in varchar2);
    function admin_summary return clob;
    function kitchen_detail (p_kitchen_id in number) return clob;
    function reminder_wa_url (p_kitchen_id in number) return varchar2;
    function status_label (p_status in varchar2) return varchar2 deterministic;
end ka_saas;
/

create or replace package body ka_saas as

    procedure fail (p_message in varchar2) is
    begin
        raise_application_error(-20600, p_message);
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

    function is_admin return boolean is
    begin
        -- APEX: only a signed-in super admin. Outside APEX (jobs, scripts): allowed.
        return sys_context('APEX$SESSION', 'APP_SESSION') is null or v('G_ROLE') = 'SUPER_ADMIN';
    end is_admin;

    procedure require_admin is
    begin
        if not is_admin then
            fail('Only a Kitchen AI administrator can do this.');
        end if;
    end require_admin;

    procedure audit (p_kitchen_id in number, p_action in varchar2, p_entity in varchar2, p_entity_id in varchar2, p_details in varchar2) is
    begin
        insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
        values (p_kitchen_id, ka_ctx.user_name, substr(p_action, 1, 30), substr(p_entity, 1, 40), substr(p_entity_id, 1, 40),
                substr(p_details, 1, 4000), ka_ctx.now);
    end audit;

    function status_label (p_status in varchar2) return varchar2 deterministic is
    begin
        return case p_status
                   when 'TRIAL' then 'Free trial' when 'ACTIVE' then 'Active' when 'GRACE' then 'Renewal due'
                   when 'SUSPENDED' then 'Paused' when 'CANCELLED' then 'Closed'
                   when 'PENDING' then 'Not paid yet' when 'TO_VERIFY' then 'Checking payment' when 'PAID' then 'Paid'
                   when 'FAILED' then 'Not received' when 'REFUNDED' then 'Refunded' when 'CANCELLED' then 'Cancelled'
                   else initcap(p_status) end;
    end status_label;

    -- ------------------------------------------------------------------ settings
    function setting (p_name in varchar2, p_default in varchar2 default null) return varchar2 is
        l_v varchar2(4000);
    begin
        select max(value) into l_v from ka_app_settings where name = upper(p_name);
        return coalesce(l_v, p_default);
    end setting;

    procedure set_setting (p_name in varchar2, p_value in varchar2) is
    begin
        require_admin;
        merge into ka_app_settings s
        using (select upper(p_name) name from dual) x on (s.name = x.name)
        when matched then update set s.value = trim(p_value), s.updated_on = sysdate
        when not matched then insert (name, value, updated_on) values (x.name, trim(p_value), sysdate);
    end set_setting;

    function trial_days return number is
    begin
        return nvl(to_number(setting('TRIAL_DAYS', '14') default 14 on conversion error), 14);
    end trial_days;

    function grace_days return number is
    begin
        return nvl(to_number(setting('GRACE_DAYS', '7') default 7 on conversion error), 7);
    end grace_days;

    -- ------------------------------------------------------------------ public
    function pricing_html (p_cta_url in varchar2 default null) return clob is
        l_html clob := '<div class="ka-plans">';
    begin
        for p in (select * from ka_plans where active = 'Y' order by sort_order) loop
            dbms_lob.append(l_html, '<article class="ka-plan' || case when p.plan_code = 'ANNUAL' then ' ka-plan--best' end || '">'
                || case when p.plan_code = 'ANNUAL' then '<span class="ka-plan__tag">Best value</span>' end
                || '<h3 class="ka-plan__name">' || esc(p.name) || '</h3>'
                || '<p class="ka-plan__price"><strong>' || money(p.price) || '</strong> <span>/ '
                || case p.duration_months when 12 then 'year' when 3 then 'quarter' when 1 then 'month' else p.duration_months || ' months' end
                || '</span></p>'
                || '<p class="ka-plan__desc">' || esc(p.description) || '</p>'
                || case when p.new_kitchens_only = 'Y' then '<p class="ka-muted">For new kitchens only.</p>' end
                || '<ul class="ka-plan__list"><li>Every feature included</li><li>Unlimited orders and customers</li><li>No commission on your sales</li></ul>'
                || case when p_cta_url is not null then
                       '<a class="ka-btn ' || case when p.plan_code = 'ANNUAL' then 'ka-btn--primary' else 'ka-btn--ghost' end
                       || ' ka-btn--block" href="' || p_cta_url || '">Start free trial</a>' end
                || '</article>');
        end loop;
        dbms_lob.append(l_html, '</div>');
        return l_html;
    end pricing_html;

    function make_slug (p_name in varchar2) return varchar2 is
        l_base varchar2(60) := substr(trim(both '-' from regexp_replace(lower(p_name), '[^a-z0-9]+', '-')), 1, 50);
        l_slug varchar2(60);
        l_n    number;
        i      pls_integer := 1;
    begin
        if l_base is null then
            l_base := 'kitchen';
        end if;
        l_slug := l_base;
        loop
            select count(*) into l_n from ka_kitchens where slug = l_slug;
            exit when l_n = 0;
            i := i + 1;
            l_slug := substr(l_base, 1, 55) || '-' || i;
        end loop;
        return l_slug;
    end make_slug;

    function signup (p_kitchen_name in varchar2, p_owner_name in varchar2, p_mobile in varchar2, p_email in varchar2,
                     p_address in varchar2, p_city in varchar2, p_pincode in varchar2, p_fssai in varchar2,
                     p_gstin in varchar2, p_plan_code in varchar2, p_password in varchar2) return number is
        l_kitchen number;
        l_email   varchar2(200) := lower(trim(p_email));
        l_mobile  varchar2(15)  := regexp_replace(p_mobile, '[^0-9]', '');
        l_gstin   varchar2(15)  := upper(trim(p_gstin));
        l_plan    ka_plans%rowtype;
        l_n       number;
        l_till    date := ka_ctx.today + trial_days;
        l_slug    varchar2(60);
    begin
        -- light abuse guard: a burst of sign-ups is refused for a while
        select count(*) into l_n from ka_kitchens where created_on > ka_ctx.now - 1/24;
        if l_n >= 20 then
            fail('Too many sign-ups right now. Please try again in an hour.');
        end if;
        if trim(p_kitchen_name) is null or trim(p_owner_name) is null then
            fail('Enter the kitchen name and your name.');
        end if;
        if length(l_mobile) = 12 and l_mobile like '91%' then
            l_mobile := substr(l_mobile, 3);
        end if;
        if not regexp_like(l_mobile, '^[6-9][0-9]{9}$') then
            fail('Enter a 10-digit mobile number.');
        end if;
        if not regexp_like(l_email, '^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$') then
            fail('Enter a valid email address.');
        end if;
        if p_pincode is not null and not regexp_like(trim(p_pincode), '^[1-9][0-9]{5}$') then
            fail('Enter a 6-digit PIN code.');
        end if;
        if not regexp_like(trim(p_fssai), '^[0-9]{14}$') then
            fail('Enter your 14-digit FSSAI licence or registration number.');
        end if;
        if l_gstin is not null and not regexp_like(l_gstin, '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$') then
            fail('The GSTIN does not look right. Leave it blank if you are not registered.');
        end if;
        select count(*) into l_n from ka_users where login = l_email;
        if l_n > 0 then
            fail('This email already has a Kitchen AI account. Sign in instead.');
        end if;
        begin
            select * into l_plan from ka_plans where plan_code = p_plan_code and active = 'Y';
        exception
            when no_data_found then
                fail('Choose a plan.');
        end;

        l_slug := make_slug(p_kitchen_name);
        insert into ka_kitchens (name, slug, owner_name, mobile, email, address, city, pincode, fssai_no, gstin,
                                 status, plan_code, valid_till, terms_version, terms_accepted_on)
        values (trim(p_kitchen_name), l_slug, trim(p_owner_name), l_mobile, l_email,
                trim(p_address), trim(p_city), trim(p_pincode), trim(p_fssai), l_gstin,
                'TRIAL', l_plan.plan_code, l_till,
                setting('TERMS_VERSION', '2026-12-10'), ka_ctx.now)   -- DPDP: consent record
        returning kitchen_id into l_kitchen;

        insert into ka_users (kitchen_id, name, login, mobile, role, must_change_pwd)
        values (l_kitchen, trim(p_owner_name), l_email, l_mobile, 'OWNER', 'N');
        ka_auth.set_password(l_email, p_password, 'N');   -- also checks password strength

        insert into ka_kitchen_pay_config (kitchen_id, upi_enabled, rzp_enabled, cod_enabled, default_mode)
        values (l_kitchen, 'N', 'N', 'Y', 'COD');
        insert into ka_kitchen_wa_config (kitchen_id, status) values (l_kitchen, 'NOT_CONNECTED');

        -- starter categories so the first dish can be added straight away; the owner can rename or remove them
        insert into ka_menu_categories (kitchen_id, name, sort_order)
        select l_kitchen, column_value, rownum * 10
          from table(sys.odcivarchar2list('Breakfast', 'Main course', 'Snacks', 'Sweets and Drinks'));

        insert into ka_kitchen_subscriptions (kitchen_id, plan_code, amount, period_from, period_to, status)
        values (l_kitchen, l_plan.plan_code, l_plan.price, l_till + 1, add_months(l_till + 1, l_plan.duration_months) - 1, 'PENDING');

        audit(l_kitchen, 'SIGNUP', 'KITCHEN', l_kitchen, 'Plan ' || l_plan.plan_code || ', trial till ' || to_char(l_till, 'DD-MON-YYYY'));
        return l_kitchen;
    end signup;

    -- ------------------------------------------------------------------ owner
    function kitchen_status return varchar2 is
        l_s varchar2(12);
    begin
        select status into l_s from ka_v_kitchen;
        return l_s;
    exception
        when no_data_found then
            return null;
    end kitchen_status;

    function account_banner return varchar2 is
        k      ka_v_kitchen%rowtype;
        l_left number;
    begin
        select * into k from ka_v_kitchen;
        l_left := trunc(k.valid_till) - ka_ctx.today;
        return case
            when k.status = 'SUSPENDED' then
                'Your kitchen is paused' || case when k.suspended_reason = 'NON_PAYMENT' then ' because the plan was not renewed. Renew to open it again.'
                                                 else '. Please contact Kitchen AI support.' end
            when k.status = 'GRACE' then
                'Your plan ended on ' || to_char(k.valid_till, 'fmDD Mon') || '. Renew by '
                || to_char(k.valid_till + grace_days, 'fmDD Mon') || ' to keep taking orders.'
            when k.status = 'TRIAL' and l_left <= 7 then
                'Your free trial ends ' || case when l_left <= 0 then 'today' when l_left = 1 then 'tomorrow' else 'in ' || l_left || ' days' end
                || '. Choose a plan to keep going.'
            when k.status = 'ACTIVE' and l_left <= 7 then
                'Your plan ends ' || case when l_left <= 0 then 'today' when l_left = 1 then 'tomorrow' else 'in ' || l_left || ' days' end
                || ' (' || to_char(k.valid_till, 'fmDD Mon') || '). Renew now so nothing stops.'
            end;
    exception
        when no_data_found then
            return null;
    end account_banner;

    function account_card return clob is
        k      ka_v_kitchen%rowtype;
        l_plan varchar2(60);
        l_wa   varchar2(15);
        l_left number;
    begin
        select * into k from ka_v_kitchen;
        select max(name) into l_plan from ka_plans where plan_code = k.plan_code;
        select max(status) into l_wa from ka_v_kitchen_wa_config;
        l_left := trunc(k.valid_till) - ka_ctx.today;
        return '<div class="ka-tiles">'
            || '<div class="ka-tile"><span class="ka-tile__label">Status</span><strong class="ka-tile__value">' || esc(status_label(k.status)) || '</strong>'
            || '<span class="ka-tile__hint">' || esc(l_plan) || ' plan</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">' || case when k.status = 'TRIAL' then 'Trial ends' else 'Paid till' end || '</span>'
            || '<strong class="ka-tile__value">' || to_char(k.valid_till, 'fmDD Mon YYYY') || '</strong>'
            || '<span class="ka-tile__hint">' || case when l_left >= 0 then l_left || ' day(s) left' else 'ended ' || abs(l_left) || ' day(s) ago' end || '</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">WhatsApp</span><strong class="ka-tile__value">'
            || case when l_wa = 'CONNECTED' then 'Connected' else 'Not connected' end || '</strong>'
            || '<span class="ka-tile__hint">' || case when l_wa = 'CONNECTED' then 'Orders arrive on WhatsApp' else 'Coming soon: connect your number' end || '</span></div>'
            || '</div>';
    end account_card;

    function open_request return number is
        l_id number;
    begin
        select max(subscription_id) into l_id from ka_v_kitchen_subscriptions where status in ('PENDING', 'TO_VERIFY');
        return l_id;
    end open_request;

    function request_plan (p_plan_code in varchar2) return number is
        l_plan  ka_plans%rowtype;
        k       ka_v_kitchen%rowtype;
        l_paid  number;
        l_id    number;
        l_from  date;
    begin
        select * into k from ka_v_kitchen;
        select * into l_plan from ka_plans where plan_code = p_plan_code and active = 'Y';
        select count(*) into l_paid from ka_v_kitchen_subscriptions where status = 'PAID';
        if l_plan.new_kitchens_only = 'Y' and l_paid > 0 then
            fail('The ' || l_plan.name || ' plan is for new kitchens. Choose Quarterly or Annual.');
        end if;
        select max(subscription_id) into l_id from ka_v_kitchen_subscriptions where status = 'TO_VERIFY';
        if l_id is not null then
            fail('We are still checking your last payment. You can change plans once it is confirmed.');
        end if;
        update ka_v_kitchen_subscriptions set status = 'CANCELLED' where status = 'PENDING';
        l_from := greatest(ka_ctx.today, trunc(k.valid_till) + 1);
        insert into ka_v_kitchen_subscriptions (plan_code, amount, period_from, period_to, status)
        values (l_plan.plan_code, l_plan.price, l_from, add_months(l_from, l_plan.duration_months) - 1, 'PENDING')
        returning subscription_id into l_id;
        return l_id;
    exception
        when no_data_found then
            fail('Choose a plan.');
    end request_plan;

    function platform_upi_link (p_subscription_id in number) return varchar2 is
        s       ka_v_kitchen_subscriptions%rowtype;
        l_vpa   varchar2(200) := setting('PLATFORM_UPI_ID');
        l_slug  varchar2(60);
    begin
        if l_vpa is null then
            return null;
        end if;
        select * into s from ka_v_kitchen_subscriptions where subscription_id = p_subscription_id;
        select slug into l_slug from ka_v_kitchen;
        return 'upi://pay?pa=' || utl_url.escape(l_vpa, true) || '&pn=' || utl_url.escape(setting('PLATFORM_NAME', 'Kitchen AI'), true)
            || '&am=' || to_char(s.amount, 'fm999999990D00', 'NLS_NUMERIC_CHARACTERS=''.,''') || '&cu=INR'
            || '&tn=' || utl_url.escape('Kitchen AI ' || s.plan_code || ' ' || l_slug, true);
    exception
        when no_data_found then
            return null;
    end platform_upi_link;

    function pay_box (p_subscription_id in number) return clob is
        s     ka_v_kitchen_subscriptions%rowtype;
        l_pl  varchar2(60);
    begin
        select * into s from ka_v_kitchen_subscriptions where subscription_id = p_subscription_id;
        select name into l_pl from ka_plans where plan_code = s.plan_code;
        return '<div class="ka-paybox"><div class="ka-paybox__amt"><span class="ka-muted">' || esc(l_pl) || ' plan</span>'
            || '<strong>' || money(s.amount) || '</strong>'
            || '<span class="ka-muted">' || to_char(s.period_from, 'fmDD Mon YYYY') || ' to ' || to_char(s.period_to, 'fmDD Mon YYYY') || '</span></div>'
            || case when s.status = 'PENDING' and s.notes like 'Not received%' then
                    '<p class="ka-note ka-note--bad">' || esc(s.notes) || '. Please check and enter the correct reference.</p>' end
            || case when s.status = 'TO_VERIFY' then
                    '<p class="ka-note ka-note--warn">We are checking your payment (reference ' || esc(s.reference)
                    || '). Your plan starts as soon as it is confirmed, usually within a working day.</p>'
                    when setting('PLATFORM_UPI_ID') is null then
                    '<p class="ka-note">Online payment is being set up. The Kitchen AI team will share payment details with you; you can enter the payment reference here once paid.</p>'
                    else '<p class="ka-muted">Scan the QR with any UPI app, or tap Pay on your phone. Then enter the UTR / reference number below.</p>' end
            || '</div>';
    exception
        when no_data_found then
            return null;
    end pay_box;

    procedure submit_reference (p_subscription_id in number, p_reference in varchar2) is
        l_ref varchar2(60) := upper(trim(p_reference));
    begin
        if l_ref is null or length(l_ref) < 6 then
            fail('Enter the UTR or reference number from your payment (at least 6 characters).');
        end if;
        update ka_v_kitchen_subscriptions
           set status = 'TO_VERIFY', reference = l_ref, pay_method = nvl(pay_method, 'UPI')
         where subscription_id = p_subscription_id and status = 'PENDING';
        if sql%rowcount = 0 then
            fail('This payment request is no longer open. Refresh the page.');
        end if;
        audit(ka_ctx.kitchen_id, 'PAYMENT_SUBMITTED', 'SUBSCRIPTION', p_subscription_id, 'Ref ' || l_ref);
    end submit_reference;

    function invoice (p_subscription_id in number) return clob is
        s       ka_kitchen_subscriptions%rowtype;
        k       ka_kitchens%rowtype;
        l_plan  ka_plans%rowtype;
        l_rate  number := nvl(to_number(setting('SAAS_GST_RATE', '18') default 18 on conversion error), 18);
        l_gstin varchar2(20) := setting('PLATFORM_GSTIN');
        l_tax   number; l_base number;
        l_html  clob;
    begin
        select * into s from ka_kitchen_subscriptions where subscription_id = p_subscription_id;
        if not is_admin and (ka_ctx.kitchen_id is null or s.kitchen_id <> ka_ctx.kitchen_id) then
            fail('Invoice not found.');
        end if;
        if s.status <> 'PAID' then
            fail('An invoice is issued once the payment is confirmed.');
        end if;
        select * into k from ka_kitchens where kitchen_id = s.kitchen_id;
        select * into l_plan from ka_plans where plan_code = s.plan_code;
        l_html := '<article class="ka-receipt">'
            || '<header class="ka-receipt__head"><div><h2 class="ka-receipt__kitchen">' || esc(setting('PLATFORM_NAME', 'Kitchen AI')) || '</h2>'
            || case when setting('PLATFORM_ADDRESS') is not null then '<p>' || esc(setting('PLATFORM_ADDRESS')) || '</p>' end
            || case when setting('PLATFORM_EMAIL') is not null then '<p>' || esc(setting('PLATFORM_EMAIL')) || '</p>' end
            || case when l_gstin is not null then '<p>GSTIN ' || esc(l_gstin) || '</p>' end
            || '</div><div class="ka-receipt__meta"><strong>' || case when l_gstin is not null then 'Tax invoice' else 'Invoice' end || '</strong>'
            || '<span>' || esc(s.invoice_no) || '</span><span>' || to_char(s.paid_on, 'DD Mon YYYY') || '</span></div></header>'
            || '<div class="ka-receipt__to"><span class="ka-muted">Billed to</span><strong>' || esc(k.name) || '</strong>'
            || '<span>' || esc(k.owner_name) || '</span>'
            || case when k.address is not null then '<span>' || esc(k.address || case when k.city is not null then ', ' || k.city end) || '</span>' end
            || case when k.gstin is not null then '<span>GSTIN ' || esc(k.gstin) || '</span>' end || '</div>'
            || '<table class="ka-receipt__lines"><thead><tr><th scope="col">Description</th><th scope="col" class="u-tR">Amount</th></tr></thead><tbody>'
            || '<tr><td>Kitchen AI ' || esc(l_plan.name) || ' plan, ' || to_char(s.period_from, 'DD Mon YYYY') || ' to ' || to_char(s.period_to, 'DD Mon YYYY')
            || '</td><td class="u-tR">' || money2(s.amount) || '</td></tr></tbody><tfoot>'
            || '<tr class="ka-receipt__total"><td>Total</td><td class="u-tR">' || money2(s.amount) || '</td></tr></tfoot></table>';
        if l_gstin is not null then
            l_base := round(s.amount * 100 / (100 + l_rate), 2);
            l_tax  := s.amount - l_base;
            dbms_lob.append(l_html, '<table class="ka-receipt__gst"><caption>GST included in the total (SAC 998314)</caption><tbody>'
                || '<tr><td>Taxable value</td><td class="u-tR">' || money2(l_base) || '</td></tr>'
                || '<tr><td>GST ' || l_rate || '%</td><td class="u-tR">' || money2(l_tax) || '</td></tr></tbody></table>');
        end if;
        dbms_lob.append(l_html, '<footer class="ka-receipt__foot"><span>Paid by ' || esc(case nvl(s.pay_method, 'UPI') when 'UPI' then 'UPI' when 'BANK' then 'bank transfer' when 'CASH' then 'cash' when 'RAZORPAY' then 'Razorpay' else lower(s.pay_method) end)
            || case when s.reference is not null then ' ' || unistr('\00B7') || ' Ref ' || esc(s.reference) end || '</span>'
            || '<span class="ka-muted">Thank you for choosing Kitchen AI.</span></footer></article>');
        return l_html;
    exception
        when no_data_found then
            fail('Invoice not found.');
    end invoice;

    -- ------------------------------------------------------------------ lifecycle
    procedure daily_run is
        l_today date := ka_ctx.today;
        l_grace number := grace_days;
    begin
        for k in (select kitchen_id, status, valid_till from ka_kitchens
                   where status in ('TRIAL', 'ACTIVE', 'GRACE') for update skip locked) loop
            if k.status in ('TRIAL', 'ACTIVE') and trunc(k.valid_till) < l_today then
                update ka_kitchens set status = 'GRACE' where kitchen_id = k.kitchen_id;
                audit(k.kitchen_id, 'STATUS_GRACE', 'KITCHEN', k.kitchen_id, 'Plan ended ' || to_char(k.valid_till, 'DD-MON-YYYY'));
            elsif k.status = 'GRACE' and trunc(k.valid_till) + l_grace < l_today then
                update ka_kitchens set status = 'SUSPENDED', suspended_reason = 'NON_PAYMENT' where kitchen_id = k.kitchen_id;
                audit(k.kitchen_id, 'STATUS_SUSPENDED', 'KITCHEN', k.kitchen_id, 'Not renewed within ' || l_grace || ' days');
            elsif trunc(k.valid_till) - l_today in (7, 3, 1) then
                audit(k.kitchen_id, 'RENEWAL_REMINDER', 'KITCHEN', k.kitchen_id, (trunc(k.valid_till) - l_today) || ' day(s) left');
            end if;
        end loop;
        commit;
    end daily_run;

    -- ------------------------------------------------------------------ admin actions
    procedure mark_paid (p_subscription_id in number, p_method in varchar2, p_reference in varchar2,
                         p_paid_on in date default null) is
        s       ka_kitchen_subscriptions%rowtype;
        l_plan  ka_plans%rowtype;
        l_till  date;
        l_from  date;
        l_inv   varchar2(30);
    begin
        require_admin;
        select * into s from ka_kitchen_subscriptions where subscription_id = p_subscription_id for update;
        if s.status not in ('PENDING', 'TO_VERIFY') then
            fail('This payment is already ' || lower(status_label(s.status)) || '.');
        end if;
        select * into l_plan from ka_plans where plan_code = s.plan_code;
        select valid_till into l_till from ka_kitchens where kitchen_id = s.kitchen_id for update;
        -- the new period starts after the current one, or today if it has lapsed
        l_from := greatest(nvl(trunc(p_paid_on), ka_ctx.today), trunc(l_till) + 1);
        l_inv  := 'KA/' || to_char(ka_ctx.today, 'YYYY') || '/' || lpad(ka_invoice_seq.nextval, 4, '0');
        update ka_kitchen_subscriptions
           set status = 'PAID', paid_on = nvl(trunc(p_paid_on), ka_ctx.today), invoice_no = l_inv,
               pay_method = upper(nvl(p_method, nvl(pay_method, 'UPI'))), reference = nvl(upper(trim(p_reference)), reference),
               period_from = l_from, period_to = add_months(l_from, l_plan.duration_months) - 1
         where subscription_id = p_subscription_id;
        update ka_kitchens
           set status = 'ACTIVE', suspended_reason = null, plan_code = l_plan.plan_code,
               valid_till = add_months(l_from, l_plan.duration_months) - 1
         where kitchen_id = s.kitchen_id;
        audit(s.kitchen_id, 'PAYMENT_CONFIRMED', 'SUBSCRIPTION', p_subscription_id, l_inv || ' ' || l_plan.plan_code || ' ' || s.amount);
    exception
        when no_data_found then
            fail('Payment not found.');
    end mark_paid;

    procedure reject_payment (p_subscription_id in number, p_reason in varchar2) is
        l_kitchen number;
    begin
        require_admin;
        if trim(p_reason) is null then
            fail('Give a reason so the kitchen knows what to fix.');
        end if;
        update ka_kitchen_subscriptions
           set status = 'PENDING', notes = substr('Not received: ' || trim(p_reason), 1, 400), reference = null
         where subscription_id = p_subscription_id and status = 'TO_VERIFY'
        returning kitchen_id into l_kitchen;
        if sql%rowcount = 0 then
            fail('Only a payment being checked can be rejected.');
        end if;
        audit(l_kitchen, 'PAYMENT_REJECTED', 'SUBSCRIPTION', p_subscription_id, p_reason);
    end reject_payment;

    function record_payment (p_kitchen_id in number, p_plan_code in varchar2, p_method in varchar2,
                             p_reference in varchar2) return number is
        l_plan ka_plans%rowtype;
        l_id   number;
    begin
        require_admin;
        select * into l_plan from ka_plans where plan_code = p_plan_code;
        update ka_kitchen_subscriptions set status = 'CANCELLED'
         where kitchen_id = p_kitchen_id and status = 'PENDING';
        insert into ka_kitchen_subscriptions (kitchen_id, plan_code, amount, period_from, period_to, status, pay_method, reference)
        values (p_kitchen_id, l_plan.plan_code, l_plan.price, ka_ctx.today, add_months(ka_ctx.today, l_plan.duration_months) - 1,
                'TO_VERIFY', upper(p_method), upper(trim(p_reference)))
        returning subscription_id into l_id;
        mark_paid(l_id, p_method, p_reference);
        return l_id;
    exception
        when no_data_found then
            fail('Choose a plan.');
    end record_payment;

    procedure suspend (p_kitchen_id in number, p_reason in varchar2) is
    begin
        require_admin;
        if trim(p_reason) is null then
            fail('Give a reason for pausing this kitchen.');
        end if;
        update ka_kitchens set status = 'SUSPENDED', suspended_reason = 'ADMIN'
         where kitchen_id = p_kitchen_id and status <> 'CANCELLED';
        if sql%rowcount = 0 then
            fail('Kitchen not found.');
        end if;
        add_note(p_kitchen_id, 'Paused: ' || p_reason);
        audit(p_kitchen_id, 'STATUS_SUSPENDED', 'KITCHEN', p_kitchen_id, 'By admin: ' || p_reason);
    end suspend;

    procedure reactivate (p_kitchen_id in number) is
        l_till date;
        l_paid number;
    begin
        require_admin;
        select valid_till into l_till from ka_kitchens where kitchen_id = p_kitchen_id for update;
        select count(*) into l_paid from ka_kitchen_subscriptions where kitchen_id = p_kitchen_id and status = 'PAID';
        update ka_kitchens
           set status = case when trunc(l_till) >= ka_ctx.today then case when l_paid > 0 then 'ACTIVE' else 'TRIAL' end
                             else 'GRACE' end,
               suspended_reason = null
         where kitchen_id = p_kitchen_id;
        audit(p_kitchen_id, 'STATUS_REACTIVATED', 'KITCHEN', p_kitchen_id, null);
    exception
        when no_data_found then
            fail('Kitchen not found.');
    end reactivate;

    procedure extend (p_kitchen_id in number, p_days in number, p_note in varchar2) is
    begin
        require_admin;
        if p_days is null or p_days not between 1 and 366 then
            fail('Extend by 1 to 366 days.');
        end if;
        update ka_kitchens
           set valid_till = greatest(trunc(valid_till), ka_ctx.today) + p_days,
               status = case when status in ('GRACE', 'SUSPENDED') and nvl(suspended_reason, 'NON_PAYMENT') = 'NON_PAYMENT'
                             then case when exists (select 1 from ka_kitchen_subscriptions s where s.kitchen_id = p_kitchen_id and s.status = 'PAID')
                                       then 'ACTIVE' else 'TRIAL' end
                             else status end,
               suspended_reason = case when suspended_reason = 'NON_PAYMENT' then null else suspended_reason end
         where kitchen_id = p_kitchen_id;
        if sql%rowcount = 0 then
            fail('Kitchen not found.');
        end if;
        add_note(p_kitchen_id, 'Extended by ' || p_days || ' day(s)' || case when trim(p_note) is not null then ': ' || trim(p_note) end);
        audit(p_kitchen_id, 'EXTENDED', 'KITCHEN', p_kitchen_id, p_days || ' days. ' || p_note);
    end extend;

    procedure add_note (p_kitchen_id in number, p_note in varchar2) is
    begin
        require_admin;
        if trim(p_note) is null then
            fail('Write a note first.');
        end if;
        insert into ka_support_notes (kitchen_id, note) values (p_kitchen_id, substr(trim(p_note), 1, 2000));
    end add_note;

    function reminder_wa_url (p_kitchen_id in number) return varchar2 is
        k ka_kitchens%rowtype;
    begin
        require_admin;
        select * into k from ka_kitchens where kitchen_id = p_kitchen_id;
        return 'https://wa.me/91' || k.mobile || '?text=' || utl_url.escape(
            'Hi ' || k.owner_name || ', this is the Kitchen AI team. '
            || case when k.status = 'TRIAL' then 'Your free trial for ' || k.name || ' ends on ' || to_char(k.valid_till, 'fmDD Mon') || '.'
                    when k.status in ('GRACE', 'SUSPENDED') then 'The plan for ' || k.name || ' ended on ' || to_char(k.valid_till, 'fmDD Mon') || '.'
                    else 'The plan for ' || k.name || ' renews on ' || to_char(k.valid_till, 'fmDD Mon') || '.' end
            || ' You can renew from Kitchen AI > Subscription. Reply here if you need any help.', true, 'AL32UTF8');
    exception
        when no_data_found then
            fail('Kitchen not found.');
    end reminder_wa_url;

    function admin_summary return clob is
        l_html clob;
        l_total number; l_trial number; l_active number; l_grace number; l_susp number;
        l_month number; l_year number; l_verify number; l_due number;
    begin
        require_admin;
        select count(*), count(case when status = 'TRIAL' then 1 end), count(case when status = 'ACTIVE' then 1 end),
               count(case when status = 'GRACE' then 1 end), count(case when status = 'SUSPENDED' then 1 end),
               count(case when status in ('TRIAL', 'ACTIVE', 'GRACE') and trunc(valid_till) between ka_ctx.today and ka_ctx.today + 14 then 1 end)
          into l_total, l_trial, l_active, l_grace, l_susp, l_due
          from ka_kitchens where status <> 'CANCELLED';
        select nvl(sum(case when paid_on >= trunc(ka_ctx.today, 'MM') then amount end), 0),
               nvl(sum(case when paid_on >= trunc(ka_ctx.today, 'YYYY') then amount end), 0),
               count(case when status = 'TO_VERIFY' then 1 end)
          into l_month, l_year, l_verify
          from ka_kitchen_subscriptions where status in ('PAID', 'TO_VERIFY');
        l_html := '<div class="ka-tiles">'
            || '<div class="ka-tile"><span class="ka-tile__label">Kitchens</span><strong class="ka-tile__value">' || l_total || '</strong>'
            || '<span class="ka-tile__hint">' || l_active || ' active, ' || l_trial || ' on trial</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">Renewal due / paused</span><strong class="ka-tile__value">' || l_grace || ' / ' || l_susp || '</strong>'
            || '<span class="ka-tile__hint">' || l_due || ' renew in the next 14 days</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">Payments to check</span><strong class="ka-tile__value">' || l_verify || '</strong>'
            || '<span class="ka-tile__hint">Owners entered a UPI reference</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">Collected this month</span><strong class="ka-tile__value">' || money(l_month) || '</strong>'
            || '<span class="ka-tile__hint">' || money(l_year) || ' this year</span></div>'
            || '</div>';
        return l_html;
    end admin_summary;

    function kitchen_detail (p_kitchen_id in number) return clob is
        k       ka_kitchens%rowtype;
        l_html  clob;
        l_owner varchar2(200); l_last date; l_wa varchar2(15);
        l_o30 number; l_rev30 number; l_msg30 number; l_cust number; l_items number;
    begin
        require_admin;
        select * into k from ka_kitchens where kitchen_id = p_kitchen_id;
        select max(login), max(last_login_on) into l_owner, l_last from ka_users where kitchen_id = p_kitchen_id and role = 'OWNER';
        select max(status) into l_wa from ka_kitchen_wa_config where kitchen_id = p_kitchen_id;
        select count(*), nvl(sum(total), 0) into l_o30, l_rev30 from ka_orders
         where kitchen_id = p_kitchen_id and placed_on >= sysdate - 30 and status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED');
        select count(*) into l_msg30 from ka_wa_messages where kitchen_id = p_kitchen_id and created_on >= sysdate - 30;
        select count(*) into l_cust from ka_customers where kitchen_id = p_kitchen_id and deleted_on is null;
        select count(*) into l_items from ka_menu_items where kitchen_id = p_kitchen_id and active = 'Y';
        l_html := '<div class="ka-dash"><div class="ka-tiles">'
            || '<div class="ka-tile"><span class="ka-tile__label">Status</span><strong class="ka-tile__value">' || esc(status_label(k.status)) || '</strong>'
            || '<span class="ka-tile__hint">' || esc(k.plan_code) || ', till ' || to_char(k.valid_till, 'fmDD Mon YYYY')
            || case when k.suspended_reason is not null then ' (' || lower(replace(k.suspended_reason, '_', ' ')) || ')' end || '</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">Orders, 30 days</span><strong class="ka-tile__value">' || l_o30 || '</strong>'
            || '<span class="ka-tile__hint">' || money(l_rev30) || ' sales</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">WhatsApp messages, 30 days</span><strong class="ka-tile__value">' || l_msg30 || '</strong>'
            || '<span class="ka-tile__hint">' || case when l_wa = 'CONNECTED' then 'Number connected' else 'Not connected' end || '</span></div>'
            || '<div class="ka-tile"><span class="ka-tile__label">Customers / dishes</span><strong class="ka-tile__value">' || l_cust || ' / ' || l_items || '</strong>'
            || '<span class="ka-tile__hint">Last owner sign-in ' || nvl(to_char(l_last, 'fmDD Mon, HH:MI AM'), 'never') || '</span></div>'
            || '</div>'
            || '<section class="ka-panel"><header class="ka-panel__head"><h2 class="ka-panel__title">Profile</h2></header><dl class="ka-dl">'
            || '<div><dt>Owner</dt><dd>' || esc(k.owner_name) || '</dd></div>'
            || '<div><dt>Sign-in</dt><dd>' || esc(l_owner) || '</dd></div>'
            || '<div><dt>Mobile</dt><dd><a href="tel:+91' || esc(k.mobile) || '">+91 ' || esc(k.mobile) || '</a></dd></div>'
            || '<div><dt>Address</dt><dd>' || esc(k.address || case when k.city is not null then ', ' || k.city end || ' ' || k.pincode) || '</dd></div>'
            || '<div><dt>FSSAI</dt><dd>' || esc(nvl(k.fssai_no, '-')) || '</dd></div>'
            || '<div><dt>GSTIN</dt><dd>' || esc(nvl(k.gstin, '-')) || '</dd></div>'
            || '<div><dt>Joined</dt><dd>' || to_char(k.created_on, 'fmDD Mon YYYY') || '</dd></div>'
            || '</dl></section></div>';
        return l_html;
    exception
        when no_data_found then
            fail('Kitchen not found.');
    end kitchen_detail;

end ka_saas;
/

-- -----------------------------------------------------------------------------
-- Super-admin views: ALL kitchens. Only pages with the super-admin
-- authorization scheme read these.
-- -----------------------------------------------------------------------------
create or replace view ka_adm_kitchens as
select k.kitchen_id,
       k.name,
       k.slug,
       k.owner_name,
       k.mobile,
       k.email,
       k.city,
       k.status,
       ka_saas.status_label(k.status)                         as status_label,
       k.suspended_reason,
       k.plan_code,
       p.name                                                 as plan_name,
       k.valid_till,
       trunc(k.valid_till) - trunc(sysdate)                   as days_left,
       nvl(w.status, 'NOT_CONNECTED')                         as wa_status,
       k.created_on,
       (select max(u.last_login_on) from ka_users u where u.kitchen_id = k.kitchen_id) as last_login_on,
       (select count(*) from ka_orders o where o.kitchen_id = k.kitchen_id and o.placed_on >= sysdate - 30
           and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED'))           as orders_30d,
       (select count(*) from ka_wa_messages m where m.kitchen_id = k.kitchen_id and m.created_on >= sysdate - 30) as messages_30d,
       (select count(*) from ka_kitchen_subscriptions s where s.kitchen_id = k.kitchen_id and s.status = 'TO_VERIFY') as to_verify
from ka_kitchens k
left join ka_plans p              on p.plan_code = k.plan_code
left join ka_kitchen_wa_config w  on w.kitchen_id = k.kitchen_id;

create or replace view ka_adm_subscriptions as
select s.subscription_id,
       s.kitchen_id,
       k.name                                as kitchen_name,
       k.owner_name,
       k.mobile,
       s.plan_code,
       p.name                                as plan_name,
       s.amount,
       s.period_from,
       s.period_to,
       s.status,
       ka_saas.status_label(s.status)        as status_label,
       s.pay_method,
       s.reference,
       s.paid_on,
       s.invoice_no,
       s.notes,
       s.created_on
from ka_kitchen_subscriptions s
join ka_kitchens k on k.kitchen_id = s.kitchen_id
join ka_plans p    on p.plan_code = s.plan_code;

-- -----------------------------------------------------------------------------
-- FR-1.6: daily at 00:30 India time (19:00 UTC).
-- -----------------------------------------------------------------------------
begin
    dbms_scheduler.drop_job('KA_SUBSCRIPTION_DAILY', force => true);
exception
    when others then null;
end;
/
begin
    dbms_scheduler.create_job(
        job_name        => 'KA_SUBSCRIPTION_DAILY',
        job_type        => 'PLSQL_BLOCK',
        job_action      => 'begin ka_saas.daily_run; end;',
        start_date      => systimestamp at time zone 'UTC',
        repeat_interval => 'FREQ=DAILY;BYHOUR=19;BYMINUTE=0;BYSECOND=0',
        enabled         => true,
        comments        => 'Kitchen AI: trial and plan expiry, grace period, suspension, renewal reminders');
end;
/
