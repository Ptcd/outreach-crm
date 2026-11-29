-- 0334: Buildings. The commercial lane: troubled commercial, industrial and apartment buildings close to home,
-- ranked, for Colin alone.
--
-- Colin 2026-11-29: "I think wpie should start also allowing commercial and industrial buildings", then "let's
-- stick close to home. Waukesha, Milwaukee, ozaukee, Washington, Dodge, Walworth ... I need to be close to operate
-- those", then "keep Racine leave out jefferson". His plan for 2027 is about a dozen house flips and ONE commercial
-- value-add building that he keeps. This is the list that building comes from.
--
-- It is a table of its own, not cards. A card is texted, dealt to a caller, traced by an agent and priced by a
-- formula written for a house; none of that fits the owner of a warehouse, and Colin makes these calls himself.
-- So: nothing here is read by the texting day, the callers' lists, the agent door or the deal sheet. Only an
-- owner login reads or writes it (is_owner). The laptop writes the facts (wpie.commercial.select, pushed by
-- tools/commercial_list.py); Colin writes where each one stands. A sync never touches status, notes or next_on.

create table if not exists public.buildings (
  id               uuid primary key default gen_random_uuid(),
  wpie_property_id bigint not null unique,
  parcel_id        text,
  county           text,
  municipality     text,
  address          text,
  zip              text,
  kind             text not null check (kind in ('industrial', 'commercial', 'apartments')),
  use_name         text,
  units            integer,
  building_sqft    integer,
  year_built       integer,
  value            numeric,
  last_sale_date   date,
  last_sale_price  numeric,
  score            integer not null default 0,
  trouble          jsonb not null default '[]'::jsonb,
  trouble_line     text,
  caution          text,
  owner_name       text,
  owner_type       text,
  owner_mailing    text,
  owner_out_of_state boolean not null default false,
  people           jsonb not null default '[]'::jsonb,
  phones           jsonb not null default '[]'::jsonb,
  -- Colin's own: where it stands
  status           text not null default 'new' check (status in ('new', 'calling', 'talking', 'offer', 'passed', 'bought')),
  status_at        timestamptz,
  notes            text,
  next_on          date,
  -- the list it came from
  on_list          boolean not null default true,
  listed_at        timestamptz not null default now(),
  left_list_at     timestamptz,
  synced_at        timestamptz,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create index if not exists buildings_rank on public.buildings (on_list, score desc);

alter table public.buildings enable row level security;
drop policy if exists buildings_owner on public.buildings;
create policy buildings_owner on public.buildings for all using (public.is_owner()) with check (public.is_owner());
grant select, update on public.buildings to authenticated;
grant select, insert, update, delete on public.buildings to service_role;

create or replace function public.buildings_touch() returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  if new.status is distinct from old.status then new.status_at := now(); end if;
  return new;
end $$;
drop trigger if exists buildings_touch on public.buildings;
create trigger buildings_touch before update on public.buildings for each row execute function public.buildings_touch();

-- the laptop's sync: the facts of every building on tonight's list. Where Colin has it (status, notes, next_on) is
-- never written here. A building that fell off the list is marked, not deleted: his notes stay. A list that comes
-- in at under half the size of the one before is refused whole (a broken build must not empty the page).
create or replace function public.buildings_sync(p_rows jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare n_in integer := coalesce(jsonb_array_length(p_rows), 0); n_was integer; added integer; changed integer; gone integer; back integer;
begin
  select count(*) into n_was from public.buildings where on_list;
  if n_in = 0 or (n_was >= 20 and n_in < n_was / 2) then
    return jsonb_build_object('ok', false, 'reason', 'the list came in at ' || n_in || ' buildings against ' || n_was || ' on the page: refused, nothing changed');
  end if;
  with rows as (
    select * from jsonb_to_recordset(p_rows) as r(wpie_property_id bigint, parcel_id text, county text, municipality text, address text,
      zip text, kind text, use_name text, units integer, building_sqft numeric, year_built numeric, value numeric, last_sale_date date,
      last_sale_price numeric, score integer, trouble jsonb, trouble_line text, caution text, owner_name text, owner_type text,
      owner_mailing text, owner_out_of_state boolean, people jsonb, phones jsonb)),
  up as (
    insert into public.buildings as b (wpie_property_id, parcel_id, county, municipality, address, zip, kind, use_name, units, building_sqft,
        year_built, value, last_sale_date, last_sale_price, score, trouble, trouble_line, caution, owner_name, owner_type, owner_mailing,
        owner_out_of_state, people, phones, on_list, synced_at)
    select r.wpie_property_id, r.parcel_id, r.county, r.municipality, r.address, r.zip, r.kind, r.use_name, r.units, r.building_sqft::int,
           r.year_built::int, r.value, r.last_sale_date, r.last_sale_price, coalesce(r.score, 0), coalesce(r.trouble, '[]'::jsonb), r.trouble_line,
           r.caution, r.owner_name, r.owner_type, r.owner_mailing, coalesce(r.owner_out_of_state, false), coalesce(r.people, '[]'::jsonb),
           coalesce(r.phones, '[]'::jsonb), true, now()
      from rows r
    on conflict (wpie_property_id) do update set
      parcel_id = excluded.parcel_id, county = excluded.county, municipality = excluded.municipality, address = excluded.address,
      zip = excluded.zip, kind = excluded.kind, use_name = excluded.use_name, units = excluded.units, building_sqft = excluded.building_sqft,
      year_built = excluded.year_built, value = excluded.value, last_sale_date = excluded.last_sale_date,
      last_sale_price = excluded.last_sale_price, score = excluded.score, trouble = excluded.trouble, trouble_line = excluded.trouble_line,
      caution = excluded.caution, owner_name = excluded.owner_name, owner_type = excluded.owner_type, owner_mailing = excluded.owner_mailing,
      owner_out_of_state = excluded.owner_out_of_state, people = excluded.people, phones = excluded.phones,
      listed_at = case when b.on_list then b.listed_at else now() end, on_list = true, left_list_at = null, synced_at = now()
    returning (xmax = 0) as is_new)
  select count(*) filter (where is_new), count(*) filter (where not is_new) into added, changed from up;
  update public.buildings b set on_list = false, left_list_at = now()
   where b.on_list and not exists (select 1 from jsonb_array_elements(p_rows) x where (x->>'wpie_property_id')::bigint = b.wpie_property_id);
  get diagnostics gone = row_count;
  return jsonb_build_object('ok', true, 'on_list', n_in, 'new', added, 'refreshed', changed, 'left_the_list', gone);
end $$;
revoke all on function public.buildings_sync(jsonb) from public, anon, authenticated;
grant execute on function public.buildings_sync(jsonb) to service_role;
