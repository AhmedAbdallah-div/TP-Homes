-- TP-Homes : the SMS view, over the SMS table.  Safe to re-run.
-- Run sql/07_access.sql after it: the functions here are dropped and
-- recreated, which drops their grants.
--
-- SMS is loaded straight into Supabase and is a log of who was texted, when
-- (Month + Year) and how (Approach). It carries no phone numbers.
--
-- Approach arrives in more than one case ('Ghost' / 'ghost'), so it is
-- compared on lower(btrim(...)) and shown in its most common spelling.
--
-- Why two stored columns. Working the month out of Month + Year, and folding
-- Approach, on every row for every page load is too slow on a table this size:
-- Supabase cancels website queries after a few seconds ("canceling statement
-- due to statement timeout"), which left the Month and Approach pickers empty.
-- So the table keeps both, worked out once per row by Postgres itself and
-- kept up to date on every insert and update. A loader never writes them.
begin;

-- adding the columns rewrites the table once, which takes a while
set local statement_timeout = '15min';

alter table public."SMS"
  add column if not exists sms_period date
    generated always as (public.period_of("Month", "Year")) stored,
  add column if not exists approach_key text
    generated always as (coalesce(nullif(lower(btrim("Approach")), ''), '(none)')) stored;

-- the expression indexes these columns replace
drop index if exists public.sms_approach_idx;
drop index if exists public.sms_period_idx;

-- the pickers count straight from these, without reading the table
create index if not exists sms_approach_key_idx on public."SMS" (approach_key) include ("Approach");
-- the list's own order, so a page is read off the index instead of sorting every row;
-- its first column also serves the month filter and the month picker
create index if not exists sms_list_order_idx
  on public."SMS" (sms_period desc nulls last, "Property address", "parcel number");

analyze public."SMS";

-- ---------------------------------------------------------------
-- What the pickers offer, with counts.  '(none)' means rows with no approach.
-- ---------------------------------------------------------------
drop function if exists public.list_sms_approaches();
create function public.list_sms_approaches()
returns table (approach text, label text, n bigint)
language sql stable as $$
  -- count each spelling, then show the commonest spelling of each approach
  with spellings as (
    select approach_key as k, nullif(btrim("Approach"), '') as spelling, count(*) as n
    from public."SMS" group by 1, 2
  )
  select k,
         coalesce((array_agg(spelling order by n desc) filter (where spelling is not null))[1], '(none)'),
         sum(n)::bigint
  from spellings group by k order by 3 desc;
$$;

drop function if exists public.list_sms_periods();
create function public.list_sms_periods()
returns table (period date, n bigint)
language sql stable as $$
  select sms_period, count(*)
  from public."SMS" group by 1 order by 1 desc nulls last;
$$;

-- ---------------------------------------------------------------
-- One filter, used by both the page and its total.
-- p_approach is the folded key list_sms_approaches() hands out.
-- ---------------------------------------------------------------
drop function if exists public.sms_where(text, text, date);
create function public.sms_where(
  q          text default null,
  p_approach text default null,
  p_period   date default null
)
returns text
language plpgsql
immutable
as $fn$
declare
  w text := '';
  t text;
begin
  if coalesce(btrim(p_approach), '') <> '' then
    w := w || format(' and s.approach_key = %L', lower(btrim(p_approach)));
  end if;

  if p_period is not null then
    w := w || format(' and s.sms_period = %L::date', p_period);
  end if;

  foreach t in array public.search_words(q) loop
    w := w || ' and ' || public.word_like(
      'lower(coalesce(s."parcel number",'''')||'' ''||coalesce(s."Full Name",'''')||'' ''||'
      'coalesce(s."Property address",'''')||'' ''||coalesce(s."Property city",'''')||'' ''||'
      'coalesce(s."Property zip",'''')||'' ''||coalesce(s."Approach",''''))', t);
  end loop;

  return w;
end
$fn$;

-- ---------------------------------------------------------------
-- One page of the SMS list, and its exact size.
-- ---------------------------------------------------------------
drop function if exists public.search_sms(text, text, date, int, int);
create function public.search_sms(
  q          text default null,
  p_approach text default null,
  p_period   date default null,
  max_rows   int  default 15,
  skip       int  default 0
)
returns table (
  parcel           text,
  full_name        text,
  property_address text,
  property_city    text,
  property_state   text,
  property_zip     text,
  approach         text,
  period           date,
  in_buybox        boolean
)
language plpgsql
stable
-- runs as the owner: see "Why the search functions are SECURITY DEFINER" in README
security definer
set search_path = public, extensions, pg_temp
as $fn$
begin
  -- rows first, then the Buybox check for just this page
  return query execute format($q$
    with page as (
      select s.ctid as rid
      from public."SMS" s
      where true %s
      order by s.sms_period desc nulls last,
               s."Property address", s."parcel number", s.ctid
      limit %s offset %s
    )
    select s."parcel number", s."Full Name",
           s."Property address", s."Property city", s."Property state", s."Property zip",
           nullif(btrim(s."Approach"), ''), s.sms_period,
           exists (select 1 from public."Buybox" b where b."Parcel Number" = s."parcel number")
    from public."SMS" s
    join page on page.rid = s.ctid
    order by s.sms_period desc nulls last,
             s."Property address", s."parcel number", s.ctid
  $q$,
  public.sms_where(q, p_approach, p_period),
  greatest(1, least(coalesce(max_rows, 15), 5000)),
  greatest(0, coalesce(skip, 0)));
end
$fn$;

drop function if exists public.count_sms(text, text, date);
create function public.count_sms(
  q          text default null,
  p_approach text default null,
  p_period   date default null
)
returns bigint
language plpgsql
stable
-- runs as the owner: see "Why the search functions are SECURITY DEFINER" in README
security definer
set search_path = public, extensions, pg_temp
as $fn$
declare n bigint;
begin
  execute format('select count(*) from public."SMS" s where true %s',
                 public.sms_where(q, p_approach, p_period)) into n;
  return coalesce(n, 0);
end
$fn$;

-- ---------------------------------------------------------------
-- get_sms_history(parcel) : the property page's SMS panel.
-- ---------------------------------------------------------------
drop function if exists public.get_sms_history(text);
create function public.get_sms_history(p_parcel text)
returns table (approach text, period date, month text, year text)
language sql
stable
as $$
  select nullif(btrim(s."Approach"), ''), s.sms_period,
         nullif(btrim(s."Month"), ''), nullif(btrim(s."Year"), '')
  from public."SMS" s
  where public.parcel_norm(s."parcel number") = public.parcel_norm(p_parcel)
  order by s.sms_period desc nulls last
  limit 20;
$$;

commit;
