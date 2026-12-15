-- =============================================================================
-- Kitchen AI - 12 Pilot and go-live (Phase 7)
--   * consent record: which Terms / Privacy version a kitchen accepted, and when
--   * legal settings (versions, grievance officer, review flag)
--   * audit triggers for settings and payment changes (NFR: audit log)
--   * KA_OPS: Privacy Policy and Terms text, system health, pilot tracker
-- Safe to re-run.
-- =============================================================================
alter session set ddl_lock_timeout = 30;

declare
    l_n number;
begin
    select count(*) into l_n from user_tab_columns where table_name = 'KA_KITCHENS' and column_name = 'TERMS_VERSION';
    if l_n = 0 then
        execute immediate 'alter table ka_kitchens add (terms_version varchar2(20), terms_accepted_on date)';
    end if;
end;
/

merge into ka_app_settings s
using (select 'TERMS_VERSION' name, '2026-12-10' value from dual union all
       select 'PRIVACY_VERSION',   '2026-12-10' from dual union all
       select 'LEGAL_REVIEWED',    'N'          from dual union all   -- Y once a lawyer has reviewed the text
       select 'LEGAL_CITY',        null         from dual union all   -- courts for disputes, e.g. Pune
       select 'GRIEVANCE_NAME',    null         from dual union all   -- DPDP grievance contact
       select 'GRIEVANCE_EMAIL',   null         from dual) x
on (s.name = x.name)
when not matched then insert (name, value, updated_on) values (x.name, x.value, sysdate);
commit;

-- -----------------------------------------------------------------------------
-- Audit triggers. They write to KA_AUDIT_LOG in the same transaction, so a
-- change and its audit row commit or roll back together.
-- -----------------------------------------------------------------------------
create or replace trigger ka_app_settings_aud
after insert or update on ka_app_settings
for each row
declare
    l_action varchar2(10);
    l_detail varchar2(4000);
begin
    if inserting or nvl(:old.value, '~') <> nvl(:new.value, '~') then
        if inserting then
            l_action := 'CREATE';
            l_detail := nvl(:new.value, '(empty)');
        else
            l_action := 'UPDATE';
            l_detail := substr(nvl(:old.value, '(empty)') || ' -> ' || nvl(:new.value, '(empty)'), 1, 4000);
        end if;
        insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
        values (null, ka_ctx.user_name, l_action, 'SETTING', :new.name, l_detail, ka_ctx.now);
    end if;
end;
/

create or replace trigger ka_plans_aud
after insert or update or delete on ka_plans
for each row
declare
    l_action varchar2(10);
    l_detail varchar2(4000);
begin
    if deleting then
        l_action := 'DELETE';
        l_detail := 'Deleted';
    else
        l_action := case when inserting then 'CREATE' else 'UPDATE' end;
        l_detail := 'Price ' || case when updating and :old.price <> :new.price then :old.price || ' -> ' end || :new.price
                 || ', ' || :new.duration_months || ' month(s), active ' || :new.active
                 || ', new kitchens only ' || :new.new_kitchens_only;
    end if;
    insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
    values (null, ka_ctx.user_name, l_action, 'PLAN', coalesce(:new.plan_code, :old.plan_code), l_detail, ka_ctx.now);
end;
/

create or replace trigger ka_kitchen_pay_config_aud
after update on ka_kitchen_pay_config
for each row
declare
    l_d varchar2(4000);
    procedure chg (p_label varchar2, p_old varchar2, p_new varchar2) is
    begin
        if nvl(p_old, '~') <> nvl(p_new, '~') then
            l_d := l_d || case when l_d is not null then '; ' end || p_label || ' ' || nvl(p_old, '(empty)') || ' -> ' || nvl(p_new, '(empty)');
        end if;
    end chg;
begin
    chg('UPI ID',         :old.upi_vpa,            :new.upi_vpa);
    chg('UPI name',       :old.upi_payee_name,     :new.upi_payee_name);
    chg('UPI on',         :old.upi_enabled,        :new.upi_enabled);
    chg('Razorpay on',    :old.rzp_enabled,        :new.rzp_enabled);
    chg('Razorpay fee by',:old.rzp_fee_bearer,     :new.rzp_fee_bearer);
    chg('Razorpay fee %', :old.rzp_fee_pct,        :new.rzp_fee_pct);
    chg('Cash on delivery on', :old.cod_enabled,   :new.cod_enabled);
    chg('Cash limit',     :old.cod_max,            :new.cod_max);
    chg('Default mode',   :old.default_mode,       :new.default_mode);
    chg('Pay within (min)', :old.payment_expiry_min, :new.payment_expiry_min);
    if l_d is not null then
        insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
        values (:new.kitchen_id, ka_ctx.user_name, 'UPDATE', 'PAY_CONFIG', :new.kitchen_id, substr(l_d, 1, 4000), ka_ctx.now);
    end if;
end;
/

create or replace trigger ka_payments_aud
after update of status, utr, amount, unique_amount, fee on ka_payments
for each row
when (nvl(old.status, '~') <> nvl(new.status, '~') or nvl(old.utr, '~') <> nvl(new.utr, '~')
      or old.amount <> new.amount or nvl(old.unique_amount, -1) <> nvl(new.unique_amount, -1) or old.fee <> new.fee)
begin
    insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
    values (:new.kitchen_id, ka_ctx.user_name,
            case when :old.status <> :new.status then 'STATUS_' || :new.status else 'UPDATE' end,
            'PAYMENT', :new.payment_id,
            substr('Order ' || :new.order_id || ', ' || :new.pay_mode || ' ' || :new.amount
                   || case when :old.status <> :new.status then ', ' || :old.status || ' -> ' || :new.status end
                   || case when nvl(:old.utr, '~') <> nvl(:new.utr, '~') then ', UTR ' || nvl(:new.utr, '(cleared)') end
                   || case when :old.amount <> :new.amount then ', amount ' || :old.amount || ' -> ' || :new.amount end, 1, 4000),
            ka_ctx.now);
end;
/

create or replace trigger ka_refunds_aud
after insert or update of status, reference, amount on ka_refunds
for each row
declare
    l_action varchar2(30) := 'STATUS_' || :new.status;
    l_detail varchar2(4000);
begin
    l_detail := 'Order ' || :new.order_id || ', ' || :new.amount || ', ' || :new.status
             || case when :new.reference is not null then ', ref ' || :new.reference end;
    if inserting then
        l_action := 'CREATE';
        l_detail := substr(l_detail || ', ' || :new.reason, 1, 4000);
    end if;
    insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
    values (:new.kitchen_id, ka_ctx.user_name, l_action, 'REFUND', :new.refund_id, l_detail, ka_ctx.now);
end;
/

-- -----------------------------------------------------------------------------
-- Pilot tracker: setup progress and daily use per kitchen (super admin only).
-- "Running daily" = orders on at least 10 of the last 14 days.
-- -----------------------------------------------------------------------------
create or replace view ka_adm_pilot as
with k as (
    select k.kitchen_id, k.name, k.owner_name, k.mobile, k.status, k.created_on,
             case when k.fssai_no is not null and k.address is not null then 1 else 0 end
           + case when exists (select 1 from ka_slots s where s.kitchen_id = k.kitchen_id and s.active = 'Y') then 1 else 0 end
           + case when exists (select 1 from ka_buildings b where b.kitchen_id = k.kitchen_id and b.active = 'Y') then 1 else 0 end
           + case when (select count(*) from ka_menu_items m where m.kitchen_id = k.kitchen_id and m.active = 'Y') >= 3 then 1 else 0 end
           + case when exists (select 1 from ka_kitchen_pay_config c where c.kitchen_id = k.kitchen_id
                                 and ((c.upi_enabled = 'Y' and c.upi_vpa is not null) or c.cod_enabled = 'Y' or c.rzp_enabled = 'Y')) then 1 else 0 end
           + case when exists (select 1 from ka_daily_menu d where d.kitchen_id = k.kitchen_id) then 1 else 0 end
           + case when exists (select 1 from ka_share_links l where l.kitchen_id = k.kitchen_id) then 1 else 0 end
           + case when exists (select 1 from ka_orders o where o.kitchen_id = k.kitchen_id) then 1 else 0 end as setup_done,
           (select min(o.placed_on) from ka_orders o where o.kitchen_id = k.kitchen_id
               and o.status not in ('CANCELLED', 'EXPIRED')) as first_order_on,
           (select count(distinct o.menu_date) from ka_orders o where o.kitchen_id = k.kitchen_id
               and o.menu_date between trunc(sysdate) - 13 and trunc(sysdate)
               and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')) as active_days_14,
           (select count(*) from ka_orders o where o.kitchen_id = k.kitchen_id and o.menu_date >= trunc(sysdate) - 6
               and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')) as orders_7d,
           (select nvl(sum(o.total), 0) from ka_orders o where o.kitchen_id = k.kitchen_id and o.menu_date >= trunc(sysdate) - 6
               and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')) as revenue_7d,
           (select max(o.menu_date) from ka_orders o where o.kitchen_id = k.kitchen_id
               and o.status in ('CONFIRMED', 'PREPARING', 'IN_ROUTE', 'DELIVERED')) as last_order_day,
           (select round(avg(f.rating), 1) from ka_feedback f where f.kitchen_id = k.kitchen_id and f.created_on >= sysdate - 30) as rating_30d,
           (select max(u.last_login_on) from ka_users u where u.kitchen_id = k.kitchen_id) as last_login_on
    from ka_kitchens k
    where k.status <> 'CANCELLED'
)
select k.*,
       8 as setup_total,
       case when k.status = 'SUSPENDED'                                         then 'Paused'
            when k.setup_done < 8 and k.created_on < sysdate - 3 and k.first_order_on is null then 'Stuck in setup'
            when k.first_order_on is null                                       then 'Setting up'
            when k.last_order_day is null or k.last_order_day < trunc(sysdate) - 2 then 'Gone quiet'
            when k.active_days_14 >= 10                                         then 'Running daily'
            else 'Active' end as pilot_state
from k;

-- -----------------------------------------------------------------------------
create or replace package ka_ops authid definer as
    -- public legal pages (FR: Privacy Policy and Terms published; DPDP Act 2023)
    function legal_html (p_doc in varchar2) return clob;     -- PRIVACY or TERMS
    function legal_links return varchar2;                     -- footer links for public pages

    -- super admin
    function health_html return clob;
    function pilot_summary return clob;

    -- Deletes every row of one kitchen (Terms: closed accounts are deleted after 30 days).
    -- p_confirm_slug must equal the kitchen's slug. Does NOT commit: the caller decides.
    -- On Autonomous Database run "alter session disable parallel dml" first (ORA-12860).
    procedure purge_kitchen (p_kitchen_id in number, p_confirm_slug in varchar2);
end ka_ops;
/

create or replace package body ka_ops as

    c_free_tier_mb constant number := 20 * 1024;   -- Always Free ADB storage

    function esc (p in varchar2) return varchar2 is begin return apex_escape.html(p); end esc;

    function s (p_name in varchar2, p_default in varchar2 default null) return varchar2 is
    begin
        return ka_saas.setting(p_name, p_default);
    end s;

    procedure require_admin is
    begin
        if sys_context('APEX$SESSION', 'APP_SESSION') is not null and nvl(v('G_ROLE'), 'X') <> 'SUPER_ADMIN' then
            raise_application_error(-20600, 'Only a Kitchen AI administrator can do this.');
        end if;
    end require_admin;

    function url (p_page in number) return varchar2 is
    begin
        return apex_page.get_url(p_page => p_page);
    exception
        when others then return '#';
    end url;

    function legal_links return varchar2 is
    begin
        return '<nav class="ka-legal-links" aria-label="Legal">'
            || '<a href="' || url(102) || '">Privacy Policy</a>'
            || '<a href="' || url(103) || '">Terms of Service</a>'
            || case when s('PLATFORM_EMAIL') is not null then
                   '<a href="mailto:' || esc(s('PLATFORM_EMAIL')) || '">Contact</a>' end
            || '</nav>';
    end legal_links;

    -- ------------------------------------------------------------------ legal
    function legal_html (p_doc in varchar2) return clob is
        l       clob;
        l_name  varchar2(200) := esc(s('PLATFORM_NAME', 'AI Apex Studio'));
        l_addr  varchar2(1000) := esc(s('PLATFORM_ADDRESS'));
        l_mail  varchar2(200) := esc(s('PLATFORM_EMAIL'));
        l_gname varchar2(200) := esc(s('GRIEVANCE_NAME'));
        l_gmail varchar2(200) := esc(coalesce(s('GRIEVANCE_EMAIL'), s('PLATFORM_EMAIL')));
        l_city  varchar2(100) := esc(s('LEGAL_CITY'));
        l_ver   varchar2(20)  := s(case when upper(p_doc) = 'TERMS' then 'TERMS_VERSION' else 'PRIVACY_VERSION' end, '2026-12-10');
        procedure p (t in varchar2) is begin dbms_lob.append(l, t); end p;
        function contact return varchar2 is
        begin
            return case when l_gmail is not null then '<a href="mailto:' || l_gmail || '">' || l_gmail || '</a>'
                        else 'the email address shown in the app' end;
        end contact;
    begin
        dbms_lob.createtemporary(l, true);
        p('<article class="ka-legal">');
        if nvl(s('LEGAL_REVIEWED'), 'N') <> 'Y' then
            p('<p class="ka-note ka-note--warn">Draft for review. This text has not yet been checked by a lawyer.</p>');
        end if;

        if upper(p_doc) = 'TERMS' then
            p('<h1>Terms of Service</h1><p class="ka-muted">Version ' || esc(l_ver) || '</p>'
              || '<p>These terms are an agreement between ' || l_name || ' ("we", "us"), the provider of Kitchen AI, '
              || 'and the business that signs up to use it ("you", "the kitchen"). By creating an account you accept them.</p>'

              || '<h2>1. The service</h2><p>Kitchen AI helps home and cloud kitchens publish a daily menu, take orders and payments, '
              || 'plan cooking and packing, manage delivery and collect feedback. Features that depend on WhatsApp, Razorpay or other '
              || 'providers work only while those providers offer them to you and to us.</p>'

              || '<h2>2. Your account</h2><ul><li>Give true details, including your FSSAI licence or registration number and, if you are '
              || 'registered, your GSTIN.</li><li>Keep passwords private. You are responsible for what your staff do with the logins you give them.</li>'
              || '<li>Tell us at once if you think someone else has used your account.</li></ul>'

              || '<h2>3. Trial, fees and renewal</h2><ul><li>New kitchens get a free trial. Plans and prices are shown on our website and in the app '
              || 'when you choose a plan; the Starter price is for a kitchen''s first plan only.</li>'
              || '<li>Fees are paid in advance for the plan period and are not refunded for unused time, except where the law requires it.</li>'
              || '<li>If a plan is not renewed, the kitchen keeps working during a grace period. After that it is paused: customers cannot order '
              || 'and only the owner can sign in, to renew. Your data is kept while the kitchen is paused.</li>'
              || '<li>We may change prices for future periods with at least 30 days'' notice.</li></ul>'

              || '<h2>4. Your responsibilities as a food business</h2><ul>'
              || '<li>You alone are responsible for the food you sell: its safety, hygiene, labelling, allergens, quality, prices and delivery.</li>'
              || '<li>You must hold and keep a valid FSSAI licence or registration, and meet your GST and other tax obligations. '
              || 'Receipts produced by the app use the details you enter; check them.</li>'
              || '<li>Money customers pay goes to your UPI ID, your Razorpay account or to you in cash. We do not collect or hold it.</li></ul>'

              || '<h2>5. Your customers and messaging</h2><ul>'
              || '<li>For your customers'' personal data you are the Data Fiduciary under the Digital Personal Data Protection Act, 2023, '
              || 'and we process it on your behalf only to run the service.</li>'
              || '<li>Message customers only when they have contacted you or agreed to hear from you, and honour requests to stop.</li>'
              || '<li>Follow the WhatsApp Business Messaging Policy and Commerce Policy when WhatsApp features are on.</li>'
              || '<li>When a customer asks for their data to be deleted, use the delete option on the customer page.</li></ul>'

              || '<h2>6. Acceptable use</h2><p>Do not use Kitchen AI to sell anything illegal, to send spam, to collect data you are not allowed to '
              || 'collect, to try to reach another kitchen''s data, or to disrupt the service. We may suspend an account that does.</p>'

              || '<h2>7. Availability and changes</h2><p>We work to keep the service running but do not promise it will be uninterrupted or '
              || 'error-free. We may improve or change features; if a change removes something important you rely on, we will tell you in advance.</p>'

              || '<h2>8. Liability</h2><p>To the extent the law allows, we are not liable for indirect or consequential loss, lost profit, '
              || 'or for claims about the food you sell. Our total liability for any claim is limited to the fees you paid us in the '
              || '12 months before the claim.</p>'

              || '<h2>9. Ending the agreement</h2><p>You can stop using Kitchen AI at any time. We may end or suspend the service for '
              || 'non-payment or a serious breach of these terms. After an account is closed you can ask us for an export of your data '
              || 'within 30 days; after that we delete it, except records the law requires us to keep.</p>'

              || '<h2>10. Law and disputes</h2><p>These terms are governed by the laws of India. Disputes go to the courts at '
              || coalesce(l_city, 'the place of our registered office') || '.</p>'

              || '<h2>11. Contact</h2><p>' || l_name
              || case when l_addr is not null then ', ' || l_addr end
              || case when l_mail is not null then '. Email: <a href="mailto:' || l_mail || '">' || l_mail || '</a>' end || '.</p>');
        else
            p('<h1>Privacy Policy</h1><p class="ka-muted">Version ' || esc(l_ver) || '</p>'
              || '<p>This policy explains how ' || l_name || ' ("we") handles personal data in Kitchen AI, in line with the '
              || 'Digital Personal Data Protection Act, 2023 (DPDP Act).</p>'

              || '<h2>1. Who is responsible</h2><ul>'
              || '<li><b>Kitchen owners and staff:</b> we are the Data Fiduciary for your account data.</li>'
              || '<li><b>Customers of a kitchen:</b> the kitchen you order from is the Data Fiduciary for your data. '
              || 'We process it on the kitchen''s behalf to run ordering, payment, delivery and feedback.</li></ul>'

              || '<h2>2. What we collect</h2><ul>'
              || '<li><b>Kitchen accounts:</b> kitchen name, owner and staff names, mobile numbers, email, address, FSSAI number, GSTIN, '
              || 'sign-in records and subscription payment references.</li>'
              || '<li><b>Customers:</b> name, WhatsApp or mobile number, delivery address (society, building, flat), orders, '
              || 'payment references such as UPI transaction IDs, messages exchanged with the kitchen, and ratings.</li>'
              || '<li><b>Delivery partners:</b> name and mobile number, and the deliveries they mark done.</li></ul>'
              || '<p>We do not collect card or bank account numbers. UPI and card payments are handled by your UPI app or by Razorpay.</p>'

              || '<h2>3. Why we use it</h2><ul><li>To take, prepare, deliver and bill orders, and to send order updates.</li>'
              || '<li>To run kitchen accounts, subscriptions and invoices.</li><li>To keep the service secure, prevent misuse and fix problems.</li>'
              || '<li>To meet legal duties such as tax records.</li></ul>'
              || '<p>We do not sell personal data and do not use customers'' data for our own marketing.</p>'

              || '<h2>4. Consent</h2><p>Kitchens record when a customer agrees to receive messages. You can withdraw consent at any time '
              || 'by telling the kitchen; this does not affect messages about an order you have already placed.</p>'

              || '<h2>5. Who we share it with</h2><ul><li>The kitchen you order from, and its delivery partner for your order.</li>'
              || '<li>Service providers who run parts of the service for us: Oracle Cloud (hosting, in India), Meta (WhatsApp messages), '
              || 'Razorpay (online payments, when the kitchen uses it).</li><li>Authorities, when the law requires it.</li></ul>'

              || '<h2>6. How long we keep it</h2><ul><li>Order and payment records: as long as tax and accounting law requires (generally up to 8 years).</li>'
              || '<li>Customer contact details: while the customer keeps ordering, or until they ask the kitchen to delete them.</li>'
              || '<li>Closed kitchen accounts: deleted 30 days after closing, except records the law requires us to keep.</li></ul>'

              || '<h2>7. Your rights</h2><p>You can ask for a summary of your data, to correct or complete it, to have it erased, '
              || 'and to nominate someone to act for you. Customers should first contact the kitchen; kitchens can delete a customer''s '
              || 'personal data from the app. You can also write to us at ' || contact || '.</p>'

              || '<h2>8. Security</h2><p>Data is encrypted in transit (HTTPS) and at rest. Each kitchen can see only its own data. '
              || 'Passwords are stored as salted hashes, and payment and setting changes are logged.</p>'

              || '<h2>9. Children</h2><p>Kitchen AI is not meant for children. We do not knowingly collect data of anyone under 18 '
              || 'without verifiable parental consent.</p>'

              || '<h2>10. Grievances</h2><p>' || case when l_gname is not null then 'Grievance officer: ' || l_gname || ', ' end
              || 'email ' || contact || '. We reply within 7 days and resolve within 30 days. If you are not satisfied you may '
              || 'complain to the Data Protection Board of India.</p>'

              || '<h2>11. Changes</h2><p>We will post any change here with a new version date, and tell kitchens in the app before it takes effect.</p>'
              || '<p>' || l_name || case when l_addr is not null then ', ' || l_addr end || '</p>');
        end if;
        p('</article>');
        return l;
    end legal_html;

    -- ------------------------------------------------------------------ health
    function tile (p_label in varchar2, p_value in varchar2, p_hint in varchar2, p_state in varchar2 default null) return varchar2 is
    begin
        return '<div class="ka-tile' || case p_state when 'bad' then ' ka-tile--bad' when 'warn' then ' ka-tile--warn' end || '">'
            || '<span class="ka-tile__label">' || esc(p_label) || '</span>'
            || '<strong class="ka-tile__value">' || esc(p_value) || '</strong>'
            || '<span class="ka-tile__hint">'
            || case p_state when 'bad' then '<span class="fa fa-exclamation-circle" aria-hidden="true"></span> '
                            when 'warn' then '<span class="fa fa-exclamation-triangle" aria-hidden="true"></span> '
                            else '<span class="fa fa-check-circle" aria-hidden="true"></span> ' end
            || esc(p_hint) || '</span></div>';
    end tile;

    function health_html return clob is
        l          clob;
        l_mb       number;
        l_sess     number;
        l_err      number;
        l_views    number;
        l_avg      number;
        l_p90      number;
        l_invalid  number;
        l_kitchens number;
        l_orders   number;
        l_late     number;
        l_failed   number;
        procedure p (t in varchar2) is begin dbms_lob.append(l, t); end p;
    begin
        require_admin;
        dbms_lob.createtemporary(l, true);

        select round(nvl(sum(bytes), 0) / 1024 / 1024, 1) into l_mb from user_segments;
        select count(*) into l_sess from apex_workspace_sessions
         where session_idle_timeout_on > sysdate and nvl(user_name, 'nobody') <> 'nobody';
        select count(*), round(avg(elapsed_time), 2),
               round(percentile_cont(0.9) within group (order by elapsed_time), 2),
               count(case when error_message is not null and error_message not like '%Access denied%' then 1 end)
          into l_views, l_avg, l_p90, l_err
          from apex_workspace_activity_log
         where application_id = 26100 and view_date > sysdate - 1;
        select count(*) into l_invalid from user_objects where status <> 'VALID' and object_name like 'KA%';
        select count(*) into l_kitchens from ka_kitchens where status in ('TRIAL', 'ACTIVE', 'GRACE');
        select count(*) into l_orders from ka_orders where trunc(placed_on) = trunc(sysdate);
        select count(*) into l_late from user_scheduler_jobs
         where job_name like 'KA%' and (enabled = 'FALSE' or next_run_date < systimestamp - interval '15' minute);
        select count(*) into l_failed from user_scheduler_job_run_details
         where job_name like 'KA%' and status <> 'SUCCEEDED' and log_date > systimestamp - interval '1' day;

        p('<div class="ka-tiles">');
        p(tile('Storage used', l_mb || ' MB', round(100 * l_mb / c_free_tier_mb, 1) || '% of the 20 GB Free Tier',
               case when l_mb > 0.8 * c_free_tier_mb then 'bad' when l_mb > 0.5 * c_free_tier_mb then 'warn' end));
        p(tile('Signed-in sessions', l_sess, 'Open APEX sessions right now'));
        p(tile('Page views, 24 h', l_views, 'Average ' || nvl(to_char(l_avg, 'fm990.00'), '0') || ' s, 90% under '
               || nvl(to_char(l_p90, 'fm990.00'), '0') || ' s', case when l_p90 > 3 then 'warn' end));
        p(tile('Errors, 24 h', l_err, case when l_err = 0 then 'No page errors' else 'See the list below' end,
               case when l_err > 0 then 'warn' end));
        p(tile('Background jobs', case when l_late + l_failed = 0 then 'OK' else 'Check' end,
               case when l_late + l_failed = 0 then 'Running on time' else l_late || ' late, ' || l_failed || ' failed in 24 h' end,
               case when l_late + l_failed > 0 then 'bad' end));
        p(tile('Database objects', case when l_invalid = 0 then 'OK' else l_invalid || ' invalid' end,
               case when l_invalid = 0 then 'All packages and views compile' else 'Recompile or fix before go-live' end,
               case when l_invalid > 0 then 'bad' end));
        p(tile('Live kitchens', l_kitchens, 'Trial, active or renewal due'));
        p(tile('Orders today', l_orders, 'All kitchens'));
        p('</div>');

        -- jobs
        p('<h2 class="ka-h2">Background jobs</h2><div class="ka-tablewrap"><table class="ka-table"><thead><tr>'
          || '<th>Job</th><th>State</th><th>Last run (IST)</th><th>Next run (IST)</th><th class="u-tR">Failures, 7 days</th></tr></thead><tbody>');
        for j in (select j.job_name, j.state, j.enabled,
                         to_char(j.last_start_date at time zone 'Asia/Kolkata', 'DD Mon HH24:MI') as last_run,
                         to_char(j.next_run_date at time zone 'Asia/Kolkata', 'DD Mon HH24:MI') as next_run,
                         (select count(*) from user_scheduler_job_run_details d where d.job_name = j.job_name
                             and d.status <> 'SUCCEEDED' and d.log_date > systimestamp - interval '7' day) as failures
                    from user_scheduler_jobs j where j.job_name like 'KA%' order by j.job_name) loop
            p('<tr><td>' || esc(j.job_name) || '</td><td>' || esc(initcap(j.state)) || case when j.enabled = 'FALSE' then ' (disabled)' end
              || '</td><td>' || nvl(j.last_run, 'Not yet') || '</td><td>' || esc(j.next_run) || '</td><td class="u-tR">' || j.failures || '</td></tr>');
        end loop;
        p('</tbody></table></div>');

        -- errors
        p('<h2 class="ka-h2">Page errors, last 24 hours</h2>');
        l_err := 0;
        for e in (select to_char(view_date, 'DD Mon HH24:MI') as at_time, page_id, page_name, apex_user,
                         substr(error_message, 1, 300) as msg
                    from apex_workspace_activity_log
                   where application_id = 26100 and view_date > sysdate - 1
                     and error_message is not null and error_message not like '%Access denied%'
                   order by view_date desc fetch first 15 rows only) loop
            if l_err = 0 then
                p('<div class="ka-tablewrap"><table class="ka-table"><thead><tr><th>When (server time)</th><th>Page</th><th>User</th><th>Error</th></tr></thead><tbody>');
            end if;
            l_err := l_err + 1;
            p('<tr><td>' || e.at_time || '</td><td>' || e.page_id || ' ' || esc(e.page_name) || '</td><td>' || esc(lower(e.apex_user))
              || '</td><td>' || esc(e.msg) || '</td></tr>');
        end loop;
        p(case when l_err = 0 then '<p class="ka-muted">None.</p>' else '</tbody></table></div>' end);

        -- slowest pages
        p('<h2 class="ka-h2">Slowest pages, last 24 hours</h2><div class="ka-tablewrap"><table class="ka-table"><thead><tr>'
          || '<th>Page</th><th class="u-tR">Views</th><th class="u-tR">Average (s)</th><th class="u-tR">Slowest (s)</th></tr></thead><tbody>');
        for sp in (select page_id, max(page_name) as page_name, count(*) as n_views,
                          round(avg(elapsed_time), 2) as avg_s, round(max(elapsed_time), 2) as max_s
                     from apex_workspace_activity_log
                    where application_id = 26100 and view_date > sysdate - 1 and page_id is not null
                    group by page_id order by avg(elapsed_time) desc fetch first 8 rows only) loop
            p('<tr><td>' || sp.page_id || ' ' || esc(sp.page_name) || '</td><td class="u-tR">' || sp.n_views
              || '</td><td class="u-tR">' || to_char(sp.avg_s, 'fm990.00') || '</td><td class="u-tR">' || to_char(sp.max_s, 'fm990.00') || '</td></tr>');
        end loop;
        p('</tbody></table></div>');

        -- largest tables
        p('<h2 class="ka-h2">Largest tables</h2><div class="ka-tablewrap"><table class="ka-table"><thead><tr>'
          || '<th>Table</th><th class="u-tR">Size (MB)</th></tr></thead><tbody>');
        for t in (select segment_name, round(sum(bytes) / 1024 / 1024, 2) as mb from user_segments
                   where segment_type like 'TABLE%' group by segment_name order by sum(bytes) desc fetch first 6 rows only) loop
            p('<tr><td>' || esc(t.segment_name) || '</td><td class="u-tR">' || to_char(t.mb, 'fm999990.00') || '</td></tr>');
        end loop;
        p('</tbody></table></div>');
        p('<p class="ka-muted">Backups: Autonomous Database takes automatic backups. '
          || 'Do a restore test every quarter; see docs/GO-LIVE.md.</p>');
        return l;
    end health_html;

    function pilot_summary return clob is
        l_total number; l_daily number; l_quiet number; l_setup number;
    begin
        require_admin;
        select count(*), count(case when pilot_state = 'Running daily' then 1 end),
               count(case when pilot_state = 'Gone quiet' then 1 end),
               count(case when pilot_state in ('Setting up', 'Stuck in setup') then 1 end)
          into l_total, l_daily, l_quiet, l_setup
          from ka_adm_pilot where status <> 'SUSPENDED';
        return '<div class="ka-tiles">'
            || tile('Kitchens', l_total, 'Not paused')
            || tile('Running daily', l_daily, 'Orders on 10 of the last 14 days')
            || tile('Setting up', l_setup, 'No order yet', case when l_setup > 0 then 'warn' end)
            || tile('Gone quiet', l_quiet, 'No orders for 3 days', case when l_quiet > 0 then 'bad' end)
            || '</div>';
    end pilot_summary;

    procedure purge_kitchen (p_kitchen_id in number, p_confirm_slug in varchar2) is
        l_slug varchar2(100);
        type t_list is table of varchar2(30);
        -- children before parents
        l_tables t_list := t_list(
            'KA_KITCHEN_CLOSURES', 'KA_PARTY_PAYMENTS', 'KA_PARTY_ITEMS', 'KA_PARTY_ORDERS',
            'KA_BANK_ALERTS', 'KA_REFUNDS', 'KA_PAYMENTS', 'KA_COUPON_USAGE', 'KA_FEEDBACK', 'KA_ORDER_ITEMS',
            'KA_ORDER_STATUS_LOG', 'KA_WA_MESSAGES', 'KA_ORDERS', 'KA_WA_SESSIONS', 'KA_CUSTOMER_ADDRESSES',
            'KA_CUSTOMERS', 'KA_DAILY_MENU', 'KA_SHARE_LINKS', 'KA_MENU_ITEMS', 'KA_MENU_CATEGORIES',
            'KA_BUILDINGS', 'KA_SOCIETIES', 'KA_SLOTS', 'KA_DELIVERY_PARTNERS', 'KA_COUPONS',
            'KA_KITCHEN_PAY_CONFIG', 'KA_KITCHEN_WA_CONFIG', 'KA_KITCHEN_SUBSCRIPTIONS', 'KA_SUPPORT_NOTES',
            'KA_WA_INBOX', 'KA_USERS', 'KA_AUDIT_LOG');
    begin
        require_admin;
        select slug into l_slug from ka_kitchens where kitchen_id = p_kitchen_id;
        if p_confirm_slug is null or p_confirm_slug <> l_slug then
            raise_application_error(-20600, 'Confirmation does not match the kitchen''s slug (' || l_slug || ').');
        end if;
        for i in 1 .. l_tables.count loop
            execute immediate 'delete from ' || l_tables(i) || ' where kitchen_id = :k' using p_kitchen_id;
            if sql%rowcount > 0 then
                dbms_output.put_line(rpad(l_tables(i), 26) || sql%rowcount);
            end if;
        end loop;
        delete from ka_kitchens where kitchen_id = p_kitchen_id;
        dbms_output.put_line(rpad('KA_KITCHENS', 26) || sql%rowcount);
        -- the deletion itself is kept on record
        insert into ka_audit_log (kitchen_id, user_name, action, entity, entity_id, details, on_date)
        values (null, ka_ctx.user_name, 'PURGE', 'KITCHEN', p_kitchen_id, 'All data of kitchen ' || l_slug || ' deleted', ka_ctx.now);
    exception
        when no_data_found then
            raise_application_error(-20600, 'No kitchen with id ' || p_kitchen_id || '.');
    end purge_kitchen;

end ka_ops;
/
