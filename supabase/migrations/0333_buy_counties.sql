-- 0333: the counties we buy in are a rule of the server, not only of the paid phone trace.
--
-- Colin 2026-11-29: "what do you mean I thought we were only doing 21 counties in Wisconsin?", then "21".
-- The 21 (16 counties over 100,000 people plus Bayfield, Door, Oneida, Sawyer and Vilas) lived only in the laptop's
-- paid skip-trace build (wpie/core/county_policy.py). Nothing on the server knew them: agents and the statewide
-- court filings made cards in 70 counties, 2,041 live cards sat outside the 21, and 501 of the 3,178 cards texted
-- in the 14 days before this were outside.
--
-- Now: the counties are the rows of buy_counties (Colin's to change; never a list in code).
--   * card_record_block: a cold card outside them is 'outside_counties' (no first text, follow-up, next number, and
--     no place on a morning call list).
--   * agent_add_prospect: no new card outside them, and a new card must say its county.
--   * agent_phones_wanted: an owner outside them is not handed out for a trace.
--   * a cold card outside them that the seller never answered is parked (the parking the app already has: a seller
--     who writes or calls wakes it). A seller already talking to us is finished: nothing here touches a card past
--     the cold stages, a reply, a callback or the interested-seller calls.
-- Switch: campaign_control.counties_only. After changing buy_counties, run: select public.county_rule_apply();

create table if not exists public.buy_counties (
  county   text primary key,
  why      text not null,
  added_at timestamptz not null default now()
);
alter table public.buy_counties enable row level security;
drop policy if exists buy_counties_read on public.buy_counties;
create policy buy_counties_read on public.buy_counties for select to authenticated using (true);

insert into public.buy_counties (county, why) values
  ('Brown', 'over 100,000 people'), ('Dane', 'over 100,000 people'), ('Eau Claire', 'over 100,000 people'),
  ('Fond du Lac', 'over 100,000 people'), ('Kenosha', 'over 100,000 people'), ('La Crosse', 'over 100,000 people'),
  ('Marathon', 'over 100,000 people'), ('Milwaukee', 'over 100,000 people'), ('Outagamie', 'over 100,000 people'),
  ('Racine', 'over 100,000 people'), ('Rock', 'over 100,000 people'), ('Sheboygan', 'over 100,000 people'),
  ('Walworth', 'over 100,000 people'), ('Washington', 'over 100,000 people'), ('Waukesha', 'over 100,000 people'),
  ('Winnebago', 'over 100,000 people'),
  ('Bayfield', 'tourist county, approved'), ('Door', 'tourist county, approved'), ('Oneida', 'tourist county, approved'),
  ('Sawyer', 'tourist county, approved'), ('Vilas', 'tourist county, approved')
on conflict (county) do nothing;

alter table public.campaign_control add column if not exists counties_only boolean not null default true;

-- "Brown", "brown county", "Fond Du Lac" and "LaCrosse" are each one county
create or replace function public.buy_county_key(p text) returns text
language sql immutable as $$
  select regexp_replace(regexp_replace(lower(btrim(coalesce(p, ''))), '\s+county$', ''), '[^a-z]', '', 'g')
$$;

-- true only for a county that is named and is not one of ours. A card with no county is not judged here.
create or replace function public.county_outside(p_county text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select coalesce((select cc.counties_only from public.campaign_control cc where cc.id = 1), true)
     and public.buy_county_key(p_county) <> ''
     and not exists (select 1 from public.buy_counties b where public.buy_county_key(b.county) = public.buy_county_key(p_county))
$$;
revoke all on function public.county_outside(text) from public, anon;
grant execute on function public.county_outside(text) to authenticated, service_role;

-- a new cold card outside the counties is parked as it lands (the laptop's push, a county corrected later)
create or replace function public.leads_park_outside() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if new.parked_at is null and new.stage in ('opener_queued', 'postcard_mailed', 'opener_sent', 'data_fix')
     and public.county_outside(new.county)
     and (tg_op = 'INSERT' or (not exists (select 1 from public.messages m where m.lead_id = new.id and m.direction = 'in')
                               and not exists (select 1 from public.twilio_inbound ti where ti.lead_id = new.id))) then
    new.parked_at := now();
    new.parked_why := concat_ws(' | ', new.parked_why, to_char(now() at time zone 'America/Chicago', 'YYYY-MM-DD')
                      || ' outside the counties we buy in (' || btrim(new.county) || ')');
  end if;
  return new;
end $$;
drop trigger if exists leads_park_outside on public.leads;
create trigger leads_park_outside before insert or update of county on public.leads
  for each row execute function public.leads_park_outside();

-- park what is outside, wake what is inside again, and take back a text still waiting for an outside card
create or replace function public.county_rule_apply(p_now timestamptz default now()) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare parked integer; woke integer; pulled integer; d date := (p_now at time zone 'America/Chicago')::date;
begin
  update public.leads l
     set parked_at = p_now,
         parked_why = concat_ws(' | ', l.parked_why, to_char(p_now at time zone 'America/Chicago', 'YYYY-MM-DD')
                      || ' outside the counties we buy in (' || btrim(l.county) || ')')
   where l.parked_at is null and l.stage in ('opener_queued', 'postcard_mailed', 'opener_sent', 'data_fix')
     and public.county_outside(l.county)
     and not exists (select 1 from public.messages m where m.lead_id = l.id and m.direction = 'in')
     and not exists (select 1 from public.twilio_inbound ti where ti.lead_id = l.id)
     and not exists (select 1 from public.tasks t where t.lead_id = l.id and t.done_at is null and (t.kind = 'callback' or t.source = 'call_next'));
  get diagnostics parked = row_count;
  -- a county added to the list (or the switch turned off): its cards come back
  update public.leads l
     set parked_at = null,
         parked_why = concat_ws(' | ', l.parked_why, to_char(p_now at time zone 'America/Chicago', 'YYYY-MM-DD') || ' woke: the county is one we buy in')
   where l.parked_at is not null and l.rest_until is null
     and l.parked_why ~ 'outside the counties we buy in \([^)]*\)$'
     and not public.county_outside(l.county);
  get diagnostics woke = row_count;
  update public.planned_openers po
     set send_status = 'withdrawn', send_reason = 'the house is in a county we do not buy in', send_updated_at = p_now
   where po.plan_date >= d and po.send_status in ('planned', 'would_send') and po.claim_mode is null
     and public.card_record_block(po.lead_id, d) = 'outside_counties';
  get diagnostics pulled = row_count;
  return jsonb_build_object('parked', parked, 'woke', woke, 'texts_withdrawn', pulled);
end $$;
revoke all on function public.county_rule_apply(timestamptz) from public, anon, authenticated;
grant execute on function public.county_rule_apply(timestamptz) to service_role;

CREATE OR REPLACE FUNCTION public.card_record_block(p_lead_id uuid, p_day date)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case
    when not coalesce((select cc.day_rules_on from public.campaign_control cc where cc.id = 1), true) then null
    -- 0333: a county we do not buy in (Colin 2026-11-29: "21"). Cold cards only: a seller who is already
    -- talking to us is finished, wherever the house is
    when l.stage in ('opener_queued', 'postcard_mailed', 'opener_sent', 'data_fix') and public.county_outside(l.county) then 'outside_counties'
    -- the card's caller is off that day (0237): nobody is there for the reply
    when public.caller_is_off(l.locked_to, p_day) then 'caller_off_today'
    -- 0278: on a Saturday or a Sunday only the weekend caller's cards are texted (Colin 2026-11-22)
    when extract(isodow from p_day) in (6, 7)
         and (select cc.weekend_text_caller from public.campaign_control cc where cc.id = 1) is not null
         and public.card_caller(l.id) is distinct from (select cc.weekend_text_caller from public.campaign_control cc where cc.id = 1)
      then 'weekend_other_caller'
    -- a Sunday that was opened (0240): a number in a state that bars or limits Sunday texts waits for Monday
    when extract(isodow from p_day) = 7
         and exists (select 1 from public.contacts c where c.lead_id = l.id and c.kind = 'phone' and c.status = 'ok'
                      and left(c.value_normalized, 3) = any (public.sunday_closed_area_codes())) then 'state_bars_sunday'
    when l.wpie_owner_id > 0 and f.wpie_owner_id is null then 'no_record_verdict'
    when l.wpie_owner_id > 0 and f.as_of < p_day - 7 then 'record_verdict_stale'
    when l.wpie_owner_id > 0 and f.verdict <> 'ok'
         and not (f.verdict = 'probate_floor_30d' and f.not_before is not null and f.not_before <= p_day) then f.verdict
    -- any card's sale date, the agents' cards too (0233)
    when (select s.sale_date from public.card_sale_dates s where s.lead_id = l.id) < p_day + 14 then 'sheriff_sale_inside_14d'
    when not (coalesce(f.need, false) or coalesce(m.tax_years, 0) >= 2
              or coalesce(m.family_list, '') ~ '(estate|foreclosure|condition|legal_money)'
              or array_to_string(l.reasons_to_sell, ', ') ~* 'foreclos|sheriff|estate|inherit|probate|court debt|judgment|tax warrant|code|nuisance|vacan|raze|condemn')
      then 'want_not_need'
    when coalesce(f.equity, e.equity_grade) = 'thin' then 'equity_thin'
    when coalesce(f.equity, e.equity_grade) = 'underwater' then 'equity_underwater'
  end
  from public.leads l
  left join public.text_fitness f on f.wpie_owner_id = l.wpie_owner_id and l.wpie_owner_id > 0
  left join public.lead_motivation m on m.lead_id = l.id
  left join public.equity_inputs e on e.lead_id = l.id
  where l.id = p_lead_id
$function$;

CREATE OR REPLACE FUNCTION public.agent_add_prospect(p jsonb, p_agent text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  ak     text := public.addr_key(p->>'address');
  akm    text := public.addr_key(public.addr_main(p->>'address'));
  zip    text := left(coalesce(p->>'zip', ''), 5);
  ints   jsonb;
  it     jsonb;
  own    jsonb;
  owner  text;
  lid    uuid;
  ex     public.leads;
  ex2    public.leads;
  v_match text;
  status text := 'created';
  ph     jsonb;
  r      jsonb;
  num    text;
  pid    uuid;
  iid    uuid;
  v_kind text;
  firstnum text;
  added  jsonb := '[]'::jsonb;
  skipped jsonb := '[]'::jsonb;
  results jsonb := '[]'::jsonb;
  mine   jsonb;
  reasons text[];
  filled text[] := '{}';
  -- the parcel: the door's parcel field, else a single "Parcel:" line in the notes (two different ones: none) (0161)
  v_parcel text := coalesce(nullif(left(btrim(coalesce(p->>'parcel', p->>'parcel_id')), 80), ''),
                            case when cardinality(public.notes_parcels(p->>'notes')) = 1 then (public.notes_parcels(p->>'notes'))[1] end);
  roles  text[] := array['owner_of_record', 'co_owner', 'personal_representative', 'special_administrator', 'heir', 'trustee', 'spouse', 'occupant', 'other'];
  w      record;
begin
  -- 0307: a load that names the laptop's owner id needs no address of its own. The owner's card, else its
  -- phones_wanted row, says which house it is (Muse 2's batch 9, 2026-11-22: 102 numbers for owners with no card
  -- were refused 'no address' because the entries carried the owner id and the phones only). What the agent did
  -- send still wins.
  if ak is null and coalesce(p->>'wpie_owner_id', '') ~ '^[0-9]+$' then
    select l.property_address as address, l.property_zip as zip, l.municipality, l.county, null::text as parcel,
           null::text as owner_name, null::text as owner_type,
           null::text as mailing_street, null::text as mailing_city, null::text as mailing_state, null::text as mailing_zip
      into w from public.leads l
     where l.wpie_owner_id = (p->>'wpie_owner_id')::int and coalesce(btrim(l.property_address), '') <> ''
     order by l.created_at limit 1;
    if w.address is null then
      select pw.property_address as address, pw.property_zip as zip,
             regexp_replace(regexp_replace(initcap(pw.municipality), '^(City|Village) Of ', ''), '^Town Of ', 'Town of ') as municipality,
             pw.county, pw.parcel_id as parcel, pw.owner_name, pw.owner_type,
             pw.mailing_street, pw.mailing_city, pw.mailing_state, pw.mailing_zip
        into w from public.phones_wanted pw
       where pw.wpie_owner_id = (p->>'wpie_owner_id')::int and coalesce(btrim(pw.property_address), '') <> '';
    end if;
    if w.address is not null then
      p := jsonb_strip_nulls(jsonb_build_object('address', w.address, 'zip', w.zip, 'municipality', w.municipality,
             'county', w.county, 'parcel', w.parcel, 'owner_name', w.owner_name, 'owner_type', w.owner_type,
             'mailing_street', w.mailing_street, 'mailing_city', w.mailing_city, 'mailing_state', w.mailing_state,
             'mailing_zip', w.mailing_zip))
           || (select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from jsonb_each(p) e(k, v)
                where not (jsonb_typeof(v) = 'null' or (jsonb_typeof(v) = 'string' and btrim(v #>> '{}') = '')));
      ak := public.addr_key(p->>'address');
      akm := public.addr_key(public.addr_main(p->>'address'));
      zip := left(coalesce(p->>'zip', ''), 5);
      v_parcel := coalesce(nullif(left(btrim(coalesce(p->>'parcel', p->>'parcel_id')), 80), ''),
                           case when cardinality(public.notes_parcels(p->>'notes')) = 1 then (public.notes_parcels(p->>'notes'))[1] end);
    end if;
  end if;
  if ak is null then
    return jsonb_build_object('status', 'rejected', 'reason', case when coalesce(p->>'wpie_owner_id', '') ~ '^[0-9]+$'
      then 'no address: that owner id has no card and no phones_wanted row with an address; send the property address'
      else 'no address' end);
  end if;
  ints := case when jsonb_typeof(p->'interests') = 'array' and jsonb_array_length(p->'interests') > 0 then p->'interests'
               else jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('name', p->>'owner_name', 'role', 'owner_of_record', 'legacy', true,
                      'mailing_street', p->>'mailing_street', 'mailing_city', p->>'mailing_city', 'mailing_state', p->>'mailing_state',
                      'mailing_zip', p->>'mailing_zip', 'phones', coalesce(p->'phones', '[]'::jsonb)))) end;
  for it in select * from jsonb_array_elements(ints) loop
    if coalesce(btrim(it->>'name'), '') = '' then return jsonb_build_object('status', 'rejected', 'reason', 'every person needs a name'); end if;
    if coalesce(it->>'role', 'other') <> all(roles) then
      return jsonb_build_object('status', 'rejected', 'reason', 'role is one of ' || array_to_string(roles, ', '));
    end if;
  end loop;
  select x into own from jsonb_array_elements(ints) x where x->>'role' = 'owner_of_record' limit 1;
  owner := coalesce(nullif(btrim(p->>'owner_name'), ''), own->>'name', ints->0->>'name');
  if coalesce(btrim(owner), '') = '' then return jsonb_build_object('status', 'rejected', 'reason', 'no owner name'); end if;
  own := coalesce(own, '{}'::jsonb);
  -- the laptop's owner id (phones_wanted, 0190): the card for that owner, whatever its address spelling
  if coalesce(p->>'wpie_owner_id', '') ~ '^[0-9]+$' then
    select * into ex from public.leads l where l.wpie_owner_id = (p->>'wpie_owner_id')::int;
  end if;
  if ex.id is null then
  select * into ex from public.leads l
   where (public.addr_key(l.property_address) = ak or public.addr_key(public.addr_main(l.property_address)) = akm)
     -- 0298: a ZIP that differs is not a different house when the town is the same (2100 Illinois St, Racine: the card
     -- said 53403, the load said 53405, and a second card was made for one house, with a second caller)
     and (zip = '' or coalesce(l.property_zip, '') = '' or left(l.property_zip, 5) = zip
          or (public.muni_key(l.municipality) <> '' and public.muni_key(l.municipality) = public.muni_key(coalesce(p->>'city', p->>'municipality'))
              and (coalesce(l.county, '') = '' or coalesce(p->>'county', '') = '' or lower(btrim(l.county)) = lower(btrim(p->>'county')))))
   order by (public.addr_key(l.property_address) = ak) desc, (lower(l.owner_name) = lower(owner)) desc, (l.wpie_owner_id > 0) desc, l.created_at limit 1;
  end if;
  -- 0331: the same house under another spelling. 58 houses had two live cards on 2026-11-27 because "1329 Tompkins Dr"
  -- and "1329 Tompkins Dr Unit E" (same owner), "Timothy La" and "Timothy Ln", and one parcel written with and without
  -- its county prefix were each read as two houses.
  if ex.id is null then
    select * into ex from public.leads l
     where l.id = public.same_house_card(p->>'address', coalesce(p->>'city', p->>'municipality'), p->>'county', v_parcel, owner);
    if ex.id is not null then v_match := 'same_house'; end if;
  end if;
  -- a card closed as a duplicate stands for the card that was kept: the load goes there, not onto a dead card
  if ex.id is not null and ex.stage = 'dead' and coalesce(ex.dead_reason, '') ~ '^duplicate of card [0-9a-f-]{36}' then
    select * into ex2 from public.leads l where l.id = substring(ex.dead_reason from '^duplicate of card ([0-9a-f-]{36})')::uuid;
    if ex2.id is not null then ex := ex2; v_match := coalesce(v_match || ', ', '') || 'kept_card'; end if;
  end if;
  select coalesce(array_agg(distinct coalesce(nullif(x->>'label', ''), x->>'kind')), '{}') into reasons
    from jsonb_array_elements(coalesce(p->'reasons', '[]'::jsonb)) x where coalesce(x->>'kind', '') <> '';
  if ex.id is null then
    -- 0333: a new card is made only in a county we buy in (Colin 2026-11-29: "21"). People and numbers for a card
    -- that already exists are still taken, wherever it is.
    if coalesce((select cc.counties_only from public.campaign_control cc where cc.id = 1), true) then
      if coalesce(btrim(p->>'county'), '') = '' then
        return jsonb_build_object('status', 'rejected', 'reason', 'send the county: a new card needs the county the house is in, because cards are made only in the counties we buy in');
      end if;
      if public.county_outside(p->>'county') then
        return jsonb_build_object('status', 'rejected', 'reason', 'outside the counties we buy in: no new card is made in '
          || btrim(p->>'county') || '. The counties are ' || (select string_agg(b.county, ', ' order by b.county) from public.buy_counties b)
          || '. Do not trace or load owners anywhere else.');
      end if;
    end if;
    insert into public.leads (wpie_owner_id, owner_name, owner_type, mailing_street, mailing_city, mailing_state, mailing_zip,
                              lane, county, municipality, property_address, property_zip, property_type, units,
                              reasons_to_sell, stage, source, notes, parcel_id)
    values (case when coalesce(p->>'wpie_owner_id', '') ~ '^[0-9]+$' then (p->>'wpie_owner_id')::int else -nextval('public.agent_prospect_seq') end, owner, nullif(p->>'owner_type', ''),
            nullif(coalesce(p->>'mailing_street', own->>'mailing_street'), ''), nullif(coalesce(p->>'mailing_city', own->>'mailing_city'), ''),
            nullif(coalesce(p->>'mailing_state', own->>'mailing_state'), ''), nullif(coalesce(p->>'mailing_zip', own->>'mailing_zip'), ''),
            case when p->>'lane' = 'hold' then 'hold'::public.lead_lane else 'flip'::public.lead_lane end,
            nullif(p->>'county', ''), nullif(coalesce(p->>'city', p->>'municipality'), ''), btrim(p->>'address'),
            nullif(p->>'zip', ''), nullif(p->>'property_type', ''), nullif(p->>'units', '')::int,
            reasons, 'opener_queued', coalesce(nullif(p->>'source', ''), 'muse'), nullif(p->>'notes', ''), v_parcel)
    returning id into lid;
  else
    lid := ex.id;
    status := case when ex.wpie_owner_id < 0 then 'updated' else 'already_have' end;
    -- verified facts fill the card's EMPTY fields, never overwrite one (0129): before, they only went into the notes
    if ex.property_zip is null and nullif(p->>'zip', '') is not null then filled := filled || 'property_zip'::text; end if;
    if ex.mailing_street is null and nullif(coalesce(p->>'mailing_street', own->>'mailing_street'), '') is not null then filled := filled || 'mailing_address'::text; end if;
    if ex.units is null and coalesce(p->>'units', '') ~ '^[0-9]+$' then filled := filled || 'units'::text; end if;
    if ex.property_type is null and nullif(p->>'property_type', '') is not null then filled := filled || 'property_type'::text; end if;
    if ex.county is null and nullif(p->>'county', '') is not null then filled := filled || 'county'::text; end if;
    if ex.municipality is null and nullif(coalesce(p->>'city', p->>'municipality'), '') is not null then filled := filled || 'municipality'::text; end if;
    if ex.owner_type is null and nullif(p->>'owner_type', '') is not null then filled := filled || 'owner_type'::text; end if;
    -- an agent card's empty parcel is filled (0161); a laptop card's parcel is the laptop's, never the agent's
    if ex.wpie_owner_id < 0 and coalesce(btrim(ex.parcel_id), '') = '' and v_parcel is not null then filled := filled || 'parcel_id'::text; end if;
    update public.leads set reasons_to_sell = coalesce((select array_agg(distinct x) from unnest(reasons_to_sell || reasons) x), '{}'::text[]),
           notes = case when nullif(p->>'notes', '') is null then notes else concat_ws(' | ', notes, 'Muse: ' || (p->>'notes')) end,
           property_zip = coalesce(property_zip, nullif(left(p->>'zip', 10), '')),
           -- the mailing address goes in whole or not at all: never one card's street with another's ZIP
           mailing_street = case when 'mailing_address' = any(filled) then nullif(coalesce(p->>'mailing_street', own->>'mailing_street'), '') else mailing_street end,
           mailing_city = case when 'mailing_address' = any(filled) then nullif(coalesce(p->>'mailing_city', own->>'mailing_city'), '') else mailing_city end,
           mailing_state = case when 'mailing_address' = any(filled) then nullif(coalesce(p->>'mailing_state', own->>'mailing_state'), '') else mailing_state end,
           mailing_zip = case when 'mailing_address' = any(filled) then nullif(coalesce(p->>'mailing_zip', own->>'mailing_zip'), '') else mailing_zip end,
           units = coalesce(units, case when coalesce(p->>'units', '') ~ '^[0-9]+$' then (p->>'units')::int end),
           property_type = coalesce(property_type, nullif(p->>'property_type', '')),
           county = coalesce(county, nullif(p->>'county', '')),
           municipality = coalesce(municipality, nullif(coalesce(p->>'city', p->>'municipality'), '')),
           owner_type = coalesce(owner_type, nullif(p->>'owner_type', '')),
           parcel_id = case when 'parcel_id' = any(filled) then v_parcel else parcel_id end,
           updated_at = now()
     where id = lid;
  end if;
  for it in select * from jsonb_array_elements(ints) loop
    mine := '[]'::jsonb;
    pid := null; iid := null;
    if not (it ? 'legacy') then
      v_kind := case when it->>'kind' in ('person', 'entity', 'household') then it->>'kind'
                   when it->>'role' = 'owner_of_record' and (coalesce(p->>'owner_type', '') not in ('individual', 'couple', '') or public.is_entity_name(it->>'name')) then 'entity'
                   when it->>'role' = 'owner_of_record' and (p->>'owner_type' = 'couple' or (it->>'name') ~ '&| AND ') then 'household'
                   when public.is_entity_name(it->>'name') then 'entity' else 'person' end;
      -- the same name already on this card is the same person
      select i.person_id into pid from public.interests i join public.people pe on pe.id = i.person_id
       where i.lead_id = lid and pe.name_key = public.person_key(it->>'name', v_kind) limit 1;
      if pid is null then
        select right(regexp_replace(coalesce(case when jsonb_typeof(x) = 'string' then x #>> '{}' else x->>'number' end, ''), '\D', '', 'g'), 10) into firstnum
          from jsonb_array_elements(coalesce(it->'phones', '[]'::jsonb)) x limit 1;
        pid := public.person_for(it->>'name', v_kind, nullif(it->>'mailing_street', ''), nullif(it->>'mailing_city', ''), nullif(it->>'mailing_state', ''),
                                 nullif(it->>'mailing_zip', ''), nullif(firstnum, ''), 'muse:' || coalesce(p_agent, 'agent'));
      end if;
      iid := public.add_interest(lid, pid, coalesce(it->>'role', 'other'), 'muse:' || coalesce(p_agent, 'agent'));
      -- a known role from the agent replaces the guess the backfill made ("other")
      update public.interests set role = coalesce(it->>'role', role), notes = coalesce(nullif(it->>'notes', ''), notes)
       where id = iid and (role = 'other' or it->>'role' is not null) and not (role = 'owner_of_record' and coalesce(it->>'role', '') = 'other');
      update public.people set mailing_street = coalesce(nullif(it->>'mailing_street', ''), mailing_street), mailing_city = coalesce(nullif(it->>'mailing_city', ''), mailing_city),
             mailing_state = coalesce(nullif(it->>'mailing_state', ''), mailing_state), mailing_zip = coalesce(nullif(it->>'mailing_zip', ''), mailing_zip),
             mail_key = coalesce(public.mail_key(nullif(it->>'mailing_street', ''), nullif(it->>'mailing_zip', '')), mail_key), updated_at = now()
       where id = pid;
      if it->>'status' in ('deceased', 'do_not_contact') then
        update public.people set status = it->>'status', status_reason = coalesce(nullif(it->>'status_reason', ''), 'from the import'), status_at = now() where id = pid;
        update public.interests set status = it->>'status', status_at = now() where person_id = pid;
      elsif it->>'status' in ('not_the_contact', 'closed') then
        update public.interests set status = it->>'status', status_reason = nullif(it->>'status_reason', ''), status_at = now() where id = iid;
      end if;
    end if;
    for ph in select * from jsonb_array_elements(coalesce(it->'phones', '[]'::jsonb)) loop
      num := right(regexp_replace(coalesce(case when jsonb_typeof(ph) = 'string' then ph #>> '{}' else ph->>'number' end, ''), '\D', '', 'g'), 10);
      if num !~ '^[2-9][0-9]{2}[2-9][0-9]{6}$' then
        skipped := skipped || jsonb_build_object('number', coalesce(ph->>'number', ph #>> '{}'), 'why', 'not a US phone number');
        continue;
      end if;
      if (pid is null and exists (select 1 from public.contacts c where c.lead_id = lid and c.value_normalized = num))
         or (pid is not null and exists (select 1 from public.contacts c where c.lead_id = lid and c.value_normalized = num and c.person_id = pid)) then
        skipped := skipped || jsonb_build_object('number', num, 'why', 'already on this card');
        continue;
      end if;
      insert into public.contacts (lead_id, kind, value, value_normalized, person_name, line_type, source, confidence, note, person_id)
      values (lid, 'phone', num, num, coalesce(nullif(ph->>'name', ''), case when pid is not null then it->>'name' end), nullif(lower(ph->>'type'), ''),
              'muse:' || coalesce(p_agent, 'agent'), nullif(ph->>'confidence', '')::numeric, nullif(ph->>'note', ''), pid);
      added := added || to_jsonb(num);
      mine := mine || jsonb_strip_nulls(jsonb_build_object('number', num,
        'also_on', (select jsonb_agg(distinct jsonb_build_object('lead_id', c.lead_id, 'address', l2.property_address))
                      from public.contacts c join public.leads l2 on l2.id = c.lead_id where c.value_normalized = num and c.lead_id <> lid)));
      if exists (select 1 from public.suppressed_phones s where s.phone10 = num) then
        skipped := skipped || jsonb_build_object('number', num, 'why', 'opted out before: kept on the card, never texted');
      end if;
    end loop;
    results := results || jsonb_build_object('name', it->>'name', 'role', coalesce(it->>'role', 'other'),
      'interest_id', coalesce(iid, (select i.id from public.interests i where i.lead_id = lid and i.role = 'owner_of_record' limit 1)),
      'phones_added', mine);
  end loop;
  for r in select * from jsonb_array_elements(coalesce(p->'reasons', '[]'::jsonb)) loop
    if coalesce(r->>'kind', '') = '' then continue; end if;
    insert into public.prospect_reasons (lead_id, kind, detail, event_date, amount, source, added_by)
    values (lid, r->>'kind', nullif(r->>'detail', ''), nullif(r->>'date', '')::date, nullif(r->>'amount', '')::numeric,
            nullif(r->>'source', ''), p_agent)
    on conflict do nothing;
  end loop;
  return jsonb_build_object('status', status, 'lead_id', lid, 'phones_added', added, 'phones_skipped', skipped, 'interests', results,
    'filled', to_jsonb(filled),
    'match', v_match,
    'parcel', coalesce(nullif(btrim(ex.parcel_id), ''), v_parcel),
    -- an agent card that already has a different parcel keeps it; the result says so
    'parcel_conflict', case when ex.wpie_owner_id < 0 and coalesce(btrim(ex.parcel_id), '') <> '' and v_parcel is not null
                             and regexp_replace(upper(ex.parcel_id), '[^0-9A-Z]', '', 'g') <> regexp_replace(upper(v_parcel), '[^0-9A-Z]', '', 'g')
                            then jsonb_build_object('card', ex.parcel_id, 'sent', v_parcel) end,
    'existing', case when ex.id is null then null else jsonb_build_object('owner_name', ex.owner_name, 'stage', ex.stage,
      'source', coalesce(ex.source, case when ex.wpie_owner_id > 0 then 'laptop' end),
      'texted', exists (select 1 from public.messages m where m.lead_id = ex.id and m.direction = 'out' and m.channel = 'sms')) end);
end $function$;

CREATE OR REPLACE FUNCTION public.agent_phones_wanted(p_agent text, p_limit integer DEFAULT 100, p_county text DEFAULT NULL::text, p_need text DEFAULT NULL::text, p_counts_only boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare ids integer[]; out jsonb; counts jsonb;
begin
  select jsonb_build_object(
           'open', count(*) filter (where done_at is null and (claimed_at is null or claimed_at < now() - interval '2 days') and (tried_at is null or tried_at < now() - interval '30 days')),
           'tried_no_number', count(*) filter (where done_at is null and tried_at >= now() - interval '30 days'),
           'open_real_need', count(*) filter (where done_at is null and need = 'real need' and (claimed_at is null or claimed_at < now() - interval '2 days')),
           'claimed', count(*) filter (where done_at is null and claimed_at >= now() - interval '2 days'),
           'yours', count(*) filter (where done_at is null and claimed_by = p_agent and claimed_at >= now() - interval '2 days'),
           'done_7d', count(*) filter (where done_at > now() - interval '7 days'),
           'outside_counties_not_handed_out', count(*) filter (where done_at is null and public.county_outside(county)),
           'by_county', (select coalesce(jsonb_object_agg(county, n), '{}'::jsonb) from (
               select county, count(*) n from public.phones_wanted where done_at is null group by county order by n desc limit 30) c))
    into counts from public.phones_wanted;
  if coalesce(p_counts_only, false) then return jsonb_build_object('counts', counts, 'owners', '[]'::jsonb); end if;
  with pick as (
    select w.wpie_owner_id from public.phones_wanted w
     where w.done_at is null and (w.claimed_at is null or w.claimed_at < now() - interval '2 days' or w.claimed_by = p_agent)
       -- 0298: an owner someone traced and found no number for is not handed out again for 30 days
       and (w.tried_at is null or w.tried_at < now() - interval '30 days')
       and (p_county is null or w.county = p_county)
       and not public.county_outside(w.county)   -- 0333: never hand out an owner in a county we do not buy in
       and (p_need is null or w.need = p_need)
     order by (w.need = 'real need') desc, w.tax_years desc, w.listed_on, w.wpie_owner_id
     limit greatest(1, least(coalesce(p_limit, 100), 500))
     for update skip locked),
  u as (update public.phones_wanted w set claimed_by = p_agent, claimed_at = now(), updated_at = now()
          from pick where w.wpie_owner_id = pick.wpie_owner_id returning w.wpie_owner_id)
  select coalesce(array_agg(wpie_owner_id), '{}') into ids from u;
  select coalesce(jsonb_agg(jsonb_build_object(
           'wpie_owner_id', w.wpie_owner_id, 'owner_name', w.owner_name, 'owner_type', w.owner_type,
           'mailing_street', w.mailing_street, 'mailing_city', w.mailing_city, 'mailing_state', w.mailing_state, 'mailing_zip', w.mailing_zip,
           'address', w.property_address, 'city', w.municipality, 'zip', w.property_zip, 'county', w.county, 'parcel', w.parcel_id,
           'lane', w.lane, 'reasons', to_jsonb(w.reasons), 'tax_years', w.tax_years, 'need', w.need, 'why', w.why,
           'est_value', w.est_value, 'assessed', w.assessed, 'year_built', w.year_built, 'sqft', w.building_sqft,
           'existing_card', (select l.id from public.leads l where l.wpie_owner_id = w.wpie_owner_id))
           order by (w.need = 'real need') desc, w.tax_years desc, w.listed_on, w.wpie_owner_id), '[]'::jsonb)
    into out from public.phones_wanted w where w.wpie_owner_id = any(ids);
  return jsonb_build_object('counts', counts, 'owners', out);
end $function$;

select public.county_rule_apply();
