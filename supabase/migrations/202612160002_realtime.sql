-- Supabase Realtime powers the dashboard's cross-device attendance refresh.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='attendees') then
      alter publication supabase_realtime add table public.attendees;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='check_ins') then
      alter publication supabase_realtime add table public.check_ins;
    end if;
  end if;
end $$;
