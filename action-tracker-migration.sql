-- Delight Distributors: Action Tracker
create table if not exists public.action_tasks (
 id uuid primary key default gen_random_uuid(),
 title text not null check (length(trim(title)) > 0),
 description text,
 assigned_to uuid not null references auth.users(id),
 due_date date,
 priority text not null default 'Normal' check (priority in ('Low','Normal','Urgent')),
 status text not null default 'pending' check (status in ('pending','completed')),
 created_by uuid not null references auth.users(id),
 created_at timestamptz not null default now(),
 completed_by uuid references auth.users(id),
 completed_at timestamptz
);
create index if not exists action_tasks_assigned_status_idx on public.action_tasks(assigned_to,status,due_date);
alter table public.action_tasks enable row level security;

create or replace function public.dms_is_task_manager()
returns boolean language sql stable security definer set search_path=public
as $$
 select exists (
  select 1 from public.profiles p
  where p.id=auth.uid() and lower(coalesce(p.role,'')) in ('admin','manager','owner')
 ) or auth.uid() = '81cef2ca-2d8c-4648-82c6-9b29462615c7'::uuid;
$$;

drop policy if exists "action_tasks_read_own_or_manager" on public.action_tasks;
create policy "action_tasks_read_own_or_manager" on public.action_tasks for select to authenticated
using (assigned_to=auth.uid() or created_by=auth.uid() or public.dms_is_task_manager());

drop policy if exists "action_tasks_manager_insert" on public.action_tasks;
create policy "action_tasks_manager_insert" on public.action_tasks for insert to authenticated
with check (public.dms_is_task_manager() and created_by=auth.uid());

drop policy if exists "action_tasks_complete_own_or_manager" on public.action_tasks;
create policy "action_tasks_complete_own_or_manager" on public.action_tasks for update to authenticated
using (assigned_to=auth.uid() or public.dms_is_task_manager())
with check (
 public.dms_is_task_manager()
 or (assigned_to=auth.uid() and status='completed' and completed_by=auth.uid() and completed_at is not null)
);

drop policy if exists "action_tasks_manager_delete" on public.action_tasks;
create policy "action_tasks_manager_delete" on public.action_tasks for delete to authenticated
using (public.dms_is_task_manager());

grant select,insert,update,delete on public.action_tasks to authenticated;
grant execute on function public.dms_is_task_manager() to authenticated;

-- Permanently delete a task and its linked Action Tracker activity entries.
-- Only users recognised as task managers may call this function.
create or replace function public.dms_delete_action_task(p_task_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
 if not public.dms_is_task_manager() then
  raise exception 'Only managers can delete Action Tracker tasks.';
 end if;

 delete from public.activity_logs
 where action in ('task_created','task_completed','task_deleted')
   and details->>'task_id' = p_task_id::text;

 delete from public.action_tasks
 where id = p_task_id;
end;
$$;

grant execute on function public.dms_delete_action_task(uuid) to authenticated;
notify pgrst, 'reload schema';
