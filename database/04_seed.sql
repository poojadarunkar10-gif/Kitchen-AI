-- =============================================================================
-- Kitchen AI - 04 Seed data
-- Plans, the platform super admin, and one demo kitchen for development.
-- Initial passwords are random and printed once with DBMS_OUTPUT.
-- =============================================================================
set serveroutput on

merge into ka_plans p
using (select 'STARTER' plan_code, 'Starter' name, 999 price, 3 duration_months,
              'First quarter for new kitchens. Renews to Quarterly or Annual.' description, 'Y' new_only, 10 sort_order from dual
       union all
       select 'QUARTERLY', 'Quarterly', 1999, 3, 'Pay every quarter. Rs 7,996 a year.', 'N', 20 from dual
       union all
       select 'ANNUAL', 'Annual', 6999, 12, 'Best value. Zero commission, all MVP features.', 'N', 30 from dual) s
on (p.plan_code = s.plan_code)
when matched then update set p.name = s.name, p.price = s.price, p.duration_months = s.duration_months,
                             p.description = s.description, p.new_kitchens_only = s.new_only, p.sort_order = s.sort_order
when not matched then insert (plan_code, name, price, duration_months, description, new_kitchens_only, sort_order)
                      values (s.plan_code, s.name, s.price, s.duration_months, s.description, s.new_only, s.sort_order);

declare
    l_kitchen_id number;
    l_soc1 number; l_soc2 number;
    l_bf number; l_lunch number; l_dinner number;
    l_thali number; l_rice number; l_bfcat number; l_sweet number;
    l_cnt  number;
    l_pwd  varchar2(30);

    function item (p_cat number, p_name varchar2, p_desc varchar2, p_price number,
                   p_veg varchar2 default 'VEG', p_pack number default 10, p_max number default 25,
                   p_sort number default 10) return number is
        l_id number;
    begin
        insert into ka_menu_items (kitchen_id, category_id, name, description, price, veg_flag,
                                   packaging_charge, default_max_qty, sort_order)
        values (l_kitchen_id, p_cat, p_name, p_desc, p_price, p_veg, p_pack, p_max, p_sort)
        returning item_id into l_id;
        return l_id;
    end;

    procedure new_user (p_name varchar2, p_login varchar2, p_role varchar2, p_kitchen number) is
    begin
        insert into ka_users (kitchen_id, name, login, role, must_change_pwd)
        values (p_kitchen, p_name, p_login, p_role, 'Y');
        l_pwd := ka_auth.random_password;
        ka_auth.set_password(p_login, l_pwd, 'Y');
        dbms_output.put_line(rpad(p_role, 12) || rpad(p_login, 34) || l_pwd);
    end;
begin
    select count(*) into l_cnt from ka_kitchens where slug = 'annapurna-demo';
    if l_cnt > 0 then
        dbms_output.put_line('Seed already present - skipped.');
        return;
    end if;

    dbms_output.put_line('ROLE        LOGIN                             INITIAL PASSWORD');
    new_user('Kitchen AI Admin', 'admin@kitchenai.app', 'SUPER_ADMIN', null);

    insert into ka_kitchens (name, slug, owner_name, mobile, email, address, city, pincode,
                             fssai_no, tagline, open_time, close_time, status, plan_code, valid_till)
    values ('Annapurna Home Kitchen', 'annapurna-demo', 'Sunita Kulkarni', '9876543210',
            'owner@annapurna.example', 'Shop 4, Green Valley Commercial, Baner Road', 'Pune', '411045',
            '11524999000123', 'Ghar jaisa khana, daily', '07:00', '22:00', 'TRIAL', 'STARTER',
            add_months(trunc(sysdate), 3))
    returning kitchen_id into l_kitchen_id;

    -- Everything below runs as this kitchen, exactly like the APEX app would.
    ka_ctx.set_kitchen(l_kitchen_id);

    new_user('Sunita Kulkarni', 'owner@annapurna.example', 'OWNER', l_kitchen_id);
    new_user('Ravi Patil',      'staff@annapurna.example', 'STAFF', l_kitchen_id);

    insert into ka_kitchen_pay_config (kitchen_id, upi_enabled, upi_vpa, upi_payee_name, rzp_enabled,
                                       cod_enabled, cod_max, default_mode, payment_expiry_min)
    values (l_kitchen_id, 'Y', 'annapurna.kitchen@okbank', 'Annapurna Home Kitchen', 'N', 'Y', 800, 'UPI', 30);

    insert into ka_kitchen_wa_config (kitchen_id, status) values (l_kitchen_id, 'NOT_CONNECTED');

    insert into ka_slots (kitchen_id, name, cutoff_time, delivery_from, delivery_to, icon, sort_order)
    values (l_kitchen_id, 'Breakfast', '07:30', '08:00', '09:30', 'fa-coffee', 10) returning slot_id into l_bf;
    insert into ka_slots (kitchen_id, name, cutoff_time, delivery_from, delivery_to, icon, sort_order)
    values (l_kitchen_id, 'Lunch', '11:00', '12:30', '14:00', 'fa-sun-o', 20) returning slot_id into l_lunch;
    insert into ka_slots (kitchen_id, name, cutoff_time, delivery_from, delivery_to, icon, sort_order)
    values (l_kitchen_id, 'Dinner', '18:30', '19:30', '21:30', 'fa-moon-o', 30) returning slot_id into l_dinner;

    insert into ka_societies (kitchen_id, name, address, pincode, delivery_charge, min_order_value, free_delivery_above, sort_order)
    values (l_kitchen_id, 'Green Valley Society', 'Baner Road, Baner', '411045', 0, 100, null, 10) returning society_id into l_soc1;
    insert into ka_societies (kitchen_id, name, address, pincode, delivery_charge, min_order_value, free_delivery_above, sort_order)
    values (l_kitchen_id, 'Lake View Towers', 'Pashan-Sus Road', '411021', 20, 150, 300, 20) returning society_id into l_soc2;

    insert into ka_buildings (kitchen_id, society_id, name, sort_order)
    select l_kitchen_id, l_soc1, column_value, rownum * 10 from table(sys.odcivarchar2list('A Wing', 'B Wing', 'C Wing', 'D Wing'));
    insert into ka_buildings (kitchen_id, society_id, name, sort_order)
    select l_kitchen_id, l_soc2, column_value, rownum * 10 from table(sys.odcivarchar2list('Tower 1', 'Tower 2', 'Tower 3'));

    insert into ka_menu_categories (kitchen_id, name, sort_order) values (l_kitchen_id, 'Breakfast', 10) returning category_id into l_bfcat;
    insert into ka_menu_categories (kitchen_id, name, sort_order) values (l_kitchen_id, 'Thali', 20) returning category_id into l_thali;
    insert into ka_menu_categories (kitchen_id, name, sort_order) values (l_kitchen_id, 'Rice and Biryani', 30) returning category_id into l_rice;
    insert into ka_menu_categories (kitchen_id, name, sort_order) values (l_kitchen_id, 'Sweets and Drinks', 40) returning category_id into l_sweet;

    declare
        l_poha number; l_upma number; l_misal number; l_veg_thali number; l_maha_thali number; l_egg_thali number;
        l_dal_rice number; l_veg_biryani number; l_chicken_biryani number; l_sheera number; l_chaas number; l_gulab number;
    begin
        l_poha            := item(l_bfcat, 'Kanda Poha', 'Flattened rice with onion, peanuts and lemon', 40, 'VEG', 5, 30, 10);
        l_upma            := item(l_bfcat, 'Rava Upma', 'Semolina upma with vegetables', 45, 'VEG', 5, 25, 20);
        l_misal           := item(l_bfcat, 'Misal Pav', 'Spicy sprout curry with 2 pav and farsan', 80, 'VEG', 10, 20, 30);
        l_veg_thali       := item(l_thali, 'Veg Thali', '2 sabzi, dal, rice, 3 chapati, salad', 120, 'VEG', 10, 30, 10);
        l_maha_thali      := item(l_thali, 'Maharashtrian Thali', 'Pithla bhakri, bharli vangi, varan bhaat, thecha', 150, 'VEG', 10, 20, 20);
        l_egg_thali       := item(l_thali, 'Egg Curry Thali', 'Egg curry, dal, rice, 3 chapati', 140, 'EGG', 10, 15, 30);
        l_dal_rice        := item(l_rice, 'Dal Khichdi', 'Comforting moong dal khichdi with ghee', 90, 'VEG', 10, 20, 10);
        l_veg_biryani     := item(l_rice, 'Veg Dum Biryani', 'With raita and salan', 160, 'VEG', 15, 20, 20);
        l_chicken_biryani := item(l_rice, 'Chicken Dum Biryani', 'With raita and salan', 220, 'NONVEG', 15, 15, 30);
        l_sheera          := item(l_sweet, 'Sheera', 'Semolina halwa with ghee and dry fruits', 40, 'VEG', 5, 20, 10);
        l_chaas           := item(l_sweet, 'Masala Chaas', 'Spiced buttermilk, 250 ml', 25, 'VEG', 5, 40, 20);
        l_gulab           := item(l_sweet, 'Gulab Jamun (2 pcs)', null, 40, 'VEG', 5, 30, 30);

        -- Today's and tomorrow's daily menu.
        for d in 0 .. 1 loop
            for r in (select l_bf slot_id, l_poha item_id from dual union all select l_bf, l_upma from dual
                      union all select l_bf, l_misal from dual union all select l_bf, l_chaas from dual
                      union all select l_lunch, l_veg_thali from dual union all select l_lunch, l_maha_thali from dual
                      union all select l_lunch, l_egg_thali from dual union all select l_lunch, l_chaas from dual
                      union all select l_lunch, l_gulab from dual
                      union all select l_dinner, l_dal_rice from dual union all select l_dinner, l_veg_biryani from dual
                      union all select l_dinner, l_chicken_biryani from dual union all select l_dinner, l_sheera from dual) loop
                insert into ka_daily_menu (kitchen_id, menu_date, slot_id, item_id, price, max_qty, sort_order)
                select l_kitchen_id, ka_ctx.today + d, r.slot_id, i.item_id, i.price, i.default_max_qty, i.sort_order
                from ka_menu_items i where i.item_id = r.item_id;
            end loop;
        end loop;
        -- Make today's lunch look alive on the dashboard.
        update ka_daily_menu set sold_qty = 18, reserved_qty = 2
         where kitchen_id = l_kitchen_id and menu_date = ka_ctx.today and slot_id = l_lunch and item_id = l_veg_thali;
        update ka_daily_menu set sold_qty = 20
         where kitchen_id = l_kitchen_id and menu_date = ka_ctx.today and slot_id = l_lunch and item_id = l_maha_thali;
    end;

    ka_ctx.clear;
    commit;
exception
    when others then
        ka_ctx.clear;
        rollback;
        raise;
end;
/
