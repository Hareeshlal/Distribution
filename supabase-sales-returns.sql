-- Delight Distributors: Sales Returns
-- Run once in Supabase SQL Editor after the base schema and transaction functions.
-- Returns are linked to original sales-order lines; good stock is restocked,
-- damaged/expired stock is not made sellable, and retailer balance gets a credit.

create table if not exists public.sales_returns (
  id uuid primary key default gen_random_uuid(),
  return_number text not null unique,
  order_id uuid not null references public.sales_orders(id),
  retailer_id uuid not null references public.retailers(id),
  return_date date not null default current_date,
  reason text not null,
  condition text not null check (condition in ('Good','Damaged','Expired')),
  remarks text,
  total_amount numeric(12,2) not null default 0 check (total_amount >= 0),
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);

create table if not exists public.sales_return_items (
  id uuid primary key default gen_random_uuid(),
  return_id uuid not null references public.sales_returns(id) on delete cascade,
  order_item_id uuid not null references public.sales_order_items(id),
  product_id uuid not null references public.products(id),
  quantity integer not null check (quantity > 0),
  unit_price numeric(12,2) not null check (unit_price >= 0),
  gst_rate numeric(5,2) not null default 0,
  line_total numeric(12,2) not null check (line_total >= 0),
  condition text not null check (condition in ('Good','Damaged','Expired'))
);

create index if not exists sales_returns_order_id_idx on public.sales_returns(order_id);
create index if not exists sales_returns_retailer_id_idx on public.sales_returns(retailer_id);
create index if not exists sales_return_items_return_id_idx on public.sales_return_items(return_id);
create index if not exists sales_return_items_order_item_id_idx on public.sales_return_items(order_item_id);

alter table public.sales_returns enable row level security;
alter table public.sales_return_items enable row level security;
drop policy if exists "Authenticated users manage sales returns" on public.sales_returns;
create policy "Authenticated users manage sales returns" on public.sales_returns
for all to authenticated using (true) with check (true);
drop policy if exists "Authenticated users manage sales return items" on public.sales_return_items;
create policy "Authenticated users manage sales return items" on public.sales_return_items
for all to authenticated using (true) with check (true);

create or replace function public.dms_create_sales_return(
  p_order_id uuid,
  p_items jsonb,
  p_reason text,
  p_condition text,
  p_remarks text default null,
  p_return_date date default current_date
) returns uuid
language plpgsql security definer set search_path=public
as $$
declare
  v_order public.sales_orders%rowtype;
  v_return_id uuid;
  v_return_no text;
  v_item jsonb;
  v_order_item_id uuid;
  v_qty integer;
  v_sold integer;
  v_returned integer;
  v_product_id uuid;
  v_unit_price numeric(12,2);
  v_gst numeric(5,2);
  v_line_total numeric(12,2);
  v_total numeric(12,2):=0;
  v_condition text;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if nullif(trim(coalesce(p_reason,'')),'') is null then raise exception 'Select a return reason'; end if;
  if p_condition not in ('Good','Damaged','Expired') then raise exception 'Select a valid product condition'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one return item'; end if;
  select * into v_order from public.sales_orders where id=p_order_id for update;
  if not found then raise exception 'Original sales order not found'; end if;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_order_item_id:=(v_item->>'order_item_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_condition:=coalesce(nullif(v_item->>'condition',''),p_condition);
    if v_qty is null or v_qty<1 then raise exception 'Return quantity must be a positive whole number'; end if;
    if v_condition not in ('Good','Damaged','Expired') then raise exception 'Invalid returned item condition'; end if;
    select product_id,quantity,unit_price,coalesce(gst_rate,0)
      into v_product_id,v_sold,v_unit_price,v_gst
      from public.sales_order_items where id=v_order_item_id and order_id=p_order_id for update;
    if not found then raise exception 'Return item does not belong to the selected invoice'; end if;
    select coalesce(sum(sri.quantity),0) into v_returned
      from public.sales_return_items sri join public.sales_returns sr on sr.id=sri.return_id
      where sri.order_item_id=v_order_item_id;
    if v_qty>v_sold-v_returned then
      raise exception 'Return quantity exceeds the remaining sold quantity for this product';
    end if;
    v_line_total:=round(v_qty*v_unit_price*(1+v_gst/100),2);
    v_total:=v_total+v_line_total;
  end loop;

  v_return_no:='SR-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS');
  insert into public.sales_returns(return_number,order_id,retailer_id,return_date,reason,condition,remarks,total_amount,created_by)
  values(v_return_no,p_order_id,v_order.retailer_id,coalesce(p_return_date,current_date),trim(p_reason),p_condition,nullif(trim(coalesce(p_remarks,'')),''),round(v_total,2),auth.uid())
  returning id into v_return_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_order_item_id:=(v_item->>'order_item_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_condition:=coalesce(nullif(v_item->>'condition',''),p_condition);
    select product_id,unit_price,coalesce(gst_rate,0) into v_product_id,v_unit_price,v_gst
      from public.sales_order_items where id=v_order_item_id;
    v_line_total:=round(v_qty*v_unit_price*(1+v_gst/100),2);
    insert into public.sales_return_items(return_id,order_item_id,product_id,quantity,unit_price,gst_rate,line_total,condition)
    values(v_return_id,v_order_item_id,v_product_id,v_qty,v_unit_price,v_gst,v_line_total,v_condition);
    if v_condition='Good' then
      update public.products set stock_quantity=stock_quantity+v_qty where id=v_product_id;
    end if;
  end loop;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'sales_return_created',jsonb_build_object('return_id',v_return_id,'return_number',v_return_no,'order_id',p_order_id,'amount',round(v_total,2),'condition',p_condition));
  return v_return_id;
end;
$$;

revoke all on function public.dms_create_sales_return(uuid,jsonb,text,text,text,date) from public, anon;
grant execute on function public.dms_create_sales_return(uuid,jsonb,text,text,text,date) to authenticated;
