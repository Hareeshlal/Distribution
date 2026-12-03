-- Delight Distributors: GST-based invoice numbering.
-- Run once in Supabase Dashboard > SQL Editor.
--
-- GST-registered retailer: 26/27B52, B53, B54...
-- Retailer without GSTIN:  26/27C01, C02, C03...
--
-- Existing sales orders are renumbered chronologically within each series:
-- order_date, then created_at, then id. The old numbers are intentionally
-- not copied into a separate mapping table, as requested.
--
-- Future orders use the next number in the relevant series. A transaction
-- advisory lock serializes number allocation so concurrent orders cannot
-- receive the same number.
--
-- Related sales-order items, returns, payments and FIFO allocations remain
-- attached by sales_order.id; only sales_orders.order_number is changed.

begin;

-- Block concurrent sales-order writes while the one-time backfill runs.
lock table public.sales_orders in access exclusive mode;

-- Remove the previous route/date-based numbering trigger and its sequence.
drop trigger if exists trg_dms_assign_invoice_number on public.sales_orders;
drop function if exists public.dms_assign_invoice_number();
drop table if exists public.invoice_number_sequences;

-- Move current values out of the way first so this also works if order_number
-- has a UNIQUE constraint and an existing value overlaps the new series.
update public.sales_orders
set order_number = '__gst_invoice_renumber__' || id::text;

-- GST-registered retailers: oldest order starts at B52.
-- Non-GST retailers: oldest order starts at C01.
with ranked_orders as (
  select
    so.id,
    (nullif(btrim(r.gst_number), '') is not null) as has_gstin,
    row_number() over (
      partition by (nullif(btrim(r.gst_number), '') is not null)
      order by so.order_date asc nulls first,
               so.created_at asc nulls first,
               so.id asc
    ) as series_number
  from public.sales_orders so
  join public.retailers r on r.id = so.retailer_id
)
update public.sales_orders so
set order_number = case
  when ranked_orders.has_gstin
    then '26/27B' || lpad((51 + ranked_orders.series_number)::text, 2, '0')
  else '26/27C' || lpad(ranked_orders.series_number::text, 2, '0')
end
from ranked_orders
where so.id = ranked_orders.id;

-- Allocate numbers for all future sales orders. The lock is transaction-wide,
-- and max() is read from the already-renumbered sales_orders table.
create or replace function public.dms_assign_invoice_number()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_gst_number text;
  v_next_number integer;
begin
  -- One lock shared by both series; this avoids races between concurrent
  -- inserts and keeps allocation simple and deterministic.
  perform pg_advisory_xact_lock(762991, 1);

  select gst_number
    into v_gst_number
  from public.retailers
  where id = new.retailer_id;

  if not found then
    raise exception 'Retailer not found while assigning invoice number';
  end if;

  if nullif(btrim(v_gst_number), '') is not null then
    select coalesce(
      max(substring(order_number from '^26/27B([0-9]+)$')::integer),
      51
    ) + 1
    into v_next_number
    from public.sales_orders
    where order_number ~ '^26/27B[0-9]+$';

    new.order_number := '26/27B' || lpad(v_next_number::text, 2, '0');
  else
    select coalesce(
      max(substring(order_number from '^26/27C([0-9]+)$')::integer),
      0
    ) + 1
    into v_next_number
    from public.sales_orders
    where order_number ~ '^26/27C[0-9]+$';

    new.order_number := '26/27C' || lpad(v_next_number::text, 2, '0');
  end if;

  return new;
end;
$$;

create trigger trg_dms_assign_invoice_number
before insert on public.sales_orders
for each row
execute function public.dms_assign_invoice_number();

revoke all on function public.dms_assign_invoice_number() from public, anon, authenticated;

-- Fail and roll back rather than leave duplicate invoice numbers.
do $$
begin
  if exists (
    select 1
    from public.sales_orders
    group by order_number
    having count(*) > 1
  ) then
    raise exception 'Duplicate invoice numbers detected; migration rolled back';
  end if;
end;
$$;

notify pgrst, 'reload schema';

commit;
