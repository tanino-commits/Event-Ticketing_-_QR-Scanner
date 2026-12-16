-- Gather event operations: PostgreSQL/Supabase schema.
create extension if not exists pgcrypto with schema extensions;
create type public.app_role as enum ('admin','scanner');
create type public.payment_state as enum ('paid','pending','refunded','cancelled');
create type public.payment_channel as enum ('online','offline');

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  role public.app_role not null default 'scanner',
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create table public.events (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  description text not null default '',
  event_date date,
  event_time time,
  venue text not null default '',
  logo_url text,
  capacity integer check (capacity is null or capacity >= 0),
  categories jsonb not null default '[{"name":"General","price":0}]'::jsonb,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table public.attendees (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  attendee_code text not null unique default ('AT-' || upper(substr(encode(extensions.gen_random_bytes(8),'hex'),1,16))),
  full_name text not null,
  phone text not null,
  email text,
  category text not null default 'General',
  payment_method public.payment_channel not null,
  payment_reference text,
  amount numeric(12,2) not null default 0 check (amount >= 0),
  payment_status public.payment_state not null default 'pending',
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create index attendees_event_idx on public.attendees(event_id);
create index attendees_search_idx on public.attendees using gin (to_tsvector('simple', coalesce(full_name,'') || ' ' || coalesce(phone,'') || ' ' || coalesce(attendee_code,'')));
create table public.tickets (
  id uuid primary key default gen_random_uuid(),
  attendee_id uuid not null references public.attendees(id) on delete cascade,
  event_id uuid not null references public.events(id) on delete cascade,
  ticket_id text not null unique default ('TKT-' || upper(substr(encode(extensions.gen_random_bytes(8),'hex'),1,16))),
  token text not null unique default encode(extensions.gen_random_bytes(32),'hex'),
  issued_at timestamptz not null default now(), revoked_at timestamptz,
  created_by uuid references auth.users(id)
);
create unique index tickets_one_active_per_attendee on public.tickets(attendee_id) where revoked_at is null;
create table public.payment_history (
  id uuid primary key default gen_random_uuid(), attendee_id uuid not null references public.attendees(id) on delete cascade,
  old_status public.payment_state, new_status public.payment_state not null,
  old_amount numeric(12,2), new_amount numeric(12,2) not null,
  old_method public.payment_channel, new_method public.payment_channel not null,
  reference text, changed_by uuid references auth.users(id), changed_at timestamptz not null default now()
);
create table public.check_ins (
  id uuid primary key default gen_random_uuid(), ticket_id uuid not null unique references public.tickets(id) on delete cascade,
  event_id uuid not null references public.events(id) on delete cascade,
  attendee_id uuid not null unique references public.attendees(id) on delete cascade,
  checked_in_at timestamptz not null default now(), checked_in_by uuid references auth.users(id),
  method text not null default 'scanner' check (method in ('scanner','manual'))
);
create index checkins_event_date_idx on public.check_ins(event_id, checked_in_at desc);
create table public.audit_log (
  id uuid primary key default gen_random_uuid(), event_id uuid references public.events(id) on delete set null,
  actor_id uuid references auth.users(id), action text not null, entity text not null, entity_id uuid,
  details jsonb not null default '{}'::jsonb, created_at timestamptz not null default now()
);

create or replace function public.is_admin() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and role='admin' and active=true)
$$;
create or replace function public.is_active_staff() returns boolean language sql stable security definer set search_path=public as $$
 select exists(select 1 from public.profiles where id=auth.uid() and active=true)
$$;
revoke all on function public.is_admin() from public;
revoke all on function public.is_active_staff() from public;
grant execute on function public.is_admin(), public.is_active_staff() to authenticated;

-- Every new Auth identity is least-privilege by default. Promote the initial owner using the documented SQL setup.
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
 insert into public.profiles(id,display_name,role) values(new.id,coalesce(new.raw_user_meta_data->>'name',''), 'scanner') on conflict(id) do nothing;
 return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- Serialize registrations against a configured cap. Ticket issuance runs AFTER the attendee row exists.
create or replace function public.attendee_guard_capacity() returns trigger language plpgsql security definer set search_path=public as $$
declare cap integer; used integer;
begin
 if tg_op='INSERT' or old.event_id is distinct from new.event_id or (old.payment_status='cancelled' and new.payment_status<>'cancelled') then
   perform pg_advisory_xact_lock(hashtextextended(new.event_id::text,0));
   select capacity into cap from public.events where id=new.event_id;
   if cap is not null then
     select count(*) into used from public.attendees where event_id=new.event_id and payment_status <> 'cancelled' and id <> new.id;
     if used >= cap then raise exception 'Event capacity has been reached'; end if;
   end if;
 end if;
 if (tg_op='INSERT' or old.category is distinct from new.category or old.event_id is distinct from new.event_id) and not exists (
   select 1 from public.events e cross join lateral jsonb_array_elements(e.categories) c
   where e.id=new.event_id and c->>'name'=new.category
 ) then raise exception 'Ticket category is not configured for this event'; end if;
 new.updated_at := now();
 return new;
end $$;
create trigger attendee_guard_capacity before insert or update on public.attendees for each row execute function public.attendee_guard_capacity();
create or replace function public.issue_paid_ticket() returns trigger language plpgsql security definer set search_path=public as $$
begin
 if new.payment_status='paid' and not exists(select 1 from public.tickets where attendee_id=new.id and revoked_at is null) then
   insert into public.tickets(attendee_id,event_id,created_by) values(new.id,new.event_id,auth.uid());
 end if;
 return new;
end $$;
create trigger attendee_ticket_issue after insert or update on public.attendees for each row execute function public.issue_paid_ticket();

create or replace function public.log_attendee_changes() returns trigger language plpgsql security definer set search_path=public as $$
begin
 if tg_op='INSERT' then
   insert into public.payment_history(attendee_id,new_status,new_amount,new_method,reference,changed_by)
   values(new.id,new.payment_status,new.amount,new.payment_method,new.payment_reference,auth.uid());
   insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details)
   values(new.event_id,auth.uid(),'attendee.created','attendee',new.id,jsonb_build_object('code',new.attendee_code));
 elsif old.payment_status is distinct from new.payment_status or old.amount is distinct from new.amount or old.payment_method is distinct from new.payment_method or old.payment_reference is distinct from new.payment_reference then
   insert into public.payment_history(attendee_id,old_status,new_status,old_amount,new_amount,old_method,new_method,reference,changed_by)
   values(new.id,old.payment_status,new.payment_status,old.amount,new.amount,old.payment_method,new.payment_method,new.payment_reference,auth.uid());
 end if;
 if tg_op='UPDATE' then
   insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details)
   values(new.event_id,auth.uid(),'attendee.updated','attendee',new.id,jsonb_build_object('payment_status',new.payment_status,'category',new.category));
 end if;
 return new;
end $$;
create trigger attendee_audit after insert or update on public.attendees for each row execute function public.log_attendee_changes();
create or replace function public.log_attendee_delete() returns trigger language plpgsql security definer set search_path=public as $$
begin
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details)
 values(old.event_id,auth.uid(),'attendee.deleted','attendee',old.id,jsonb_build_object('attendee_code',old.attendee_code,'name',old.full_name));
 return old;
end $$;
create trigger attendee_delete_audit after delete on public.attendees for each row execute function public.log_attendee_delete();
create or replace function public.log_event_changes() returns trigger language plpgsql security definer set search_path=public as $$
declare act text;
begin
 act := case when tg_op='INSERT' then 'event.created' else 'event.updated' end;
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details)
 values(new.id,auth.uid(),act,'event',new.id,jsonb_build_object('name',new.name,'capacity',new.capacity));
 return new;
end $$;
create trigger event_audit after insert or update on public.events for each row execute function public.log_event_changes();
create or replace function public.log_profile_changes() returns trigger language plpgsql security definer set search_path=public as $$
begin
 if tg_op='UPDATE' and (old.active is distinct from new.active or old.role is distinct from new.role or old.display_name is distinct from new.display_name) then
   insert into public.audit_log(actor_id,action,entity,entity_id,details)
   values(auth.uid(),'staff.updated','profile',new.id,jsonb_build_object('active',new.active,'role',new.role));
 end if;
 return new;
end $$;
create trigger profile_audit after update on public.profiles for each row execute function public.log_profile_changes();

-- One server-side transaction arbitrates concurrent devices. A scan is never considered successful offline.
create or replace function public.scan_ticket(p_event_id uuid,p_token text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare t public.tickets%rowtype; a public.attendees%rowtype; ci public.check_ins%rowtype; inserted_id uuid;
begin
 if not public.is_active_staff() then return jsonb_build_object('status','forbidden'); end if;
 select * into t from public.tickets where event_id=p_event_id and token=p_token;
 if not found or t.revoked_at is not null then return jsonb_build_object('status','invalid'); end if;
 select * into a from public.attendees where id=t.attendee_id;
 if a.payment_status='pending' then return jsonb_build_object('status','pending','name',a.full_name,'ticket_id',t.ticket_id,'category',a.category,'payment_status',a.payment_status); end if;
 if a.payment_status='refunded' then return jsonb_build_object('status','refunded','name',a.full_name,'ticket_id',t.ticket_id,'category',a.category,'payment_status',a.payment_status); end if;
 if a.payment_status='cancelled' then return jsonb_build_object('status','cancelled','name',a.full_name,'ticket_id',t.ticket_id,'category',a.category,'payment_status',a.payment_status); end if;
 insert into public.check_ins(ticket_id,event_id,attendee_id,checked_in_by,method)
 values(t.id,p_event_id,a.id,auth.uid(),'scanner') on conflict do nothing returning id into inserted_id;
 if inserted_id is null then
   select * into ci from public.check_ins where ticket_id=t.id or attendee_id=a.id order by checked_in_at limit 1;
   return jsonb_build_object('status','used','name',a.full_name,'ticket_id',t.ticket_id,'category',a.category,'payment_status',a.payment_status,'checked_in_at',ci.checked_in_at);
 end if;
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details) values(p_event_id,auth.uid(),'ticket.checked_in','ticket',t.id,jsonb_build_object('ticket_id',t.ticket_id));
 return jsonb_build_object('status','valid','name',a.full_name,'ticket_id',t.ticket_id,'category',a.category,'payment_status',a.payment_status,'checked_in_at',now());
end $$;
grant execute on function public.scan_ticket(uuid,text) to authenticated;

create or replace function public.admin_checkin(p_attendee_id uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare t public.tickets%rowtype; a public.attendees%rowtype; cid uuid;
begin
 if not public.is_admin() then raise exception 'Administrator access required'; end if;
 select * into a from public.attendees where id=p_attendee_id;
 if not found then raise exception 'Attendee not found'; end if;
 if a.payment_status <> 'paid' then raise exception 'Only paid registrations may check in'; end if;
 select * into t from public.tickets where attendee_id=a.id and revoked_at is null;
 if not found then raise exception 'No valid ticket exists'; end if;
 insert into public.check_ins(ticket_id,event_id,attendee_id,checked_in_by,method) values(t.id,t.event_id,a.id,auth.uid(),'manual') on conflict do nothing returning id into cid;
 if cid is null then raise exception 'Attendee is already checked in'; end if;
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details) values(a.event_id,auth.uid(),'ticket.manual_checkin','ticket',t.id,'{}');
 return jsonb_build_object('ok',true);
end $$;
create or replace function public.reverse_checkin(p_checkin_id uuid) returns void language plpgsql security definer set search_path=public as $$
declare c public.check_ins%rowtype;
begin
 if not public.is_admin() then raise exception 'Administrator access required'; end if;
 select * into c from public.check_ins where id=p_checkin_id;
 if not found then raise exception 'Check-in not found'; end if;
 delete from public.check_ins where id=p_checkin_id;
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details) values(c.event_id,auth.uid(),'checkin.reversed','check_in',c.id,jsonb_build_object('attendee_id',c.attendee_id,'original_time',c.checked_in_at));
end $$;
create or replace function public.replace_ticket(p_attendee_id uuid) returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.attendees%rowtype; t public.tickets%rowtype;
begin
 if not public.is_admin() then raise exception 'Administrator access required'; end if;
 select * into a from public.attendees where id=p_attendee_id for update;
 if not found or a.payment_status <> 'paid' then raise exception 'Only paid registrations can have an active ticket'; end if;
 update public.tickets set revoked_at=now() where attendee_id=a.id and revoked_at is null;
 insert into public.tickets(attendee_id,event_id,created_by) values(a.id,a.event_id,auth.uid()) returning * into t;
 insert into public.audit_log(event_id,actor_id,action,entity,entity_id,details) values(a.event_id,auth.uid(),'ticket.replaced','ticket',t.id,jsonb_build_object('attendee_id',a.id,'previous_ticket_revoked',true));
 return jsonb_build_object('id',t.id,'ticket_id',t.ticket_id,'token',t.token,'attendee_id',t.attendee_id,'event_id',t.event_id,'issued_at',t.issued_at,'revoked_at',t.revoked_at);
end $$;
revoke all on function public.scan_ticket(uuid,text), public.admin_checkin(uuid), public.reverse_checkin(uuid), public.replace_ticket(uuid) from public, anon;
grant execute on function public.admin_checkin(uuid), public.reverse_checkin(uuid), public.replace_ticket(uuid) to authenticated;

alter table public.profiles enable row level security;
alter table public.events enable row level security;
alter table public.attendees enable row level security;
alter table public.tickets enable row level security;
alter table public.payment_history enable row level security;
alter table public.check_ins enable row level security;
alter table public.audit_log enable row level security;
create policy "profiles self or admin" on public.profiles for select to authenticated using(id=auth.uid() or public.is_admin());
create policy "admin updates profiles" on public.profiles for update to authenticated using(public.is_admin()) with check(public.is_admin());
create policy "admin manages events" on public.events for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy "staff reads event configuration" on public.events for select to authenticated using(public.is_active_staff());
create policy "admin manages attendees" on public.attendees for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy "admin manages tickets" on public.tickets for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy "admin reads payment history" on public.payment_history for select to authenticated using(public.is_admin());
create policy "admin reads checkins" on public.check_ins for select to authenticated using(public.is_admin());
create policy "admin reads audit" on public.audit_log for select to authenticated using(public.is_admin());
-- No public/anon read policies. Scanner obtains only the minimum ticket data through scan_ticket().

-- Limit direct modification of privileged records to the authenticated admin role.
grant usage on schema public to authenticated;
grant usage on schema extensions to authenticated;
grant execute on function extensions.gen_random_bytes(integer) to authenticated;
grant select,insert,update,delete on public.events,public.attendees,public.tickets to authenticated;
grant select on public.profiles,public.payment_history,public.check_ins,public.audit_log to authenticated;
grant update on public.profiles to authenticated;
