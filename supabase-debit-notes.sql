-- Supplier Debit Notes
-- Run once in Supabase SQL Editor before using the Debit Notes page.
create table if not exists public.supplier_debit_notes (
  id uuid primary key default gen_random_uuid(),
  debit_note_number text not null unique,
  supplier_id uuid not null references public.suppliers(id) on delete restrict,
  debit_date date not null default current_date,
  purchase_reference text,
  reason text not null,
  amount numeric(12,2) not null check (amount > 0),
  gst_amount numeric(12,2) not null default 0 check (gst_amount >= 0),
  total_amount numeric(12,2) not null check (total_amount > 0),
  remarks text,
  created_by uuid,
  created_at timestamptz not null default now()
);

create index if not exists supplier_debit_notes_supplier_date_idx
  on public.supplier_debit_notes (supplier_id, debit_date desc);

alter table public.supplier_debit_notes enable row level security;

drop policy if exists "Authenticated users can read supplier debit notes" on public.supplier_debit_notes;
create policy "Authenticated users can read supplier debit notes"
  on public.supplier_debit_notes for select to authenticated using (true);

drop policy if exists "Authenticated users can create supplier debit notes" on public.supplier_debit_notes;
create policy "Authenticated users can create supplier debit notes"
  on public.supplier_debit_notes for insert to authenticated with check (true);

drop policy if exists "Authenticated users can update supplier debit notes" on public.supplier_debit_notes;
create policy "Authenticated users can update supplier debit notes"
  on public.supplier_debit_notes for update to authenticated using (true) with check (true);

drop policy if exists "Authenticated users can delete supplier debit notes" on public.supplier_debit_notes;
create policy "Authenticated users can delete supplier debit notes"
  on public.supplier_debit_notes for delete to authenticated using (true);

grant select, insert, update, delete on public.supplier_debit_notes to authenticated;

-- Optional product and quantity details for each debit note.
alter table public.supplier_debit_notes
  add column if not exists product_id uuid references public.products(id) on delete set null,
  add column if not exists product_name text,
  add column if not exists quantity numeric(12,2) check (quantity is null or quantity > 0),
  add column if not exists quantity_unit text;

-- Purchase-linked debit notes: one debit note may contain multiple purchase lines.
alter table public.supplier_debit_notes
  add column if not exists purchase_id uuid references public.purchases(id) on delete restrict;

create table if not exists public.supplier_debit_note_items (
  id uuid primary key default gen_random_uuid(),
  debit_note_id uuid not null references public.supplier_debit_notes(id) on delete cascade,
  purchase_item_id uuid not null references public.purchase_items(id) on delete restrict,
  product_id uuid not null references public.products(id) on delete restrict,
  product_name text not null,
  quantity integer not null check (quantity > 0),
  unit_cost numeric(12,4) not null check (unit_cost >= 0),
  gst_rate numeric(5,2) not null default 0 check (gst_rate >= 0),
  amount numeric(12,2) not null check (amount >= 0),
  gst_amount numeric(12,2) not null default 0 check (gst_amount >= 0),
  total_amount numeric(12,2) not null check (total_amount >= 0),
  created_at timestamptz not null default now(),
  unique (debit_note_id, purchase_item_id)
);

create index if not exists supplier_debit_note_items_purchase_item_idx
  on public.supplier_debit_note_items (purchase_item_id);

alter table public.supplier_debit_note_items enable row level security;
drop policy if exists "Authenticated users can read supplier debit note items" on public.supplier_debit_note_items;
create policy "Authenticated users can read supplier debit note items"
  on public.supplier_debit_note_items for select to authenticated using (true);
grant select on public.supplier_debit_note_items to authenticated;

create or replace function public.dms_create_supplier_debit_note(
  p_supplier_id uuid,
  p_purchase_id uuid,
  p_debit_date date,
  p_reason text,
  p_remarks text,
  p_items jsonb
) returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_purchase public.purchases%rowtype;
  v_item jsonb;
  v_line public.purchase_items%rowtype;
  v_purchase_item_id uuid;
  v_seen uuid[] := array[]::uuid[];
  v_quantity integer;
  v_returned integer;
  v_already_debited integer;
  v_available integer;
  v_amount numeric(12,2) := 0;
  v_gst numeric(12,2) := 0;
  v_line_amount numeric(12,2);
  v_line_gst numeric(12,2);
  v_rate numeric(5,2);
  v_note_id uuid;
  v_note_number text;
  v_product_id uuid;
  v_product_name text;
  v_line_count integer := 0;
begin
  if auth.uid() is null then raise exception 'Authentication required'; end if;
  if p_reason is null or btrim(p_reason) = '' then raise exception 'Select a debit note reason'; end if;
  select * into v_purchase from public.purchases
    where id = p_purchase_id and supplier_id = p_supplier_id for update;
  if not found then raise exception 'Selected purchase does not belong to this supplier'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one purchase product';
  end if;

  -- Validate and calculate all lines before creating the header.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_purchase_item_id := (v_item->>'purchase_item_id')::uuid;
    v_quantity := (v_item->>'quantity')::integer;
    if v_purchase_item_id is null or v_quantity is null or v_quantity < 1 then
      raise exception 'Each debit note line needs a purchase product and positive whole-number quantity';
    end if;
    if v_purchase_item_id = any(v_seen) then
      raise exception 'A purchase product can only appear once in a debit note';
    end if;
    v_seen := array_append(v_seen, v_purchase_item_id);

    select * into v_line from public.purchase_items
      where id = v_purchase_item_id and purchase_id = p_purchase_id for update;
    if not found then raise exception 'A selected product is not part of this purchase'; end if;

    select coalesce(sum(quantity),0)::integer into v_already_debited
      from public.supplier_debit_note_items where purchase_item_id = v_purchase_item_id;
    select coalesce(sum(quantity),0)::integer into v_returned
      from public.purchase_return_items where purchase_item_id = v_purchase_item_id;
    v_available := greatest(0, v_line.quantity - v_already_debited - v_returned);
    if v_quantity > v_available then
      raise exception 'Debit quantity exceeds available purchase quantity. Available: %', v_available;
    end if;

    v_rate := coalesce(v_line.gst_rate,0);
    v_line_amount := round(v_line.unit_cost * v_quantity,2);
    v_line_gst := round(v_line_amount * v_rate / 100,2);
    v_amount := v_amount + v_line_amount;
    v_gst := v_gst + v_line_gst;
    v_line_count := v_line_count + 1;
    if v_line_count = 1 then
      v_product_id := v_line.product_id;
      select name into v_product_name from public.products where id = v_line.product_id;
    end if;
  end loop;

  v_note_number := 'DN-' || to_char(coalesce(p_debit_date,current_date),'YYYYMMDD') ||
    '-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));

  insert into public.supplier_debit_notes (
    debit_note_number, supplier_id, debit_date, purchase_id, purchase_reference,
    product_id, product_name, quantity, quantity_unit, reason,
    amount, gst_amount, total_amount, remarks, created_by
  ) values (
    v_note_number, p_supplier_id, coalesce(p_debit_date,current_date), p_purchase_id,
    coalesce(v_purchase.reference_number,v_purchase.purchase_number),
    case when v_line_count = 1 then v_product_id else null end,
    case when v_line_count = 1 then v_product_name else null end,
    case when v_line_count = 1 then (p_items->0->>'quantity')::numeric else null end,
    case when v_line_count = 1 then 'units' else null end,
    p_reason, round(v_amount,2), round(v_gst,2), round(v_amount+v_gst,2),
    nullif(btrim(p_remarks),''), auth.uid()
  ) returning id into v_note_id;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_purchase_item_id := (v_item->>'purchase_item_id')::uuid;
    v_quantity := (v_item->>'quantity')::integer;
    select * into v_line from public.purchase_items where id = v_purchase_item_id;
    v_rate := coalesce(v_line.gst_rate,0);
    v_line_amount := round(v_line.unit_cost * v_quantity,2);
    v_line_gst := round(v_line_amount * v_rate / 100,2);
    select name into v_product_name from public.products where id = v_line.product_id;
    insert into public.supplier_debit_note_items (
      debit_note_id, purchase_item_id, product_id, product_name, quantity,
      unit_cost, gst_rate, amount, gst_amount, total_amount
    ) values (
      v_note_id, v_purchase_item_id, v_line.product_id, v_product_name, v_quantity,
      v_line.unit_cost, v_rate, v_line_amount, v_line_gst, v_line_amount+v_line_gst
    );
  end loop;

  insert into public.activity_logs(user_id,action,details)
  values(auth.uid(),'supplier_debit_note_created',
    jsonb_build_object('debit_note_id',v_note_id,'debit_note_number',v_note_number,
      'purchase_id',p_purchase_id,'amount',round(v_amount,2),'gst',round(v_gst,2),
      'total',round(v_amount+v_gst,2),'line_count',v_line_count));
  return v_note_number;
end;
$$;

revoke all on function public.dms_create_supplier_debit_note(uuid,uuid,date,text,text,jsonb) from public, anon;
grant execute on function public.dms_create_supplier_debit_note(uuid,uuid,date,text,text,jsonb) to authenticated;
