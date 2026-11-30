-- Delight Distributors: Product-wise GST for purchase orders
-- Run this once in Supabase Dashboard > SQL Editor before recording new purchases
-- with different GST rates on the same supplier bill.

alter table public.purchase_items
  add column if not exists gst_rate numeric(5,2) not null default 0,
  add column if not exists gst_amount numeric(12,2) not null default 0;

create or replace function public.dms_create_purchase_multi_gst(
  p_supplier_id uuid,
  p_items jsonb,
  p_purchase_date date default current_date,
  p_reference_number text default null
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_purchase_id uuid;
  v_purchase_no text;
  v_taxable numeric(12,2):=0;
  v_gst numeric(12,2):=0;
  v_total numeric(12,2):=0;
  v_item jsonb;
  v_product_id uuid;
  v_qty integer;
  v_cost numeric(12,4);
  v_rate numeric(5,2);
  v_line numeric(12,2);
  v_line_gst numeric(12,2);
  v_unit_gross numeric(12,2);
  v_purchase_item_id uuid;
  v_header_rate numeric(5,2):=0;
  v_first_rate numeric(5,2);
  v_mixed boolean:=false;
  v_any_gst boolean:=false;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if not exists(select 1 from public.suppliers where id=p_supplier_id) then raise exception 'Supplier not found'; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one purchase item'; end if;

  -- Validate and calculate each product's taxable amount and GST separately.
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id:=(v_item->>'product_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_cost:=(v_item->>'unit_cost')::numeric;
    v_rate:=coalesce((v_item->>'gst_rate')::numeric,0);
    if v_qty is null or v_qty<1 or v_cost is null or v_cost<0 then raise exception 'Invalid purchase item'; end if;
    if v_rate not in (0,5,12,18,28) then raise exception 'GST rate must be 0, 5, 12, 18 or 28'; end if;
    if not exists(select 1 from public.products where id=v_product_id) then raise exception 'Product not found'; end if;
    v_line:=round(v_cost*v_qty,2);
    v_line_gst:=round(v_line*v_rate/100,2);
    v_taxable:=v_taxable+v_line;
    v_gst:=v_gst+v_line_gst;
    if v_rate>0 then v_any_gst:=true; end if;
    if v_first_rate is null then v_first_rate:=v_rate;
    elsif v_first_rate<>v_rate then v_mixed:=true; end if;
  end loop;

  v_taxable:=round(v_taxable,2);
  v_gst:=round(v_gst,2);
  v_total:=round(v_taxable+v_gst,2);
  if not v_mixed then v_header_rate:=coalesce(v_first_rate,0); end if;

  v_purchase_no:='PO-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS');
  insert into public.purchases(
    purchase_number,supplier_id,purchase_date,reference_number,total_amount,
    taxable_amount,gst_enabled,gst_rate,gst_amount,created_by
  ) values(
    v_purchase_no,p_supplier_id,coalesce(p_purchase_date,current_date),p_reference_number,
    v_total,v_taxable,v_any_gst,v_header_rate,v_gst,auth.uid()
  ) returning id into v_purchase_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_product_id:=(v_item->>'product_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_cost:=(v_item->>'unit_cost')::numeric;
    v_rate:=coalesce((v_item->>'gst_rate')::numeric,0);
    v_line:=round(v_cost*v_qty,2);
    v_line_gst:=round(v_line*v_rate/100,2);
    v_unit_gross:=round(v_cost*(1+v_rate/100),2);

    insert into public.purchase_items(
      purchase_id,product_id,quantity,unit_cost,line_total,gst_rate,gst_amount
    ) values(
      v_purchase_id,v_product_id,v_qty,round(v_cost,2),v_line,v_rate,v_line_gst
    ) returning id into v_purchase_item_id;

    update public.products set stock_quantity=stock_quantity+v_qty where id=v_product_id;

    insert into public.purchase_stock_batches(
      product_id,purchase_id,purchase_item_id,received_quantity,remaining_quantity,unit_cost_with_gst,received_at
    ) values(
      v_product_id,v_purchase_id,v_purchase_item_id,v_qty,v_qty,v_unit_gross,
      coalesce(p_purchase_date,current_date)::timestamp at time zone 'Asia/Kolkata'
    );
  end loop;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'purchase_created',jsonb_build_object(
    'purchase_id',v_purchase_id,'purchase_number',v_purchase_no,
    'taxable',v_taxable,'gst',v_gst,'total',v_total,'product_wise_gst',true
  ));
  return v_purchase_id;
end;
$$;

revoke all on function public.dms_create_purchase_multi_gst(uuid,jsonb,date,text) from public,anon;
grant execute on function public.dms_create_purchase_multi_gst(uuid,jsonb,date,text) to authenticated;

notify pgrst, 'reload schema';


-- Keep purchase returns aligned with the GST rate saved on each purchase line.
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
  v_rate numeric(5,2);
  v_unit_gross numeric(12,2);
  v_taxable numeric(12,2);
  v_total numeric(12,2);
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_quantity is null or p_quantity<1 then raise exception 'Return quantity must be a positive whole number'; end if;

  select * into v_purchase from public.purchases where id=p_purchase_id for update;
  if not found then raise exception 'Original purchase not found'; end if;
  select * into v_item from public.purchase_items where id=p_purchase_item_id and purchase_id=p_purchase_id for update;
  if not found then raise exception 'Purchase item does not belong to the selected purchase'; end if;
  select * into v_product from public.products where id=v_item.product_id for update;
  if not found then raise exception 'Product not found'; end if;
  select * into v_batch from public.purchase_stock_batches where purchase_item_id=v_item.id for update;
  if not found then raise exception 'FIFO stock batch not found for this purchase item'; end if;

  select coalesce(sum(quantity),0) into v_returned from public.purchase_return_items where purchase_item_id=v_item.id;
  if p_quantity>v_item.quantity-v_returned then raise exception 'Return quantity exceeds remaining quantity from the original purchase'; end if;
  if p_quantity>v_batch.remaining_quantity then raise exception 'Not enough remaining stock from this purchase batch to return. Available: %',v_batch.remaining_quantity; end if;
  if p_quantity>v_product.stock_quantity then raise exception 'Product stock is insufficient to process this return'; end if;

  v_rate:=coalesce(v_item.gst_rate,case when coalesce(v_purchase.gst_enabled,false) then coalesce(v_purchase.gst_rate,0) else 0 end);
  v_taxable:=round(v_item.unit_cost*p_quantity,2);
  v_unit_gross:=round(v_item.unit_cost*(1+v_rate/100),2);
  v_total:=v_taxable+round(v_taxable*v_rate/100,2);
  v_return_no:='PR-'||to_char(clock_timestamp(),'YYYYMMDD-HH24MISSMS');

  insert into public.purchase_returns(return_number,purchase_id,supplier_id,return_date,reason,remarks,total_amount,created_by)
  values(v_return_no,p_purchase_id,v_purchase.supplier_id,coalesce(p_return_date,current_date),p_reason,p_remarks,v_total,auth.uid())
  returning id into v_return_id;

  insert into public.purchase_return_items(return_id,purchase_item_id,product_id,quantity,unit_cost,line_total)
  values(v_return_id,v_item.id,v_item.product_id,p_quantity,v_unit_gross,v_total);

  update public.purchase_stock_batches set remaining_quantity=remaining_quantity-p_quantity where id=v_batch.id;
  update public.products set stock_quantity=stock_quantity-p_quantity where id=v_product.id;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'purchase_return_created',jsonb_build_object('purchase_return_id',v_return_id,'purchase_id',p_purchase_id,'purchase_item_id',v_item.id,'quantity',p_quantity,'credit_amount',v_total));
  return v_return_id;
end;
$$;

revoke all on function public.dms_create_purchase_return(uuid,uuid,integer,text,text,date) from public,anon;
grant execute on function public.dms_create_purchase_return(uuid,uuid,integer,text,text,date) to authenticated;

notify pgrst, 'reload schema';
