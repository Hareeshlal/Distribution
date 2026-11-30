-- Delight Distributors: Supplier purchase payment due date
-- Run once in Supabase Dashboard > SQL Editor.

alter table public.purchases
  add column if not exists due_date date;

notify pgrst, 'reload schema';
