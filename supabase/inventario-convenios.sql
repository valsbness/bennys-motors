-- Benny's Motors · Inventario ficticio y convenios configurables
-- Ejecutar una sola vez después de productos-comprables.sql.
-- No altera las ventas, compras ni cierres históricos.

begin;

create table if not exists public.bennys_inventory(
  service_id text primary key references public.bennys_services(id) on delete cascade,
  quantity integer not null default 0,
  low_stock_threshold integer not null default 3 check(low_stock_threshold between 0 and 999),
  updated_at timestamptz not null default now()
);
insert into public.bennys_inventory(service_id,quantity)
select id,0 from public.bennys_services where purchase_enabled
on conflict(service_id) do nothing;
create or replace function public.bennys_inventory_sync_catalog()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
begin
  if new.purchase_enabled then insert into public.bennys_inventory(service_id,quantity) values(new.id,0) on conflict(service_id) do nothing; end if;
  return new;
end $function$;
drop trigger if exists bennys_inventory_catalog_sync on public.bennys_services;
create trigger bennys_inventory_catalog_sync after insert or update of purchase_enabled on public.bennys_services for each row execute function public.bennys_inventory_sync_catalog();

create table if not exists public.bennys_inventory_movements(
  id bigint generated always as identity primary key,
  service_id text not null references public.bennys_services(id),
  movement_type text not null check(movement_type in ('purchase','sale','purchase_reversal','sale_reversal','adjustment')),
  quantity_delta integer not null,
  source_id uuid,
  actor_id uuid,
  created_at timestamptz not null default now()
);
create index if not exists bennys_inventory_movements_service_date
on public.bennys_inventory_movements(service_id,created_at desc);
create unique index if not exists bennys_inventory_movements_source_unique
on public.bennys_inventory_movements(source_id,service_id,movement_type)
where source_id is not null;

alter table public.bennys_inventory enable row level security;
alter table public.bennys_inventory_movements enable row level security;
revoke all on public.bennys_inventory,public.bennys_inventory_movements from anon,authenticated;
grant select on public.bennys_inventory to authenticated;
grant select on public.bennys_inventory_movements to authenticated;
drop policy if exists bennys_inventory_read_active on public.bennys_inventory;
create policy bennys_inventory_read_active on public.bennys_inventory
for select to authenticated using(public.bennys_is_active());
drop policy if exists bennys_inventory_movements_read_admin on public.bennys_inventory_movements;
create policy bennys_inventory_movements_read_admin on public.bennys_inventory_movements
for select to authenticated using(public.bennys_is_admin());

create or replace function public.bennys_apply_inventory_movement(
  p_service_id text,p_delta integer,p_type text,p_source uuid,p_actor uuid
) returns void language plpgsql security definer set search_path=public,pg_temp as $function$
begin
  if p_delta = 0
     or not exists (
       select 1
       from public.bennys_inventory
       where service_id = p_service_id
     ) then
    return;
  end if;
  insert into public.bennys_inventory(service_id,quantity) values(p_service_id,0) on conflict(service_id) do nothing;
  if p_source is not null then
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,source_id,actor_id)
    values(p_service_id,p_type,p_delta,p_source,p_actor) on conflict do nothing;
    if not found then return; end if;
  else
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,actor_id)
    values(p_service_id,p_type,p_delta,p_actor);
  end if;
  update public.bennys_inventory set quantity=quantity+p_delta,updated_at=clock_timestamp()
  where service_id=p_service_id;
end $function$;
revoke all on function public.bennys_apply_inventory_movement(text,integer,text,uuid,uuid) from public,anon,authenticated;

create or replace function public.bennys_inventory_track_order()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_item jsonb; v_type text; v_factor integer; v_actor uuid;
begin
  if tg_op='UPDATE' and new.status='cancelled' and old.status is distinct from new.status then
    v_type:='sale_reversal';v_factor:=1;v_actor:=auth.uid();
  elsif new.status='active' and jsonb_typeof(coalesce(new.payload->'items','null'))='array'
        and (tg_op='INSERT' or old.payload is distinct from new.payload) then
    v_type:='sale';v_factor:=-1;v_actor:=new.employee_id;
  else return new;
  end if;
  for v_item in select value from jsonb_array_elements(coalesce(new.payload->'items','[]'::jsonb)) loop
    perform public.bennys_apply_inventory_movement(v_item->>'id',
      v_factor*(v_item->>'qty')::integer,v_type,new.id,v_actor);
  end loop;
  return new;
end $function$;
drop trigger if exists bennys_inventory_orders on public.bennys_orders;
create trigger bennys_inventory_orders after insert or update of payload,status
on public.bennys_orders for each row execute function public.bennys_inventory_track_order();

create or replace function public.bennys_inventory_track_expense()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_item jsonb; v_type text; v_factor integer;
begin
  if tg_op='UPDATE' and old.status='active' and new.status='cancelled' and old.category='Compras' then
    v_type:='purchase_reversal';v_factor:=-1;
    for v_item in select value from jsonb_array_elements(coalesce(old.items,'[]'::jsonb)) loop
      perform public.bennys_apply_inventory_movement(v_item->>'id',v_factor*(v_item->>'qty')::integer,v_type,old.id,auth.uid());
    end loop;
  elsif tg_op='INSERT' and new.status='active' and new.category='Compras'
        and jsonb_typeof(coalesce(new.items,'[]'::jsonb))='array' then
    for v_item in select value from jsonb_array_elements(coalesce(new.items,'[]'::jsonb)) loop
      perform public.bennys_apply_inventory_movement(v_item->>'id',(v_item->>'qty')::integer,'purchase',new.id,new.created_by);
    end loop;
  end if;
  return new;
end $function$;
drop trigger if exists bennys_inventory_expenses on public.bennys_expenses;
create trigger bennys_inventory_expenses after insert or update of status
on public.bennys_expenses for each row execute function public.bennys_inventory_track_expense();

create or replace function public.bennys_adjust_inventory(p_service_id text,p_quantity integer,p_threshold integer default 3)
returns public.bennys_inventory language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_row public.bennys_inventory;v_delta integer;
begin
  if not public.bennys_is_admin() then raise exception 'Solo Dirección puede modificar el inventario.'; end if;
  if p_quantity is null or p_quantity < -9999 or p_quantity > 9999 or p_threshold is null or p_threshold not between 0 and 999 then
    raise exception 'Cantidad o alerta de stock no válida.';
  end if;
  if not exists(select 1 from public.bennys_services where id=p_service_id and purchase_enabled) then
    raise exception 'Este producto no está habilitado para inventario.';
  end if;
  insert into public.bennys_inventory(service_id,quantity) values(p_service_id,0) on conflict(service_id) do nothing;
  select quantity into v_delta from public.bennys_inventory where service_id=p_service_id for update;
  update public.bennys_inventory set quantity=p_quantity,low_stock_threshold=p_threshold,updated_at=now()
  where service_id=p_service_id returning * into v_row;
  if p_quantity<>v_delta then
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,actor_id)
    values(p_service_id,'adjustment',p_quantity-v_delta,auth.uid());
  end if;
  return v_row;
end $function$;
revoke all on function public.bennys_adjust_inventory(text,integer,integer) from public,anon;
grant execute on function public.bennys_adjust_inventory(text,integer,integer) to authenticated;

create table if not exists public.bennys_convenios(
  id uuid primary key,
  business text not null check(length(trim(business)) between 1 and 70),
  discount numeric(5,2) not null check(discount between 0 and 100),
  logo_data text not null check(length(logo_data) <= 600000),
  visible boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.bennys_convenios enable row level security;
revoke all on public.bennys_convenios from anon,authenticated;
grant select on public.bennys_convenios to authenticated;
drop policy if exists bennys_convenios_read on public.bennys_convenios;
create policy bennys_convenios_read on public.bennys_convenios
for select to authenticated using(public.bennys_is_active() and (visible or public.bennys_is_admin()));

create or replace function public.bennys_save_convenio(
  p_id uuid,p_business text,p_discount numeric,p_logo_data text,p_visible boolean
) returns public.bennys_convenios language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_row public.bennys_convenios;
begin
  if not public.bennys_is_admin() then raise exception 'Solo Dirección puede administrar convenios.'; end if;
  if p_id is null or p_business is null or length(trim(p_business)) not between 1 and 70
     or p_discount is null or p_discount not between 0 and 100
     or p_logo_data is null or length(p_logo_data)>600000
     or p_logo_data !~ '^data:image/png;base64,' or p_visible is null then
    raise exception 'Revisa el nombre, descuento y logo PNG del convenio.';
  end if;
  insert into public.bennys_convenios(id,business,discount,logo_data,visible,updated_at)
  values(p_id,trim(p_business),round(p_discount,2),p_logo_data,p_visible,now())
  on conflict(id) do update set business=excluded.business,discount=excluded.discount,
    logo_data=excluded.logo_data,visible=excluded.visible,updated_at=now()
  returning * into v_row;
  return v_row;
end $function$;
revoke all on function public.bennys_save_convenio(uuid,text,numeric,text,boolean) from public,anon;
grant execute on function public.bennys_save_convenio(uuid,text,numeric,text,boolean) to authenticated;


-- V8 y V12 Full Tuning comparten el inventario del motor base.
create or replace function public.bennys_inventory_sync_catalog()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_stock_service_id text;
begin
  v_stock_service_id := case new.id when 'full-v8' then 'v8' when 'full-v12' then 'v12' else new.id end;
  if new.purchase_enabled then
    insert into public.bennys_inventory(service_id,quantity) values(v_stock_service_id,0)
    on conflict(service_id) do nothing;
  end if;
  return new;
end $function$;

create or replace function public.bennys_apply_inventory_movement(
  p_service_id text,p_delta integer,p_type text,p_source uuid,p_actor uuid
) returns void language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_stock_service_id text;
begin
  v_stock_service_id := case p_service_id when 'full-v8' then 'v8' when 'full-v12' then 'v12' else p_service_id end;
  if p_delta=0 or not exists(select 1 from public.bennys_inventory where service_id=v_stock_service_id) then return; end if;
  if p_source is not null then
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,source_id,actor_id)
    values(v_stock_service_id,p_type,p_delta,p_source,p_actor) on conflict do nothing;
    if not found then return; end if;
  else
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,actor_id)
    values(v_stock_service_id,p_type,p_delta,p_actor);
  end if;
  update public.bennys_inventory set quantity=quantity+p_delta,updated_at=clock_timestamp()
  where service_id=v_stock_service_id;
end $function$;
revoke all on function public.bennys_apply_inventory_movement(text,integer,text,uuid,uuid) from public,anon,authenticated;

create or replace function public.bennys_adjust_inventory(
  p_service_id text,p_quantity integer,p_threshold integer default 3
) returns public.bennys_inventory language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_row public.bennys_inventory; v_delta integer; v_stock_service_id text;
begin
  if not public.bennys_is_admin() then raise exception 'Solo Dirección puede modificar el inventario.'; end if;
  if p_quantity is null or p_quantity < -9999 or p_quantity > 9999 or p_threshold is null or p_threshold not between 0 and 999 then
    raise exception 'Cantidad o alerta de stock no válida.';
  end if;
  if not exists(select 1 from public.bennys_services where id=p_service_id and purchase_enabled) then
    raise exception 'Este producto no está habilitado para inventario.';
  end if;
  v_stock_service_id := case p_service_id when 'full-v8' then 'v8' when 'full-v12' then 'v12' else p_service_id end;
  insert into public.bennys_inventory(service_id,quantity) values(v_stock_service_id,0) on conflict(service_id) do nothing;
  select quantity into v_delta from public.bennys_inventory where service_id=v_stock_service_id for update;
  update public.bennys_inventory set quantity=p_quantity,low_stock_threshold=p_threshold,updated_at=now()
  where service_id=v_stock_service_id returning * into v_row;
  if p_quantity<>v_delta then
    insert into public.bennys_inventory_movements(service_id,movement_type,quantity_delta,actor_id)
    values(v_stock_service_id,'adjustment',p_quantity-v_delta,auth.uid());
  end if;
  return v_row;
end $function$;
revoke all on function public.bennys_adjust_inventory(text,integer,integer) from public,anon;
grant execute on function public.bennys_adjust_inventory(text,integer,integer) to authenticated;

update public.bennys_services set purchase_enabled=true,updated_at=now() where id in ('full-v8','full-v12');


-- Agrupa líneas del mismo motor para que una compra/venta mixta no pierda unidades
-- por la clave idempotente (origen + servicio + tipo de movimiento).
create or replace function public.bennys_inventory_track_order()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_item record; v_type text; v_factor integer; v_actor uuid;
begin
  if tg_op='UPDATE' and new.status='cancelled' and old.status is distinct from new.status then
    v_type:='sale_reversal'; v_factor:=1; v_actor:=auth.uid();
  elsif new.status='active' and jsonb_typeof(coalesce(new.payload->'items','null'))='array'
        and (tg_op='INSERT' or old.payload is distinct from new.payload) then
    v_type:='sale'; v_factor:=-1; v_actor:=new.employee_id;
  else return new;
  end if;
  for v_item in
    select case item->>'id' when 'full-v8' then 'v8' when 'full-v12' then 'v12' else item->>'id' end as stock_service_id,
      sum((item->>'qty')::integer)::integer as qty
    from jsonb_array_elements(coalesce(new.payload->'items','[]'::jsonb)) as items(item)
    group by 1
  loop
    perform public.bennys_apply_inventory_movement(v_item.stock_service_id,v_factor*v_item.qty,v_type,new.id,v_actor);
  end loop;
  return new;
end $function$;

create or replace function public.bennys_inventory_track_expense()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $function$
declare v_item record; v_type text; v_factor integer;
begin
  if tg_op='UPDATE' and old.status='active' and new.status='cancelled' and old.category='Compras' then
    v_type:='purchase_reversal'; v_factor:=-1;
  elsif tg_op='INSERT' and new.status='active' and new.category='Compras'
        and jsonb_typeof(coalesce(new.items,'[]'::jsonb))='array' then
    v_type:='purchase'; v_factor:=1;
  else return new;
  end if;
  for v_item in
    select case item->>'id' when 'full-v8' then 'v8' when 'full-v12' then 'v12' else item->>'id' end as stock_service_id,
      sum((item->>'qty')::integer)::integer as qty
    from jsonb_array_elements(coalesce(case when v_type='purchase_reversal' then old.items else new.items end,'[]'::jsonb)) as items(item)
    group by 1
  loop
    perform public.bennys_apply_inventory_movement(v_item.stock_service_id,v_factor*v_item.qty,v_type,
      case when v_type='purchase_reversal' then old.id else new.id end,auth.uid());
  end loop;
  return new;
end $function$;

notify pgrst,'reload schema';
commit;
