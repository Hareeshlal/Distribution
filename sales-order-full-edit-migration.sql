-- Delight Distributors: atomic full sales-order editor (multi-line + FIFO + GST).
-- Run this migration in Supabase SQL Editor before using the expanded Edit Order form.
-- Orders with recorded sales returns are intentionally blocked from line edits so return
-- records cannot become detached from their original sales-order items.

create or replace function public.dms_update_sales_order_multi_fifo(
  p_order_id uuid,
  p_retailer_id uuid,
  p_items jsonb,
  p_order_date date,
  p_payment_status text,
  p_amount_paid numeric,
  p_payment_date date default current_date,
  p_payment_mode text default 'Cash',
  p_reference_number text default null
) returns void
language plpgsql security definer set search_path=public
as $$
declare
  v_order public.sales_orders%rowtype;
  v_item jsonb;
  v_old record;
  v_alloc record;
  v_product_id uuid;
  v_qty integer;
  v_price numeric(12,2);
  v_rate numeric(5,2);
  v_line numeric(12,2);
  v_line_gst numeric(12,2);
  v_taxable numeric(12,2):=0;
  v_gst numeric(12,2):=0;
  v_total numeric(12,2):=0;
  v_stock integer;
  v_item_id uuid;
  v_remaining integer;
  v_take integer;
  v_batch record;
  v_gst_enabled boolean:=false;
  v_new_payment numeric(12,2):=0;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_payment_status not in ('Completed','Partially paid','Credit') then raise exception 'Invalid payment status'; end if;
  if p_amount_paid is null or p_amount_paid<0 then raise exception 'Invalid amount paid'; end if;
  if not exists(select 1 from public.retailers where id=p_retailer_id) then raise exception 'Retailer not found'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one product'; end if;

  select * into v_order from public.sales_orders where id=p_order_id for update;
  if not found then raise exception 'Sales order not found'; end if;
  if exists(select 1 from public.sales_returns where order_id=p_order_id) then
    raise exception 'This order has sales returns. Its product lines cannot be edited; contact admin to reconcile the return first.';
  end if;

  -- Validate all incoming rows and compute the inclusive total before changing inventory.
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id:=(v_item->>'product_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_price:=(v_item->>'unit_price')::numeric;
    v_rate:=coalesce((v_item->>'gst_rate')::numeric,0);
    if v_qty is null or v_qty<1 or v_price is null or v_price<0 then raise exception 'Enter a valid product, quantity and selling price'; end if;
    if v_rate not in (0,5,12,18,28) then raise exception 'Invalid GST rate'; end if;
    if not exists(select 1 from public.products where id=v_product_id) then raise exception 'Product not found'; end if;
    v_line:=round(v_price*v_qty,2); v_line_gst:=round(v_line*v_rate/100,2);
    v_taxable:=v_taxable+v_line; v_gst:=v_gst+v_line_gst;
    if v_rate>0 then v_gst_enabled:=true; end if;
  end loop;
  v_taxable:=round(v_taxable,2); v_gst:=round(v_gst,2); v_total:=round(v_taxable+v_gst,2);

  if p_payment_status='Completed' and round(p_amount_paid,2)<>v_total then raise exception 'Completed payment must equal invoice total'; end if;
  if p_payment_status='Credit' and round(p_amount_paid,2)<>0 then raise exception 'Credit order cannot have amount paid'; end if;
  if p_payment_status='Partially paid' and (p_amount_paid<=0 or p_amount_paid>=v_total) then raise exception 'Partial payment must be greater than zero and less than total'; end if;
  if p_amount_paid>v_total then raise exception 'Amount paid cannot exceed invoice total'; end if;
  if round(p_amount_paid,2)<round(coalesce(v_order.amount_paid,0),2) then
    raise exception 'Previously recorded payments cannot be reduced. Record a refund or reversal separately.';
  end if;
  if round(v_total,2)<round(coalesce(v_order.amount_paid,0),2) then
    raise exception 'Invoice total cannot be reduced below payments already received.';
  end if;
  if p_payment_mode not in ('Cash','UPI','Bank transfer','Cheque') then raise exception 'Invalid payment mode'; end if;
  v_new_payment:=round(p_amount_paid,2)-round(coalesce(v_order.amount_paid,0),2);

  -- Restore each original line and its exact batch allocations.
  for v_old in select id,product_id,quantity from public.sales_order_items where order_id=p_order_id for update loop
    if exists(select 1 from public.sales_order_item_fifo_allocations where sales_order_item_id=v_old.id) then
      for v_alloc in select batch_id,quantity from public.sales_order_item_fifo_allocations where sales_order_item_id=v_old.id for update loop
        update public.purchase_stock_batches
          set remaining_quantity=least(received_quantity,remaining_quantity+v_alloc.quantity)
          where id=v_alloc.batch_id;
      end loop;
    end if;
    update public.products set stock_quantity=stock_quantity+v_old.quantity where id=v_old.product_id;
  end loop;

  -- Validate stock after restoration, aggregating duplicate product rows.
  for v_item in
    select jsonb_build_object('product_id',product_id,'quantity',sum(quantity)) from (
      select (value->>'product_id')::uuid product_id,(value->>'quantity')::integer quantity
      from jsonb_array_elements(p_items)
    ) q group by product_id
  loop
    v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::integer;
    select stock_quantity into v_stock from public.products where id=v_product_id for update;
    if v_stock<v_qty then raise exception 'Insufficient stock for product %',v_product_id; end if;
  end loop;

  delete from public.sales_order_item_fifo_allocations
  where sales_order_item_id in (select id from public.sales_order_items where order_id=p_order_id);
  delete from public.sales_order_items where order_id=p_order_id;

  -- Insert replacement lines and consume stock from FIFO batches.
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id:=(v_item->>'product_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_price:=(v_item->>'unit_price')::numeric;
    v_rate:=coalesce((v_item->>'gst_rate')::numeric,0);
    v_line:=round(v_price*v_qty,2); v_line_gst:=round(v_line*v_rate/100,2);
    insert into public.sales_order_items(order_id,product_id,quantity,unit_price,line_total,gst_rate,gst_amount)
    values(p_order_id,v_product_id,v_qty,v_price,v_line,v_rate,v_line_gst)
    returning id into v_item_id;

    v_remaining:=v_qty;
    for v_batch in
      select id,remaining_quantity,unit_cost_with_gst
      from public.purchase_stock_batches
      where product_id=v_product_id and remaining_quantity>0
      order by received_at,created_at,id for update
    loop
      exit when v_remaining<=0;
      v_take:=least(v_remaining,v_batch.remaining_quantity);
      update public.purchase_stock_batches set remaining_quantity=remaining_quantity-v_take where id=v_batch.id;
      insert into public.sales_order_item_fifo_allocations(sales_order_item_id,batch_id,quantity,unit_cost_with_gst)
      values(v_item_id,v_batch.id,v_take,v_batch.unit_cost_with_gst);
      v_remaining:=v_remaining-v_take;
    end loop;
    if v_remaining>0 then raise exception 'FIFO batches do not have enough available stock for product %',v_product_id; end if;
    update public.products set stock_quantity=stock_quantity-v_qty where id=v_product_id;
  end loop;

  update public.sales_orders set
    retailer_id=p_retailer_id,order_date=p_order_date,
    status=case when p_payment_status='Completed' then 'Paid' else 'Pending' end,
    payment_status=p_payment_status,amount_paid=round(p_amount_paid,2),
    taxable_amount=v_taxable,gst_amount=v_gst,gst_enabled=v_gst_enabled,
    gst_rate=0,total_amount=v_total
  where id=p_order_id;

  if v_new_payment>0 then
    insert into public.payments(payment_number,party_type,retailer_id,sales_order_id,amount,payment_mode,reference_number,payment_date,created_by)
    values('PAY-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS'),'retailer',p_retailer_id,p_order_id,v_new_payment,p_payment_mode,p_reference_number,coalesce(p_payment_date,current_date),auth.uid());
  end if;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'sales_order_updated',jsonb_build_object(
    'order_id',p_order_id,'multi_line',true,'taxable',v_taxable,'gst',v_gst,'total',v_total
  ));
end;
$$;

alter table public.payments add column if not exists sales_order_id uuid references public.sales_orders(id) on delete set null;
create index if not exists payments_sales_order_id_idx on public.payments(sales_order_id);

create or replace function public.dms_record_sales_order_payment(
  p_order_id uuid,p_amount numeric,p_payment_date date default current_date,
  p_payment_mode text default 'Cash',p_reference_number text default null
) returns uuid
language plpgsql security definer set search_path=public
as $$
  declare v_order public.sales_orders%rowtype; v_payment_id uuid;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_amount is null or p_amount<=0 then raise exception 'Payment amount must be positive'; end if;
  if p_payment_mode not in ('Cash','UPI','Bank transfer','Cheque') then raise exception 'Invalid payment mode'; end if;
  select * into v_order from public.sales_orders where id=p_order_id for update;
  if not found then raise exception 'Sales order not found'; end if;
  if round(coalesce(v_order.amount_paid,0),2)<round(p_amount,2) then
    raise exception 'Payment amount exceeds the amount recorded as paid on this order.';
  end if;
  if exists(select 1 from public.payments where sales_order_id=p_order_id) then
    select id into v_payment_id from public.payments where sales_order_id=p_order_id and round(amount,2)=round(p_amount,2) order by created_at limit 1;
    if v_payment_id is not null then return v_payment_id; end if;
    raise exception 'A different payment transaction is already linked to this order.';
  end if;
  insert into public.payments(payment_number,party_type,retailer_id,sales_order_id,amount,payment_mode,reference_number,payment_date,created_by)
  values('PAY-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS'),'retailer',v_order.retailer_id,p_order_id,p_amount,p_payment_mode,p_reference_number,coalesce(p_payment_date,current_date),auth.uid())
  returning id into v_payment_id;
  return v_payment_id;
end;
$$;

revoke all on function public.dms_update_sales_order_multi_fifo(uuid,uuid,jsonb,date,text,numeric,date,text,text) from public,anon;
grant execute on function public.dms_update_sales_order_multi_fifo(uuid,uuid,jsonb,date,text,numeric,date,text,text) to authenticated;
revoke all on function public.dms_record_sales_order_payment(uuid,numeric,date,text,text) from public,anon;
grant execute on function public.dms_record_sales_order_payment(uuid,numeric,date,text,text) to authenticated;
notify pgrst, 'reload schema';
