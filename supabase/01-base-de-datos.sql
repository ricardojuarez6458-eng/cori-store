-- =====================================================================
-- Cori Store · Base de datos para Supabase
-- Copia TODO este archivo, pégalo en Supabase > SQL Editor y dale "Run".
-- Se puede volver a correr: no borra datos que ya existan.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Tablas
-- ---------------------------------------------------------------------
create table if not exists public.admins (
  user_id uuid primary key,
  email text,
  created_at timestamptz not null default now()
);

create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  name text not null default 'Cori Store',
  tagline text not null default '',
  whatsapp text not null default '',
  bank text not null default '',
  holder text not null default '',
  clabe text not null default '',
  hold_hours int not null default 4 check (hold_hours between 1 and 72),
  max_pieces int not null default 5 check (max_pieces between 1 and 50)
);

create table if not exists public.categories (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 60),
  parent uuid references public.categories(id) on delete restrict,
  attrs jsonb not null default '[]'::jsonb,
  sort int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 80),
  description text not null default '',
  detail text not null default '',
  price int not null check (price > 0),
  cost int not null default 0 check (cost >= 0),
  category uuid references public.categories(id) on delete restrict,
  variant_label text not null default 'Color',
  attrs jsonb not null default '{}'::jsonb,
  active boolean not null default true,
  sort int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.variants (
  id uuid primary key default gen_random_uuid(),
  product uuid not null references public.products(id) on delete cascade,
  name text not null check (length(trim(name)) between 1 and 60),
  hex text not null default '#cccccc' check (hex ~ '^#[0-9a-fA-F]{6}$'),
  hex2 text check (hex2 is null or hex2 ~ '^#[0-9a-fA-F]{6}$'),
  photo text,
  sort int not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.stock_moves (
  id uuid primary key default gen_random_uuid(),
  variant uuid not null references public.variants(id) on delete cascade,
  qty int not null check (qty <> 0),
  reason text not null default '',
  created_at timestamptz not null default now(),
  created_by uuid
);

create table if not exists public.customers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text not null default '',
  notes text not null default '',
  created_at timestamptz not null default now()
);

create sequence if not exists public.folio_seq;

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  folio text not null unique,
  token uuid not null default gen_random_uuid(),
  customer uuid references public.customers(id),
  origin text not null check (origin in ('web', 'persona')),
  status text not null check (status in ('temporal', 'confirmado', 'vencido', 'cancelado')),
  expires_at timestamptz,
  paused boolean not null default false,
  wa_sent boolean not null default false,
  notice boolean not null default false,
  delivered boolean not null default false,
  delivery text not null default 'persona',
  notes text not null default '',
  created_at timestamptz not null default now(),
  closed_at timestamptz
);

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  variant uuid not null references public.variants(id),
  qty int not null check (qty > 0),
  price int not null check (price >= 0),
  code text
);

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  amount int not null check (amount > 0),
  method text not null check (method in ('transferencia', 'efectivo')),
  created_at timestamptz not null default now()
);

create table if not exists public.promo_codes (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[A-Z0-9-]{3,20}$'),
  active boolean not null default true,
  ends_at date,
  max_uses int check (max_uses is null or max_uses > 0),
  created_at timestamptz not null default now()
);

create table if not exists public.promo_rules (
  code_id uuid not null references public.promo_codes(id) on delete cascade,
  product uuid not null references public.products(id) on delete cascade,
  price int not null check (price > 0),
  primary key (code_id, product)
);

create index if not exists order_items_order_idx on public.order_items(order_id);
create index if not exists order_items_variant_idx on public.order_items(variant);
create index if not exists stock_moves_variant_idx on public.stock_moves(variant);
create index if not exists payments_order_idx on public.payments(order_id);
create index if not exists orders_status_idx on public.orders(status);
create index if not exists customers_phone_idx on public.customers(phone);

-- ---------------------------------------------------------------------
-- 2. Seguridad: nadie lee ni escribe las tablas directo.
--    Todo pasa por las funciones de abajo, que revisan permisos.
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['admins','settings','categories','products','variants','stock_moves','customers','orders','order_items','payments','promo_codes','promo_rules'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on table public.%I from anon, authenticated', t);
  end loop;
end $$;
revoke all on sequence public.folio_seq from anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. Funciones internas
-- ---------------------------------------------------------------------
create or replace function public.ms(ts timestamptz) returns bigint
language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
$$;

create or replace function public.require_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Necesitas entrar al panel con una cuenta de administradora.' using errcode = '42501';
  end if;
end $$;

-- Marca como vencidos los apartados cuyo tiempo ya pasó.
create or replace function public.sweep() returns void
language sql security definer set search_path = public as $$
  update public.orders set status = 'vencido', closed_at = expires_at
  where status = 'temporal' and not paused and expires_at <= now();
$$;

-- Piezas que todavía se pueden apartar de una variante.
create or replace function public.variant_available(p_variant uuid) returns int
language sql stable security definer set search_path = public as $$
  select (coalesce((select sum(qty) from public.stock_moves where variant = p_variant), 0)
        - coalesce((select sum(i.qty) from public.order_items i
                    join public.orders o on o.id = i.order_id
                    where i.variant = p_variant
                      and (o.status = 'confirmado' or (o.status = 'temporal' and (o.paused or o.expires_at > now())))), 0))::int
$$;

create or replace function public.order_owed(p_order uuid) returns int
language sql stable security definer set search_path = public as $$
  select greatest(0, coalesce((select sum(qty * price) from public.order_items where order_id = p_order), 0)
                   - coalesce((select sum(amount) from public.payments where order_id = p_order), 0))::int
$$;

-- Un pedido se cierra cuando está confirmado, entregado y pagado.
create or replace function public.refresh_closed(p_order uuid) returns void
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order;
  if o.status = 'confirmado' then
    if o.delivered and public.order_owed(o.id) = 0 then
      update public.orders set closed_at = coalesce(closed_at, now()) where id = o.id;
    else
      update public.orders set closed_at = null where id = o.id;
    end if;
  end if;
end $$;

-- Precio de un producto con un código, o null si el código no aplica.
create or replace function public.code_price(p_code text, p_product uuid) returns int
language plpgsql stable security definer set search_path = public as $$
declare k public.promo_codes; v_rule int; v_uses int; v_base int;
begin
  select * into k from public.promo_codes where code = upper(trim(coalesce(p_code, '')));
  if not found or not k.active then return null; end if;
  if k.ends_at is not null and (now() at time zone 'America/Mexico_City')::date > k.ends_at then return null; end if;
  if k.max_uses is not null then
    select count(distinct o.id) into v_uses
    from public.orders o join public.order_items i on i.order_id = o.id
    where i.code = k.code and o.status not in ('cancelado', 'vencido');
    if v_uses >= k.max_uses then return null; end if;
  end if;
  select price into v_rule from public.promo_rules where code_id = k.id and product = p_product;
  if v_rule is null then return null; end if;
  select price into v_base from public.products where id = p_product and active;
  if v_base is null then return null; end if;
  return least(v_rule, v_base);
end $$;

create or replace function public.find_customer(p_name text, p_phone text, p_by_name boolean) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if coalesce(p_phone, '') <> '' then
    select id into v_id from public.customers where phone = p_phone order by created_at limit 1;
  end if;
  if v_id is null and p_by_name then
    select id into v_id from public.customers
    where lower(name) = lower(p_name) and (coalesce(p_phone, '') = '' or phone = '')
    order by created_at limit 1;
  end if;
  if v_id is null then
    insert into public.customers (name, phone) values (p_name, coalesce(p_phone, '')) returning id into v_id;
  else
    update public.customers
    set name = p_name, phone = case when phone = '' then coalesce(p_phone, '') else phone end
    where id = v_id;
  end if;
  return v_id;
end $$;

create or replace function public.new_attr_id() returns text
language sql volatile as $$ select substr(md5(random()::text || clock_timestamp()::text), 1, 8) $$;

-- Agrega un valor a las opciones de una característica, si no estaba.
create or replace function public.add_attr_option(p_category uuid, p_attr text, p_value text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(trim(p_value), '') = '' then return; end if;
  update public.categories c
  set attrs = (select jsonb_agg(case when x->>'id' = p_attr and not (coalesce(x->'options', '[]'::jsonb) ? trim(p_value))
                                     then jsonb_set(x, '{options}', coalesce(x->'options', '[]'::jsonb) || to_jsonb(trim(p_value)))
                                     else x end order by n)
               from jsonb_array_elements(c.attrs) with ordinality t(x, n))
  where c.id = p_category and c.attrs @> jsonb_build_array(jsonb_build_object('id', p_attr));
end $$;

create or replace function public.order_view(o public.orders) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'folio', o.folio,
    'token', o.token,
    'status', o.status,
    'expiresAt', public.ms(o.expires_at),
    'paused', o.paused,
    'waSent', o.wa_sent,
    'notice', o.notice,
    'delivered', o.delivered,
    'delivery', o.delivery,
    'createdAt', public.ms(o.created_at),
    'customerName', (select name from public.customers where id = o.customer),
    'total', coalesce((select sum(qty * price) from public.order_items where order_id = o.id), 0),
    'paid', coalesce((select sum(amount) from public.payments where order_id = o.id), 0),
    'items', coalesce((select jsonb_agg(jsonb_build_object(
                'product', pr.name, 'color', va.name, 'hex', va.hex, 'hex2', coalesce(va.hex2, va.hex),
                'qty', i.qty, 'price', i.price, 'code', i.code) order by pr.sort, va.sort)
              from public.order_items i
              join public.variants va on va.id = i.variant
              join public.products pr on pr.id = va.product
              where i.order_id = o.id), '[]'::jsonb),
    'store', (select jsonb_build_object('name', name, 'whatsapp', whatsapp) from public.settings where id = 1),
    'bank', case when o.status in ('temporal', 'confirmado')
                 then (select jsonb_build_object('bank', bank, 'holder', holder, 'clabe', clabe) from public.settings where id = 1)
            end)
$$;

-- ---------------------------------------------------------------------
-- 4. Funciones para la tienda (cualquier visitante)
-- ---------------------------------------------------------------------
create or replace function public.shop_catalog(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.sweep();
  return jsonb_build_object(
    'settings', (select jsonb_build_object('name', name, 'tagline', tagline, 'whatsapp', whatsapp,
                                           'holdHours', hold_hours, 'maxPieces', max_pieces)
                 from public.settings where id = 1),
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'parent', parent, 'attrs', attrs)
                                             order by sort, created_at) from public.categories), '[]'::jsonb),
    'products', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'desc', description, 'capacity', detail,
                                             'price', price, 'cat', category, 'variantLabel', variant_label, 'attrs', attrs,
                                             'active', active) order by sort, created_at)
                          from public.products where active), '[]'::jsonb),
    'variants', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'product', v.product, 'color', v.name,
                                             'hex', v.hex, 'hex2', coalesce(v.hex2, v.hex), 'photo', v.photo,
                                             'order', v.sort, 'active', v.active,
                                             'avail', greatest(public.variant_available(v.id), 0)) order by v.sort, v.created_at)
                          from public.variants v join public.products pr on pr.id = v.product
                          where v.active and pr.active), '[]'::jsonb));
end $$;

create or replace function public.shop_check_code(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_product uuid; v_price int;
begin
  if coalesce(p->>'product', '') !~ '^[0-9a-fA-F-]{36}$' then return null; end if;
  v_product := (p->>'product')::uuid;
  v_price := public.code_price(p->>'code', v_product);
  if v_price is null then return null; end if;
  return jsonb_build_object('code', upper(trim(p->>'code')), 'price', v_price);
end $$;

create or replace function public.shop_reserve(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s public.settings;
  v_name text := left(trim(coalesce(p->>'name', '')), 80);
  v_phone text := regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g');
  v_delivery text := coalesce(p->>'delivery', 'persona');
  v_notes text := left(trim(coalesce(p->>'notes', '')), 500);
  v_items jsonb := coalesce(p->'items', '[]'::jsonb);
  v_total int;
  v_avail int;
  v_price int;
  v_code text;
  v_cid uuid;
  v_order public.orders;
  it record;
begin
  perform public.sweep();
  select * into s from public.settings where id = 1;
  if v_name = '' then raise exception 'Escribe tu nombre.'; end if;
  if length(v_phone) <> 10 then raise exception 'Escribe tu WhatsApp a 10 dígitos, sin +52.'; end if;
  if v_delivery not in ('persona', 'punto', 'envio') then v_delivery := 'persona'; end if;
  if jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) = 0 then raise exception 'Tu apartado está vacío.'; end if;
  if exists (select 1 from jsonb_array_elements(v_items) x
             where coalesce(x->>'variant', '') !~ '^[0-9a-fA-F-]{36}$' or coalesce(x->>'qty', '') !~ '^[0-9]{1,3}$' or (x->>'qty')::int < 1) then
    raise exception 'Revisa las piezas de tu apartado.';
  end if;
  select sum((x->>'qty')::int) into v_total from jsonb_array_elements(v_items) x;
  if v_total > s.max_pieces then
    raise exception 'Puedes apartar hasta % piezas. Si desea más piezas, comuníquese por WhatsApp.', s.max_pieces;
  end if;

  -- Bloquea las variantes para que dos personas no aparten la última pieza al mismo tiempo.
  perform 1 from public.variants
  where id in (select (x->>'variant')::uuid from jsonb_array_elements(v_items) x) order by id for update;

  for it in
    select t.variant, sum(t.qty)::int as qty, va.name as vname, va.active as vactive, pr.active as pactive
    from (select (x->>'variant')::uuid as variant, (x->>'qty')::int as qty from jsonb_array_elements(v_items) x) t
    left join public.variants va on va.id = t.variant
    left join public.products pr on pr.id = va.product
    group by t.variant, va.name, va.active, pr.active
  loop
    if it.vname is null or not it.vactive or not it.pactive then
      raise exception 'Una de las piezas ya no está disponible. Actualiza la página.';
    end if;
    v_avail := public.variant_available(it.variant);
    if it.qty > v_avail then
      raise exception 'Ya solo quedan % de %. Ajusta tu apartado.', greatest(v_avail, 0), it.vname;
    end if;
  end loop;

  v_cid := public.find_customer(v_name, v_phone, false);
  insert into public.orders (folio, customer, origin, status, expires_at, delivery, notes)
  values ('A-' || lpad(nextval('public.folio_seq')::text, 3, '0'), v_cid, 'web', 'temporal',
          now() + make_interval(hours => s.hold_hours), v_delivery, v_notes)
  returning * into v_order;

  for it in
    select t.variant, sum(t.qty)::int as qty, pr.id as product, pr.name as pname, pr.price
    from (select (x->>'variant')::uuid as variant, (x->>'qty')::int as qty from jsonb_array_elements(v_items) x) t
    join public.variants va on va.id = t.variant
    join public.products pr on pr.id = va.product
    group by t.variant, pr.id, pr.name, pr.price
  loop
    v_code := nullif(upper(trim(coalesce(p->'codes'->>(it.product::text), ''))), '');
    v_price := it.price;
    if v_code is not null then
      v_price := public.code_price(v_code, it.product);
      if v_price is null then
        raise exception 'El código % ya no es válido para %. Quítalo e intenta de nuevo.', v_code, it.pname;
      end if;
    end if;
    insert into public.order_items (order_id, variant, qty, price, code)
    values (v_order.id, it.variant, it.qty, v_price, v_code);
  end loop;

  return jsonb_build_object('folio', v_order.folio, 'token', v_order.token);
end $$;

create or replace function public.shop_order(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  perform public.sweep();
  select * into o from public.orders where folio = p->>'folio' and token::text = lower(coalesce(p->>'token', ''));
  if not found then raise exception 'No encontramos ese apartado. Revisa el link que te llegó.'; end if;
  return public.order_view(o);
end $$;

create or replace function public.shop_order_event(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o public.orders;
begin
  perform public.sweep();
  select * into o from public.orders where folio = p->>'folio' and token::text = lower(coalesce(p->>'token', '')) for update;
  if not found then raise exception 'No encontramos ese apartado. Revisa el link que te llegó.'; end if;
  if o.status = 'temporal' then
    if p->>'event' = 'wa' then
      update public.orders set wa_sent = true where id = o.id returning * into o;
    elsif p->>'event' = 'transfer' and o.wa_sent then
      update public.orders set notice = true, paused = true where id = o.id returning * into o;
    end if;
  end if;
  return public.order_view(o);
end $$;

-- ---------------------------------------------------------------------
-- 5. Funciones del panel (solo administradoras)
-- ---------------------------------------------------------------------
create or replace function public.admin_me(p jsonb default '{}'::jsonb) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('admin', public.is_admin())
$$;

create or replace function public.admin_dump(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.require_admin();
  perform public.sweep();
  return jsonb_build_object(
    'settings', (select jsonb_build_object('name', name, 'tagline', tagline, 'whatsapp', whatsapp, 'bank', bank,
                                           'holder', holder, 'clabe', clabe, 'holdHours', hold_hours, 'maxPieces', max_pieces)
                 from public.settings where id = 1),
    'categories', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'parent', parent, 'attrs', attrs)
                                             order by sort, created_at) from public.categories), '[]'::jsonb),
    'products', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'desc', description, 'capacity', detail,
                                             'price', price, 'cost', cost, 'cat', category, 'variantLabel', variant_label,
                                             'attrs', attrs, 'active', active) order by sort, created_at)
                          from public.products), '[]'::jsonb),
    'variants', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'product', product, 'color', name, 'hex', hex,
                                             'hex2', coalesce(hex2, hex), 'photo', photo, 'order', sort, 'active', active)
                                             order by sort, created_at) from public.variants), '[]'::jsonb),
    'moves', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'variant', variant, 'qty', qty, 'reason', reason,
                                          'at', public.ms(created_at)) order by created_at) from public.stock_moves), '[]'::jsonb),
    'customers', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'phone', phone, 'notes', notes)
                                            order by created_at) from public.customers), '[]'::jsonb),
    'orders', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', o.id, 'folio', o.folio, 'customer', o.customer, 'origin', o.origin, 'status', o.status,
                  'expiresAt', public.ms(o.expires_at), 'paused', o.paused, 'waSent', o.wa_sent, 'notice', o.notice,
                  'delivered', o.delivered, 'delivery', o.delivery, 'notes', o.notes,
                  'createdAt', public.ms(o.created_at), 'closedAt', public.ms(o.closed_at),
                  'items', coalesce((select jsonb_agg(jsonb_build_object('variant', i.variant, 'qty', i.qty, 'price', i.price, 'code', i.code))
                                     from public.order_items i where i.order_id = o.id), '[]'::jsonb))
                  order by o.created_at) from public.orders o), '[]'::jsonb),
    'payments', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'order', order_id, 'amount', amount, 'method', method,
                                             'at', public.ms(created_at)) order by created_at) from public.payments), '[]'::jsonb),
    'codes', coalesce((select jsonb_agg(jsonb_build_object(
                  'id', k.id, 'code', k.code, 'active', k.active, 'endsAt', k.ends_at, 'maxUses', k.max_uses,
                  'rules', coalesce((select jsonb_agg(jsonb_build_object('product', r.product, 'price', r.price))
                                     from public.promo_rules r where r.code_id = k.id), '[]'::jsonb))
                  order by k.created_at) from public.promo_codes k), '[]'::jsonb));
end $$;

create or replace function public.admin_order(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  o public.orders;
  v_act text := coalesce(p->>'action', '');
  v_hours int;
  v_owed int;
  v_avail int;
  it record;
begin
  perform public.require_admin();
  perform public.sweep();
  select * into o from public.orders where id::text = coalesce(p->>'id', '') for update;
  if not found then raise exception 'No encontramos ese pedido.'; end if;

  if v_act in ('confirm', 'confirm_paid') then
    if o.status <> 'temporal' then raise exception 'Ese apartado ya cambió. Revisa la lista.'; end if;
    update public.orders set status = 'confirmado', paused = false, notice = false, expires_at = null, closed_at = null where id = o.id;
    if v_act = 'confirm_paid' then
      v_owed := public.order_owed(o.id);
      if v_owed > 0 then insert into public.payments (order_id, amount, method) values (o.id, v_owed, 'transferencia'); end if;
    end if;
  elsif v_act = 'extend' then
    if o.status <> 'temporal' then raise exception 'Ese apartado ya cambió. Revisa la lista.'; end if;
    v_hours := coalesce(nullif(p->>'hours', '')::int, 0);
    if v_hours < 1 or v_hours > 72 then raise exception 'Elige de 1 a 72 horas.'; end if;
    update public.orders set expires_at = greatest(now(), expires_at) + make_interval(hours => v_hours) where id = o.id;
  elsif v_act in ('deliver', 'undeliver') then
    if o.status <> 'confirmado' then raise exception 'Primero confirma el pedido.'; end if;
    update public.orders set delivered = (v_act = 'deliver') where id = o.id;
  elsif v_act = 'cancel' then
    if o.status not in ('temporal', 'confirmado') then raise exception 'Ese pedido ya está cerrado.'; end if;
    update public.orders set status = 'cancelado', notice = false, paused = false, closed_at = now() where id = o.id;
  elsif v_act = 'reactivate' then
    if o.status <> 'vencido' then raise exception 'Solo se pueden reactivar apartados vencidos.'; end if;
    perform 1 from public.variants where id in (select variant from public.order_items where order_id = o.id) order by id for update;
    for it in
      select i.variant, sum(i.qty)::int as qty, max(va.name) as vname
      from public.order_items i join public.variants va on va.id = i.variant
      where i.order_id = o.id group by i.variant
    loop
      v_avail := public.variant_available(it.variant);
      if it.qty > v_avail then raise exception 'Ya no hay suficientes piezas de %.', it.vname; end if;
    end loop;
    update public.orders set status = 'confirmado', paused = false, notice = false, expires_at = null, closed_at = null where id = o.id;
  else
    raise exception 'Acción no válida.';
  end if;

  perform public.refresh_closed(o.id);
  return jsonb_build_object('folio', o.folio,
                            'closed', (select closed_at is not null from public.orders where id = o.id and status = 'confirmado'));
end $$;

create or replace function public.admin_pay(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare o public.orders; v_amount int; v_method text := coalesce(p->>'method', 'efectivo'); v_owed int;
begin
  perform public.require_admin();
  select * into o from public.orders where id::text = coalesce(p->>'id', '') for update;
  if not found then raise exception 'No encontramos ese pedido.'; end if;
  if o.status <> 'confirmado' then raise exception 'Primero confirma el pedido.'; end if;
  if coalesce(p->>'amount', '') !~ '^[0-9]{1,7}$' then raise exception 'Escribe un monto válido.'; end if;
  v_amount := (p->>'amount')::int;
  v_owed := public.order_owed(o.id);
  if v_amount < 1 then raise exception 'Escribe un monto mayor a $0.'; end if;
  if v_amount > v_owed then raise exception 'El monto es mayor a lo que falta ($%).', v_owed; end if;
  if v_method not in ('transferencia', 'efectivo') then v_method := 'efectivo'; end if;
  insert into public.payments (order_id, amount, method) values (o.id, v_amount, v_method);
  perform public.refresh_closed(o.id);
  return jsonb_build_object('folio', o.folio, 'owed', public.order_owed(o.id));
end $$;

create or replace function public.admin_sale(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_name text := left(trim(coalesce(p->>'name', '')), 80);
  v_phone text := regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g');
  v_items jsonb := coalesce(p->'items', '[]'::jsonb);
  v_pay text := coalesce(p->>'pay', 'no');
  v_method text := coalesce(p->>'method', 'efectivo');
  v_amount int := 0;
  v_total int;
  v_avail int;
  v_cid uuid;
  v_order public.orders;
  it record;
begin
  perform public.require_admin();
  perform public.sweep();
  if v_name = '' then raise exception 'Escribe el nombre del cliente.'; end if;
  if v_phone <> '' and length(v_phone) <> 10 then raise exception 'El WhatsApp debe tener 10 dígitos.'; end if;
  if v_method not in ('transferencia', 'efectivo') then v_method := 'efectivo'; end if;
  if jsonb_typeof(v_items) <> 'array' or jsonb_array_length(v_items) = 0 then raise exception 'Elige al menos una pieza.'; end if;
  if exists (select 1 from jsonb_array_elements(v_items) x
             where coalesce(x->>'variant', '') !~ '^[0-9a-fA-F-]{36}$'
                or coalesce(x->>'qty', '') !~ '^[0-9]{1,4}$' or (x->>'qty')::int < 1
                or coalesce(x->>'price', '') !~ '^[0-9]{1,7}$' or (x->>'price')::int < 1) then
    raise exception 'Revisa las piezas y los precios.';
  end if;

  perform 1 from public.variants
  where id in (select (x->>'variant')::uuid from jsonb_array_elements(v_items) x) order by id for update;
  for it in
    select t.variant, sum(t.qty)::int as qty, va.name as vname
    from (select (x->>'variant')::uuid as variant, (x->>'qty')::int as qty from jsonb_array_elements(v_items) x) t
    left join public.variants va on va.id = t.variant
    group by t.variant, va.name
  loop
    if it.vname is null then raise exception 'Una de las piezas ya no existe.'; end if;
    v_avail := public.variant_available(it.variant);
    if it.qty > v_avail then raise exception 'Solo quedan % de %.', greatest(v_avail, 0), it.vname; end if;
  end loop;

  v_cid := public.find_customer(v_name, v_phone, true);
  insert into public.orders (folio, customer, origin, status, delivered, delivery, notes)
  values ('P-' || lpad(nextval('public.folio_seq')::text, 3, '0'), v_cid, 'persona', 'confirmado',
          coalesce((p->>'delivered')::boolean, false), 'persona', left(trim(coalesce(p->>'notes', '')), 500))
  returning * into v_order;
  insert into public.order_items (order_id, variant, qty, price)
  select v_order.id, (x->>'variant')::uuid, sum((x->>'qty')::int), (x->>'price')::int
  from jsonb_array_elements(v_items) x group by (x->>'variant')::uuid, (x->>'price')::int;

  select sum(qty * price) into v_total from public.order_items where order_id = v_order.id;
  if v_pay = 'full' then
    v_amount := v_total;
  elsif v_pay = 'part' then
    if coalesce(p->>'amount', '') !~ '^[0-9]{1,7}$' then raise exception 'Escribe el monto del abono.'; end if;
    v_amount := (p->>'amount')::int;
    if v_amount < 1 or v_amount >= v_total then raise exception 'El abono debe ser mayor a $0 y menor a $%.', v_total; end if;
  end if;
  if v_amount > 0 then insert into public.payments (order_id, amount, method) values (v_order.id, v_amount, v_method); end if;
  perform public.refresh_closed(v_order.id);
  return jsonb_build_object('folio', v_order.folio,
                            'closed', (select closed_at is not null from public.orders where id = v_order.id));
end $$;

create or replace function public.admin_save_category(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := case when coalesce(p->>'id', '') = '' then null else (p->>'id')::uuid end;
  v_name text := left(trim(coalesce(p->>'name', '')), 60);
  v_parent uuid := case when coalesce(p->>'parent', '') = '' then null else (p->>'parent')::uuid end;
  v_attrs jsonb;
  r record;
begin
  perform public.require_admin();
  if v_name = '' then raise exception 'Escribe el nombre de la categoría.'; end if;
  if v_parent is not null and not exists (select 1 from public.categories where id = v_parent) then
    raise exception 'La categoría de arriba ya no existe.';
  end if;
  if v_id is not null and v_parent is not null and v_parent in (
      with recursive t as (select v_id as id union all select c.id from public.categories c join t on c.parent = t.id)
      select id from t) then
    raise exception 'Una categoría no puede ir dentro de sí misma.';
  end if;

  -- Características: [{id, name, options:[...]}]
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', coalesce(nullif(a->>'id', ''), public.new_attr_id()),
           'name', left(trim(a->>'name'), 40),
           'options', coalesce((select jsonb_agg(o order by n)
                                from (select trim(o) as o, min(n) as n
                                      from jsonb_array_elements_text(coalesce(a->'options', '[]'::jsonb)) with ordinality z(o, n)
                                      where trim(o) <> '' group by trim(o)) q), '[]'::jsonb)) order by an), '[]'::jsonb)
  into v_attrs
  from jsonb_array_elements(coalesce(p->'attrs', '[]'::jsonb)) with ordinality w(a, an)
  where trim(coalesce(a->>'name', '')) <> '';

  if v_id is null then
    insert into public.categories (name, parent, attrs, sort)
    values (v_name, v_parent, v_attrs, coalesce((select max(sort) + 1 from public.categories), 0))
    returning id into v_id;
  else
    update public.categories set name = v_name, parent = v_parent, attrs = v_attrs where id = v_id;
    if not found then raise exception 'Esa categoría ya no existe.'; end if;
  end if;

  for r in select key, trim(value) as val from jsonb_each_text(coalesce(p->'subNames', '{}'::jsonb)) loop
    if r.val <> '' then update public.categories set name = left(r.val, 60) where id::text = r.key and parent = v_id; end if;
  end loop;

  insert into public.categories (name, parent, sort)
  select distinct on (lower(trim(n))) left(trim(n), 60), v_id, coalesce((select max(sort) from public.categories), 0) + ord
  from jsonb_array_elements_text(coalesce(p->'newSubs', '[]'::jsonb)) with ordinality z(n, ord)
  where trim(n) <> ''
    and not exists (select 1 from public.categories c where c.parent = v_id and lower(c.name) = lower(trim(n)))
  order by lower(trim(n)), ord;

  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.admin_delete_category(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c public.categories;
begin
  perform public.require_admin();
  select * into c from public.categories where id::text = coalesce(p->>'id', '');
  if not found then raise exception 'Esa categoría ya no existe.'; end if;
  if exists (select 1 from public.categories where parent = c.id) or exists (select 1 from public.products where category = c.id) then
    raise exception 'Para borrarla, primero mueve sus productos y subcategorías.';
  end if;
  delete from public.categories where id = c.id;
  return jsonb_build_object('name', c.name);
end $$;

create or replace function public.admin_save_product(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := case when coalesce(p->>'id', '') = '' then null else (p->>'id')::uuid end;
  v_name text := left(trim(coalesce(p->>'name', '')), 80);
  v_price int;
  v_cost int;
  v_parent uuid := null;
  v_top uuid := null;
  v_cid uuid;
  v_attrs jsonb := '{}'::jsonb;
  v_extra jsonb := '{}'::jsonb;
  v_aid text;
  v_nm text;
  v_val text;
  e jsonb;
begin
  perform public.require_admin();
  if v_name = '' then raise exception 'Escribe el nombre del producto.'; end if;
  if coalesce(p->>'price', '') !~ '^[0-9]{1,7}$' or (p->>'price')::int < 1 then raise exception 'El precio debe ser mayor a $0.'; end if;
  v_price := (p->>'price')::int;
  v_cost := case when coalesce(p->>'cost', '') ~ '^[0-9]{1,7}$' then (p->>'cost')::int else 0 end;
  if jsonb_array_length(coalesce(p->'path', '[]'::jsonb)) = 0 then raise exception 'Elige o crea una categoría.'; end if;

  -- Ruta de categorías: cada paso es {id} (existente) o {name} (nueva).
  for e in select value from jsonb_array_elements(p->'path') loop
    v_cid := null;
    if coalesce(e->>'id', '') <> '' then
      select id into v_cid from public.categories where id::text = e->>'id' and parent is not distinct from v_parent;
      if v_cid is null then raise exception 'La categoría elegida ya no existe. Cierra y vuelve a abrir el formulario.'; end if;
    else
      v_nm := left(trim(coalesce(e->>'name', '')), 60);
      if v_nm = '' then raise exception 'Escribe el nombre de la categoría nueva.'; end if;
      select id into v_cid from public.categories where parent is not distinct from v_parent and lower(name) = lower(v_nm);
      if v_cid is null then
        insert into public.categories (name, parent, sort)
        values (v_nm, v_parent, coalesce((select max(sort) + 1 from public.categories), 0)) returning id into v_cid;
      end if;
    end if;
    v_parent := v_cid;
    if v_top is null then v_top := v_cid; end if;
  end loop;

  -- Valores nuevos para características que ya existen.
  for e in select value from jsonb_array_elements(coalesce(p->'newOptions', '[]'::jsonb)) loop
    perform public.add_attr_option(c.id, e->>'attr', e->>'value')
    from public.categories c where c.attrs @> jsonb_build_array(jsonb_build_object('id', e->>'attr'));
  end loop;

  -- Características nuevas: se guardan en la categoría principal.
  for e in select value from jsonb_array_elements(coalesce(p->'newAttrs', '[]'::jsonb)) loop
    v_nm := left(trim(coalesce(e->>'name', '')), 40);
    v_val := left(trim(coalesce(e->>'value', '')), 60);
    continue when v_nm = '';
    v_aid := null;
    select x->>'id' into v_aid from public.categories c, jsonb_array_elements(c.attrs) x
    where c.id = v_top and lower(x->>'name') = lower(v_nm) limit 1;
    if v_aid is null then
      v_aid := public.new_attr_id();
      update public.categories
      set attrs = attrs || jsonb_build_array(jsonb_build_object('id', v_aid, 'name', v_nm,
                    'options', case when v_val = '' then '[]'::jsonb else jsonb_build_array(v_val) end))
      where id = v_top;
    else
      perform public.add_attr_option(v_top, v_aid, v_val);
    end if;
    if v_val <> '' then v_extra := v_extra || jsonb_build_object(v_aid, v_val); end if;
  end loop;

  -- Solo se guardan valores de características que pertenecen a la ruta elegida.
  select coalesce(jsonb_object_agg(kv.key, left(trim(kv.value), 60)), '{}'::jsonb) into v_attrs
  from jsonb_each_text(coalesce(p->'attrs', '{}'::jsonb)) kv
  where trim(kv.value) <> ''
    and exists (with recursive ch as (
                  select id, parent, attrs from public.categories where id = v_parent
                  union all
                  select c.id, c.parent, c.attrs from public.categories c join ch on c.id = ch.parent)
                select 1 from ch, jsonb_array_elements(ch.attrs) x where x->>'id' = kv.key);
  v_attrs := v_attrs || v_extra;

  if v_id is null then
    insert into public.products (name, description, detail, price, cost, category, variant_label, attrs, active, sort)
    values (v_name, left(coalesce(p->>'desc', ''), 2000), left(trim(coalesce(p->>'capacity', '')), 80), v_price, v_cost, v_parent,
            coalesce(nullif(left(trim(p->>'variantLabel'), 30), ''), 'Color'), v_attrs, coalesce((p->>'active')::boolean, true),
            coalesce((select max(sort) + 1 from public.products), 0))
    returning id into v_id;
  else
    update public.products
    set name = v_name, description = left(coalesce(p->>'desc', ''), 2000), detail = left(trim(coalesce(p->>'capacity', '')), 80),
        price = v_price, cost = v_cost, category = v_parent,
        variant_label = coalesce(nullif(left(trim(p->>'variantLabel'), 30), ''), 'Color'),
        attrs = v_attrs, active = coalesce((p->>'active')::boolean, true)
    where id = v_id;
    if not found then raise exception 'Ese producto ya no existe.'; end if;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.admin_save_variant(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := case when coalesce(p->>'id', '') = '' then null else (p->>'id')::uuid end;
  v_name text := left(trim(coalesce(p->>'color', '')), 60);
  v_hex text := case when coalesce(p->>'hex', '') ~ '^#[0-9a-fA-F]{6}$' then p->>'hex' else '#cccccc' end;
  v_hex2 text := case when coalesce(p->>'hex2', '') ~ '^#[0-9a-fA-F]{6}$' then p->>'hex2' else null end;
  v_photo text := nullif(left(trim(coalesce(p->>'photo', '')), 500), '');
  v_qty int := case when coalesce(p->>'qty', '') ~ '^[0-9]{1,5}$' then (p->>'qty')::int else 0 end;
begin
  perform public.require_admin();
  if v_name = '' then raise exception 'Escribe el nombre.'; end if;
  if v_id is null then
    if not exists (select 1 from public.products where id::text = coalesce(p->>'product', '')) then
      raise exception 'Ese producto ya no existe.';
    end if;
    insert into public.variants (product, name, hex, hex2, photo, active, sort)
    values ((p->>'product')::uuid, v_name, v_hex, v_hex2, v_photo, coalesce((p->>'active')::boolean, true),
            coalesce((select max(sort) + 1 from public.variants), 0))
    returning id into v_id;
    if v_qty > 0 then
      insert into public.stock_moves (variant, qty, reason, created_by) values (v_id, v_qty, 'Inventario inicial', auth.uid());
    end if;
  else
    update public.variants set name = v_name, hex = v_hex, hex2 = v_hex2, photo = v_photo,
                               active = coalesce((p->>'active')::boolean, true)
    where id = v_id;
    if not found then raise exception 'Esa variante ya no existe.'; end if;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.admin_stock_in(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_qty int; v_n int;
begin
  perform public.require_admin();
  if coalesce(p->>'qty', '') !~ '^[0-9]{1,5}$' or (p->>'qty')::int < 1 then raise exception 'Escribe cuántas piezas llegaron de cada uno.'; end if;
  v_qty := (p->>'qty')::int;
  insert into public.stock_moves (variant, qty, reason, created_by)
  select va.id, v_qty, left(coalesce(nullif(trim(p->>'reason'), ''), 'Renovación de inventario'), 200), auth.uid()
  from public.variants va
  where va.id::text in (select jsonb_array_elements_text(coalesce(p->'variants', '[]'::jsonb)));
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'Marca al menos uno.'; end if;
  return jsonb_build_object('rows', v_n, 'pieces', v_n * v_qty);
end $$;

create or replace function public.admin_stock_adjust(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare va public.variants; v_qty int; v_avail int;
begin
  perform public.require_admin();
  perform public.sweep();
  select * into va from public.variants where id::text = coalesce(p->>'variant', '') for update;
  if not found then raise exception 'Esa variante ya no existe.'; end if;
  if coalesce(p->>'qty', '') !~ '^-?[0-9]{1,5}$' or (p->>'qty')::int = 0 then raise exception 'Escribe cuántas piezas.'; end if;
  v_qty := (p->>'qty')::int;
  v_avail := public.variant_available(va.id);
  if v_qty < 0 and v_avail + v_qty < 0 then
    raise exception 'Solo hay % disponibles de %. Si la pieza estaba apartada, cancela primero ese pedido.', greatest(v_avail, 0), va.name;
  end if;
  insert into public.stock_moves (variant, qty, reason, created_by)
  values (va.id, v_qty, left(coalesce(nullif(trim(p->>'reason'), ''), 'Ajuste'), 200), auth.uid());
  return jsonb_build_object('available', v_avail + v_qty);
end $$;

create or replace function public.admin_save_code(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := case when coalesce(p->>'id', '') = '' then null else (p->>'id')::uuid end;
  v_code text := upper(trim(coalesce(p->>'code', '')));
  v_old text;
  v_ends date;
  v_max int;
  r record;
begin
  perform public.require_admin();
  if v_code !~ '^[A-Z0-9-]{3,20}$' then raise exception 'Usa de 3 a 20 letras o números, sin espacios ni acentos.'; end if;
  if exists (select 1 from public.promo_codes where code = v_code and id is distinct from v_id) then
    raise exception 'Ya existe un código con ese nombre.';
  end if;
  if coalesce(p->>'endsAt', '') <> '' then
    if p->>'endsAt' !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Elige una fecha válida.'; end if;
    v_ends := (p->>'endsAt')::date;
  end if;
  if coalesce(p->>'maxUses', '') <> '' then
    if p->>'maxUses' !~ '^[0-9]{1,6}$' or (p->>'maxUses')::int < 1 then raise exception 'Los usos máximos deben ser 1 o más.'; end if;
    v_max := (p->>'maxUses')::int;
  end if;
  if jsonb_array_length(coalesce(p->'rules', '[]'::jsonb)) = 0 then raise exception 'Marca al menos un producto.'; end if;
  for r in
    select pr.id, pr.name, pr.price as base, x->>'price' as price
    from jsonb_array_elements(p->'rules') x left join public.products pr on pr.id::text = x->>'product'
  loop
    if r.id is null then raise exception 'Uno de los productos ya no existe.'; end if;
    if coalesce(r.price, '') !~ '^[0-9]{1,7}$' or r.price::int < 1 then raise exception 'Escribe el precio con código de %.', r.name; end if;
    if r.price::int > r.base then raise exception 'El precio con código de % no puede ser mayor a su precio normal ($%).', r.name, r.base; end if;
  end loop;

  if v_id is null then
    insert into public.promo_codes (code, ends_at, max_uses) values (v_code, v_ends, v_max) returning id into v_id;
  else
    select code into v_old from public.promo_codes where id = v_id;
    if v_old is null then raise exception 'Ese código ya no existe.'; end if;
    update public.promo_codes set code = v_code, ends_at = v_ends, max_uses = v_max where id = v_id;
    if v_old <> v_code then update public.order_items set code = v_code where code = v_old; end if;
  end if;
  delete from public.promo_rules where code_id = v_id;
  insert into public.promo_rules (code_id, product, price)
  select distinct on ((x->>'product')) v_id, (x->>'product')::uuid, (x->>'price')::int
  from jsonb_array_elements(p->'rules') x;
  return jsonb_build_object('id', v_id, 'code', v_code);
end $$;

create or replace function public.admin_code_active(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.require_admin();
  update public.promo_codes set active = coalesce((p->>'active')::boolean, false) where id::text = coalesce(p->>'id', '');
  if not found then raise exception 'Ese código ya no existe.'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_delete_code(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare k public.promo_codes;
begin
  perform public.require_admin();
  select * into k from public.promo_codes where id::text = coalesce(p->>'id', '');
  if not found then raise exception 'Ese código ya no existe.'; end if;
  if exists (select 1 from public.order_items where code = k.code) then
    raise exception 'Ese código ya se usó; mejor pausalo.';
  end if;
  delete from public.promo_codes where id = k.id;
  return jsonb_build_object('code', k.code);
end $$;

create or replace function public.admin_save_settings(p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_w text := regexp_replace(coalesce(p->>'whatsapp', ''), '\D', '', 'g');
begin
  perform public.require_admin();
  if trim(coalesce(p->>'name', '')) = '' then raise exception 'Escribe el nombre de la tienda.'; end if;
  if v_w <> '' and length(v_w) <> 10 then raise exception 'El WhatsApp debe tener 10 dígitos.'; end if;
  if coalesce(p->>'holdHours', '') !~ '^[0-9]{1,2}$' or (p->>'holdHours')::int not between 1 and 72 then
    raise exception 'Las horas del apartado van de 1 a 72.';
  end if;
  if coalesce(p->>'maxPieces', '') !~ '^[0-9]{1,2}$' or (p->>'maxPieces')::int not between 1 and 50 then
    raise exception 'El máximo de piezas va de 1 a 50.';
  end if;
  insert into public.settings (id) values (1) on conflict (id) do nothing;
  update public.settings
  set name = left(trim(p->>'name'), 60), tagline = left(trim(coalesce(p->>'tagline', '')), 200), whatsapp = v_w,
      bank = left(trim(coalesce(p->>'bank', '')), 60), holder = left(trim(coalesce(p->>'holder', '')), 80),
      clabe = left(trim(coalesce(p->>'clabe', '')), 30),
      hold_hours = (p->>'holdHours')::int, max_pieces = (p->>'maxPieces')::int
  where id = 1;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 6. Permisos: quién puede llamar qué
-- ---------------------------------------------------------------------
revoke all on all functions in schema public from public, anon, authenticated;
grant execute on function public.shop_catalog(jsonb), public.shop_check_code(jsonb), public.shop_reserve(jsonb),
                          public.shop_order(jsonb), public.shop_order_event(jsonb)
  to anon, authenticated;
grant execute on function public.admin_me(jsonb), public.admin_dump(jsonb), public.admin_order(jsonb), public.admin_pay(jsonb),
                          public.admin_sale(jsonb), public.admin_save_category(jsonb), public.admin_delete_category(jsonb),
                          public.admin_save_product(jsonb), public.admin_save_variant(jsonb), public.admin_stock_in(jsonb),
                          public.admin_stock_adjust(jsonb), public.admin_save_code(jsonb), public.admin_code_active(jsonb),
                          public.admin_delete_code(jsonb), public.admin_save_settings(jsonb), public.is_admin()
  to authenticated;

-- ---------------------------------------------------------------------
-- 7. Fotos: una carpeta pública; solo las administradoras suben
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('fotos', 'fotos', true)
on conflict (id) do update set public = true;

drop policy if exists "Cori: administradoras suben fotos" on storage.objects;
create policy "Cori: administradoras suben fotos" on storage.objects
  for insert to authenticated with check (bucket_id = 'fotos' and public.is_admin());

drop policy if exists "Cori: administradoras borran fotos" on storage.objects;
create policy "Cori: administradoras borran fotos" on storage.objects
  for delete to authenticated using (bucket_id = 'fotos' and public.is_admin());

-- ---------------------------------------------------------------------
-- 8. Datos iniciales (solo se agregan si no existen)
-- ---------------------------------------------------------------------
insert into public.settings (id, name, tagline)
values (1, 'Cori Store', 'Termos Owala FreeSip de 32 oz. Apártalo aquí y paga por transferencia.')
on conflict (id) do nothing;

insert into public.categories (id, name, parent, sort) values
  ('00000000-0000-4000-8000-000000000001', 'Termos', null, 0),
  ('00000000-0000-4000-8000-000000000002', 'FreeSip', '00000000-0000-4000-8000-000000000001', 1),
  ('00000000-0000-4000-8000-000000000003', '32 oz', '00000000-0000-4000-8000-000000000002', 2)
on conflict (id) do nothing;

insert into public.products (id, name, description, detail, price, cost, category, variant_label, sort)
values ('00000000-0000-4000-8000-000000000010', 'FreeSip 32 oz',
        'Termo de acero inoxidable con aislamiento, popote integrado y boquilla para tomar a sorbos. Tapa con botón y seguro, y asa para cargarlo.',
        '32 oz (946 ml)', 360, 200, '00000000-0000-4000-8000-000000000003', 'Color', 0)
on conflict (id) do nothing;

insert into public.variants (id, product, name, hex, hex2, photo, sort) values
  ('00000000-0000-4000-8000-000000000101', '00000000-0000-4000-8000-000000000010', 'Azul rey y azul claro', '#2b448f', '#71b3c9', 'fotos/azulrey-azulclaro.jpg', 1),
  ('00000000-0000-4000-8000-000000000102', '00000000-0000-4000-8000-000000000010', 'Beige y amarillo', '#d0c2b2', '#e4be79', 'fotos/beige-amarillo.jpg', 2),
  ('00000000-0000-4000-8000-000000000103', '00000000-0000-4000-8000-000000000010', 'Beige y lavanda', '#d6c5b7', '#cec6d3', 'fotos/beige-lavanda.jpg', 3),
  ('00000000-0000-4000-8000-000000000104', '00000000-0000-4000-8000-000000000010', 'Café y gris oscuro', '#6f4a40', '#4a4755', 'fotos/cafe-grisoscuro.jpg', 4),
  ('00000000-0000-4000-8000-000000000105', '00000000-0000-4000-8000-000000000010', 'Cielo y azul', '#85beda', '#5d99d1', 'fotos/cielo-azul.jpg', 5),
  ('00000000-0000-4000-8000-000000000106', '00000000-0000-4000-8000-000000000010', 'Gris y blanco', '#d3d2ce', '#bec3bf', 'fotos/gris-blanco.jpg', 6),
  ('00000000-0000-4000-8000-000000000107', '00000000-0000-4000-8000-000000000010', 'Lila y rosado', '#987cad', '#d89ca9', 'fotos/lila-rosado.jpg', 7),
  ('00000000-0000-4000-8000-000000000108', '00000000-0000-4000-8000-000000000010', 'Mango y rosado', '#d1a5b2', '#e6961e', 'fotos/mango-rosado.jpg', 8),
  ('00000000-0000-4000-8000-000000000109', '00000000-0000-4000-8000-000000000010', 'Negro y gris oscuro', '#161616', '#545357', 'fotos/negro-grisoscuro.jpg', 9),
  ('00000000-0000-4000-8000-000000000110', '00000000-0000-4000-8000-000000000010', 'Rosa y beige pálido', '#cdbbbb', '#d4a6c0', 'fotos/rosa-beigepalido.jpg', 10)
on conflict (id) do nothing;

insert into public.stock_moves (variant, qty, reason)
select v.id, 5, 'Inventario inicial'
from public.variants v
where v.product = '00000000-0000-4000-8000-000000000010'
  and not exists (select 1 from public.stock_moves m where m.variant = v.id);

insert into public.promo_codes (id, code) values ('00000000-0000-4000-8000-000000000201', 'CORI330')
on conflict do nothing;
insert into public.promo_rules (code_id, product, price)
select '00000000-0000-4000-8000-000000000201', '00000000-0000-4000-8000-000000000010', 330
where exists (select 1 from public.promo_codes where id = '00000000-0000-4000-8000-000000000201')
on conflict do nothing;

-- Listo. Si ves "Success. No rows returned", todo quedó bien.
