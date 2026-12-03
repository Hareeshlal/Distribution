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
