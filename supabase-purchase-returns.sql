-- Delight Distributors: Purchase Returns
-- Run once in Supabase SQL Editor after the purchase/FIFO tables are installed.
create table if not exists public.purchase_returns (
  id uuid primary key default gen_random_uuid(),
  return_number text not null unique,
  purchase_id uuid not null references public.purchases(id) on delete restrict,
  supplier_id uuid not null references public.suppliers(id) on delete restrict,
  return_date date not null default current_date,
  reason text,
  remarks text,
  total_amount numeric(12,2) not null default 0,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);

create table if not exists public.purchase_return_items (
  id uuid primary key default gen_random_uuid(),
  return_id uuid not null references public.purchase_returns(id) on delete cascade,
  purchase_item_id uuid not null references public.purchase_items(id) on delete restrict,
  product_id uuid not null references public.products(id) on delete restrict,
  quantity integer not null check (quantity > 0),
  unit_cost numeric(12,2) not null,
  line_total numeric(12,2) not null,
  created_at timestamptz not null default now()
);

create index if not exists purchase_returns_purchase_idx on public.purchase_returns(purchase_id);
create index if not exists purchase_returns_supplier_idx on public.purchase_returns(supplier_id);
create index if not exists purchase_return_items_purchase_item_idx on public.purchase_return_items(purchase_item_id);

alter table public.purchase_returns enable row level security;
alter table public.purchase_return_items enable row level security;

drop policy if exists "Authenticated users can view purchase returns" on public.purchase_returns;
create policy "Authenticated users can view purchase returns"
  on public.purchase_returns for select to authenticated using (true);
drop policy if exists "Authenticated users can view purchase return items" on public.purchase_return_items;
create policy "Authenticated users can view purchase return items"
  on public.purchase_return_items for select to authenticated using (true);

create or replace function public.dms_create_purchase_return(
  p_purchase_id uuid,
  p_purchase_item_id uuid,
  p_quantity integer,
  p_reason text default null,
  p_remarks text default null,
  p_return_date date default current_date
) returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  v_purchase public.purchases%rowtype;
  v_item public.purchase_items%rowtype;
  v_product public.products%rowtype;
  v_batch public.purchase_stock_batches%rowtype;
  v_return_id uuid;
  v_return_no text;
  v_returned integer;
  v_unit_gross numeric(12,2);
  v_total numeric(12,2);
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_quantity is null or p_quantity < 1 then raise exception 'Return quantity must be a positive whole number'; end if;

  select * into v_purchase from public.purchases where id=p_purchase_id for update;
  if not found then raise exception 'Original purchase not found'; end if;

  select * into v_item from public.purchase_items
   where id=p_purchase_item_id and purchase_id=p_purchase_id for update;
  if not found then raise exception 'Purchase item does not belong to the selected purchase'; end if;

  select * into v_product from public.products where id=v_item.product_id for update;
  if not found then raise exception 'Product not found'; end if;

  select * into v_batch from public.purchase_stock_batches
   where purchase_item_id=v_item.id for update;
  if not found then raise exception 'FIFO stock batch not found for this purchase item'; end if;

  select coalesce(sum(quantity),0) into v_returned
    from public.purchase_return_items where purchase_item_id=v_item.id;

  if p_quantity > v_item.quantity-v_returned then
    raise exception 'Return quantity exceeds remaining quantity from the original purchase';
  end if;
  if p_quantity > v_batch.remaining_quantity then
    raise exception 'Not enough remaining stock from this purchase batch to return. Available: %',v_batch.remaining_quantity;
  end if;
  if p_quantity > v_product.stock_quantity then
    raise exception 'Product stock is insufficient to process this return';
  end if;

  v_unit_gross:=round(v_item.unit_cost*(1+case when coalesce(v_purchase.gst_enabled,false) then coalesce(v_purchase.gst_rate,0) else 0 end/100),2);
  v_total:=round(v_unit_gross*p_quantity,2);
  v_return_no:='PR-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS');

  insert into public.purchase_returns(return_number,purchase_id,supplier_id,return_date,reason,remarks,total_amount,created_by)
  values(v_return_no,p_purchase_id,v_purchase.supplier_id,coalesce(p_return_date,current_date),p_reason,p_remarks,v_total,auth.uid())
  returning id into v_return_id;

  insert into public.purchase_return_items(return_id,purchase_item_id,product_id,quantity,unit_cost,line_total)
  values(v_return_id,v_item.id,v_item.product_id,p_quantity,v_unit_gross,v_total);

  update public.purchase_stock_batches
    set remaining_quantity=remaining_quantity-p_quantity
    where id=v_batch.id;
  update public.products
    set stock_quantity=stock_quantity-p_quantity
    where id=v_product.id;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'purchase_return_created',jsonb_build_object(
    'purchase_return_id',v_return_id,'purchase_id',p_purchase_id,
    'purchase_item_id',v_item.id,'quantity',p_quantity,'credit_amount',v_total
  ));
  return v_return_id;
end;
$$;

revoke all on function public.dms_create_purchase_return(uuid,uuid,integer,text,text,date) from public,anon;
grant execute on function public.dms_create_purchase_return(uuid,uuid,integer,text,text,date) to authenticated;

notify pgrst, 'reload schema';
