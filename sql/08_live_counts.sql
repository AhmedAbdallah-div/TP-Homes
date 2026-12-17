-- TP-Homes : keep the distress counts up to date by themselves.  Safe to re-run.
-- Run after sql/02_search.sql, and again whenever 02 is re-run.
--
-- The counts behind the distress chips are a saved snapshot (distress_vocab):
-- counting them live is a scan of every Buybox row, too slow for each page
-- load. Instead of refreshing it by hand after every load:
--
--   1. every statement that changes Buybox (a load, a removal, a put-back)
--      leaves a one-row note in internal.buybox_changes. Notes are only ever
--      inserted, so this never waits on anything or holds anything up;
--   2. once a minute pg_cron runs refresh_distress_vocab_if_changed(), which
--      clears the notes it can see and, if there were any, refreshes the counts.
--
-- A note from a load still running is not visible until that load commits, so
-- it is picked up by the first run after it, never lost.
begin;

-- the notes live outside the public schema, out of the website key's reach
create schema if not exists internal;
revoke all on schema internal from public;

create table if not exists internal.buybox_changes (
  id         bigint generated always as identity primary key,
  changed_at timestamptz not null default now()
);

create or replace function public.note_buybox_change() returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  insert into internal.buybox_changes default values;
  return null;
end $$;

-- once per statement, not per row: a 500,000-row load leaves one note
drop trigger if exists buybox_noted on public."Buybox";
create trigger buybox_noted
  after insert or delete or truncate or update of "Lists", "Parcel Number"
  on public."Buybox"
  for each statement execute function public.note_buybox_change();

create or replace function public.refresh_distress_vocab_if_changed() returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  seen bigint;
begin
  with gone as (delete from internal.buybox_changes returning 1)
  select count(*) into seen from gone;
  if seen = 0 then
    return false;
  end if;
  -- runs after the delete, so it counts at least every change those notes stood for
  perform public.refresh_distress_vocab();
  return true;
end $$;

-- for the database itself, not the website
revoke execute on function public.note_buybox_change() from public, anon, authenticated;
revoke execute on function public.refresh_distress_vocab_if_changed() from public, anon, authenticated;

-- catch up whatever changed before this was set up
insert into internal.buybox_changes default values;

-- Supabase's scheduler. Scheduling under the same name replaces the job,
-- so re-running this does not add a second one.
create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule(
  'refresh-distress-counts',
  '* * * * *',
  'select public.refresh_distress_vocab_if_changed()'
);

commit;
