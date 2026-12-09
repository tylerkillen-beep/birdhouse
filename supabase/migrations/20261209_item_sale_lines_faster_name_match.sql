-- Item Lookup: stop the item list timing out now that the full register
-- history is imported.
--
-- item_sale_lines matched each sale line to a menu item by name with a lateral
-- subquery, which re-scanned menu_items (lower/btrim on every row) once per
-- sale line. With years of register sales that is millions of comparisons, and
-- item_sales_catalog hit the statement timeout ("canceling statement due to
-- statement timeout").
--
-- The name -> menu item choice is now worked out once per menu name and joined
-- by hash. Same columns, same matching order (website item id, then Square
-- item, then name, then fallback), same winner when two menu items share a
-- name (not retired, then in Square, then newest).
--
-- Safe to run more than once.

create or replace view public.item_sale_lines as
with raw as (
  -- Website orders
  select o.created_at                                  as sold_at,
         'website'::text                               as channel,
         o.id::text                                    as order_ref,
         case when l.line->>'id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              then (l.line->>'id')::uuid end           as line_menu_item_id,
         null::text                                    as square_item_id,
         null::uuid                                    as fallback_menu_item_id,
         coalesce(nullif(l.line->>'name', ''), 'Unknown item') as item_name,
         v.qty                                         as quantity,
         round(v.unit_cents * v.qty)::bigint           as revenue_cents,
         case when nullif(l.line->>'fullPriceCents', '') is not null
              then greatest(0, round((l.line->>'fullPriceCents')::numeric * v.qty - v.unit_cents * v.qty))::bigint
         end                                           as discount_cents,
         coalesce((select jsonb_agg(coalesce(m->>'name', m#>>'{}'))
                     from jsonb_array_elements(case when jsonb_typeof(l.line->'selectedModifiers') = 'array'
                                                    then l.line->'selectedModifiers' else '[]'::jsonb end) m),
                  '[]'::jsonb)                         as modifier_names,
         'user:' || o.user_id::text                    as customer_key,
         coalesce(nullif(btrim(o.customer_name), ''), nullif(btrim(p.full_name), ''), 'Website customer') as customer_name
    from public.orders o
    cross join lateral jsonb_array_elements(
           case when jsonb_typeof(o.cart_items) = 'array' then o.cart_items else '[]'::jsonb end
         ) as l(line)
    cross join lateral (
      select coalesce(nullif(l.line->>'quantity', '')::numeric, 1) as qty,
             coalesce(nullif(l.line->>'priceCents', '')::numeric,
                      nullif(l.line->>'price', '')::numeric * 100, 0) as unit_cents
    ) v
    left join public.profiles p on p.id = o.user_id
   where o.status in ('paid', 'preparing', 'ready', 'delivered')
     and coalesce(o.order_type, 'menu') <> 'stickers'
     and coalesce(l.line->>'type', '') = ''

  union all

  -- Website orders from before carts held more than one item
  select o.created_at, 'website', o.id::text, null, null, null,
         btrim(regexp_replace(o.drink_name, '\s*\((Hot|Iced)\)\s*$', '', 'i')),
         1,
         round(coalesce(o.total_amount, 0) * 100)::bigint,
         null, '[]'::jsonb,
         'user:' || o.user_id::text,
         coalesce(nullif(btrim(o.customer_name), ''), nullif(btrim(p.full_name), ''), 'Website customer')
    from public.orders o
    left join public.profiles p on p.id = o.user_id
   where o.status in ('paid', 'preparing', 'ready', 'delivered')
     and coalesce(o.order_type, 'menu') <> 'stickers'
     and (o.cart_items is null or jsonb_typeof(o.cart_items) <> 'array' or jsonb_array_length(o.cart_items) = 0)
     and nullif(btrim(o.drink_name), '') is not null

  union all

  -- Register and Square Online
  select sl.closed_at, sl.channel, sl.square_order_id, null, cv.item_id, null,
         case when sl.item_name = 'Custom amount' then coalesce(nullif(cv.item_name, ''), sl.item_name)
              else sl.item_name end,
         sl.quantity,
         sl.net_cents::bigint,
         sl.discount_cents::bigint,
         coalesce((select jsonb_agg(m->>'name') from jsonb_array_elements(sl.modifiers) m), '[]'::jsonb),
         case when sl.square_customer_id is not null then 'square:' || sl.square_customer_id
              else 'anonymous:' || sl.channel end,
         case when sl.square_customer_id is not null then coalesce(nullif(btrim(cn.display_name), ''), 'Square customer')
              when sl.channel = 'square_online' then 'Square Online (no customer attached)'
              else 'Register (no customer attached)' end
    from public.square_sale_lines sl
    left join public.square_catalog_variations cv on cv.variation_id = sl.catalog_object_id
    left join public.square_customer_names cn on cn.square_customer_id = sl.square_customer_id

  union all

  -- Subscription drinks, once staff mark them delivered
  select (sd.delivery_date::timestamp + interval '12 hours') at time zone 'America/Chicago',
         'subscription',
         sd.subscription_id::text || ':' || sd.slot_number || ':' || sd.delivery_date,
         null, null, sds.drink_item_id,
         coalesce(nullif(btrim(sd.drink_name), ''), 'Subscription drink'),
         1, null, null,
         coalesce((select jsonb_agg(coalesce(m->>'name', m#>>'{}'))
                     from jsonb_array_elements(case when jsonb_typeof(sd.drink_modifiers) = 'array'
                                                    then sd.drink_modifiers else '[]'::jsonb end) m),
                  '[]'::jsonb),
         'user:' || s.user_id::text,
         coalesce(nullif(btrim(sd.customer_name), ''), 'Subscriber')
    from public.subscription_deliveries sd
    join public.subscriptions s on s.id = sd.subscription_id
    left join public.subscription_drink_slots sds
           on sds.subscription_id = sd.subscription_id and sds.slot_number = sd.slot_number
   where sd.status = 'delivered'
),
-- One menu item per name, chosen once instead of once per sale line.
name_map as (
  select distinct on (lower(btrim(m.name)))
         lower(btrim(m.name)) as name_key,
         m.id
    from public.menu_items m
   order by lower(btrim(m.name)), m.retired, m.in_square desc, m.created_at desc
)
-- Which menu item each line is: the id the website saved, then the Square item,
-- then the name, and for subscription drinks the drink the slot has now.
select r.sold_at, r.channel, r.order_ref, r.item_name, r.quantity,
       r.revenue_cents, r.discount_cents, r.modifier_names,
       r.customer_key, r.customer_name,
       coalesce(direct.id, by_square.id, by_name.id, fallback.id) as menu_item_id
  from raw r
  left join public.menu_items direct    on direct.id = r.line_menu_item_id
  left join public.menu_items by_square on direct.id is null and by_square.square_item_id = r.square_item_id
  left join name_map by_name            on by_name.name_key = lower(btrim(r.item_name))
  left join public.menu_items fallback  on fallback.id = r.fallback_menu_item_id;

-- Same as before: nobody reads the view directly.
revoke all on public.item_sale_lines from public, anon, authenticated;
