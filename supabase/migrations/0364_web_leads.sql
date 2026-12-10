-- 0364: a seller who fills the form on the new seller site (wicashhomebuyers.com, bought 2026-12-10) becomes a card,
-- and whoever is working is dinged every two minutes until they dial, like a missed call (0355).
-- Colin 2026-12-10, after the keyword research: "i think we should do a new site thats more branded and has some exact
-- match keyword in the brand name", then "send it". The site posts to the Edge Function web-lead, which calls
-- web_lead_take with the service key. Nothing here texts a seller: a form is answered by a person on the phone.
--
-- web_leads    every form as it came in (owners read it; nobody edits it).
-- web_lead_take  one form -> the card for that house (same address, or same_house_card) or a new card, a person and
--               their number on it, a call task at the top of the caller's list. A closed or cold card is put back in
--               play (stage reply_received, so no cold opener goes to someone who asked us to call), never a
--               do-not-contact card: that one is left as it is and Colin gets a task.
-- web_leads_due  who is owed a call: a form in the last 48 hours (campaign_control.web_lead_hours) with no dial since.
-- call_now_claim / call_now_card / call_now_list  learn why = 'web'. Switch: campaign_control.web_lead_dings.

set lock_timeout = '3s';

alter table public.campaign_control add column if not exists web_lead_dings boolean not null default true;
alter table public.campaign_control add column if not exists web_lead_hours integer not null default 48;

alter table public.call_now_dings drop constraint if exists call_now_dings_why_check;
alter table public.call_now_dings add constraint call_now_dings_why_check check (why = any (array['reply', 'booked', 'missed', 'web']));

create table if not exists public.web_leads (
  id          uuid primary key default gen_random_uuid(),
  at          timestamptz not null default now(),
  site        text,
  page        text,
  name        text not null,
  phone10     text not null,
  email       text,
  address     text not null,
  city        text,
  zip         text,
  situation   text,
  message     text,
  consent     boolean not null default false,
  consent_text text,
  utm         jsonb not null default '{}'::jsonb,
  ip_key      text,
  user_agent  text,
  lead_id     uuid references public.leads(id) on delete set null,
  match       text,          -- new_card | same_address | same_house | dnc_card
  county      text,
  outside     boolean,       -- a county we do not buy in (a seller who asked is still called)
  test        boolean not null default false,
  note        text
);
create index if not exists web_leads_at on public.web_leads (at desc);
create index if not exists web_leads_lead on public.web_leads (lead_id, at desc);
create index if not exists web_leads_ip on public.web_leads (ip_key, at desc);
alter table public.web_leads enable row level security;
drop policy if exists web_leads_owner_read on public.web_leads;
create policy web_leads_owner_read on public.web_leads for select to authenticated using (public.is_owner());
revoke all on public.web_leads from anon, authenticated;
grant select on public.web_leads to authenticated;

create or replace function public.web_lead_take(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name  text := left(regexp_replace(btrim(coalesce(p->>'name', '')), '\s+', ' ', 'g'), 120);
  v_phone text := right(regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g'), 10);
  v_email text := nullif(left(btrim(coalesce(p->>'email', '')), 160), '');
  v_addr  text := left(regexp_replace(btrim(coalesce(p->>'address', '')), '\s+', ' ', 'g'), 200);
  v_city  text := nullif(left(btrim(coalesce(p->>'city', '')), 80), '');
  v_zip   text := nullif(left(regexp_replace(coalesce(p->>'zip', ''), '[^0-9]', '', 'g'), 5), '');
  v_sit   text := nullif(left(btrim(coalesce(p->>'situation', '')), 80), '');
  v_msg   text := nullif(left(btrim(coalesce(p->>'message', '')), 1500), '');
  v_ip    text := nullif(left(coalesce(p->>'ip_key', ''), 64), '');
  v_test  boolean := coalesce(p->>'name', '') ilike 'TEST%';
  v_county text; v_said text; v_note text; v_match text; v_from text;
  wid uuid; lid uuid; pid uuid; who public.team_person; ex public.leads; ex2 public.leads;
begin
  if v_name = '' then return jsonb_build_object('ok', false, 'error', 'name'); end if;
  if v_phone !~ '^[2-9][0-9]{2}[2-9][0-9]{6}$' then return jsonb_build_object('ok', false, 'error', 'phone'); end if;
  if v_addr = '' or v_addr !~ '[0-9]' then return jsonb_build_object('ok', false, 'error', 'address'); end if;
  if not coalesce((p->>'consent')::boolean, false) then return jsonb_build_object('ok', false, 'error', 'consent'); end if;
  -- five forms an hour from one connection is somebody playing with it
  if v_ip is not null and (select count(*) from public.web_leads w where w.ip_key = v_ip and w.at > now() - interval '1 hour') >= 5 then
    return jsonb_build_object('ok', false, 'error', 'too_many');
  end if;

  v_county := public.zip_county(v_zip);
  v_said := concat_ws('. ', v_sit, v_msg);
  v_note := 'Website form ' || to_char(now() at time zone 'America/Chicago', 'Mon FMDD FMHH12:MI AM')
            || ' (' || coalesce(nullif(p->>'site', ''), 'website') || '): ' || v_name || ', ' || v_phone
            || coalesce(', ' || v_email, '') || coalesce('. ' || nullif(v_said, ''), '') || '.';

  insert into public.web_leads (site, page, name, phone10, email, address, city, zip, situation, message, consent, consent_text,
                                utm, ip_key, user_agent, county, outside, test)
  values (nullif(left(p->>'site', 120), ''), nullif(left(p->>'page', 300), ''), v_name, v_phone, v_email, v_addr, v_city, v_zip,
          v_sit, v_msg, true, nullif(left(p->>'consent_text', 600), ''),
          case when jsonb_typeof(p->'utm') = 'object' then p->'utm' else '{}'::jsonb end, v_ip, nullif(left(p->>'user_agent', 300), ''),
          v_county, case when v_county is null then null else public.county_outside(v_county) end, v_test)
  returning id into wid;

  -- the card for this house: the same address in the same town or ZIP, else the same house under another spelling
  select * into ex from public.leads l
   where public.addr_key(l.property_address) = public.addr_key(v_addr)
     and (v_zip is null or coalesce(l.property_zip, '') = '' or left(l.property_zip, 5) = v_zip
          or (v_city is not null and public.muni_key(l.municipality) <> '' and public.muni_key(l.municipality) = public.muni_key(v_city)))
   order by (l.stage not in ('dead', 'dnc')) desc, (l.wpie_owner_id > 0) desc, l.created_at limit 1;
  if ex.id is not null then v_match := 'same_address'; end if;
  if ex.id is null then
    select * into ex from public.leads l where l.id = public.same_house_card(v_addr, v_city, v_county, null, v_name);
    if ex.id is not null then v_match := 'same_house'; end if;
  end if;
  -- a card closed as a duplicate stands for the card that was kept
  if ex.id is not null and ex.stage = 'dead' and coalesce(ex.dead_reason, '') ~ '^duplicate of card [0-9a-f-]{36}' then
    select * into ex2 from public.leads l where l.id = substring(ex.dead_reason from '^duplicate of card ([0-9a-f-]{36})')::uuid;
    if ex2.id is not null then ex := ex2; end if;
  end if;

  -- whoever is working takes it: the day's caller, or the other one when only their app is open
  who := public.call_now_who(coalesce(public.call_cover(now()), 'adil')::public.team_person, now());

  if ex.id is null then
    v_match := 'new_card';
    insert into public.leads (wpie_owner_id, owner_name, lane, county, municipality, property_address, property_zip,
                              reasons_to_sell, stage, source, notes, assigned_to, locked_to, locked_at)
    values (-nextval('public.agent_prospect_seq'), v_name, 'flip'::public.lead_lane, v_county, v_city, v_addr, v_zip,
            array['Filled the website form'], 'reply_received', 'web', v_note, who, who, now())
    returning id into lid;
  else
    lid := ex.id;
    if ex.stage::text = 'dnc' then
      -- they asked us before to stop; a form is a new ask, but that call is Colin's, not a ding
      v_match := 'dnc_card';
      update public.leads set notes = concat_ws(' | ', notes, v_note), updated_at = now() where id = lid;
      insert into public.tasks (lead_id, due_at, kind, owner, source, title, note, phone10, source_key)
      values (lid, now(), 'call', 'colin', 'web_lead', 'Website form from a do-not-contact card',
              'This card is marked do not contact, and they just filled the website form. ' || coalesce(nullif(v_said, ''), '') || ' Your call whether to phone them.',
              v_phone, 'web:' || wid::text);
    else
      v_from := ex.stage::text;
      update public.leads
         set notes = concat_ws(' | ', notes, v_note),
             reasons_to_sell = coalesce((select array_agg(distinct x) from unnest(coalesce(reasons_to_sell, '{}'::text[]) || array['Filled the website form']) x), '{}'::text[]),
             stage = case when public.card_is_closed(stage) or stage::text in ('postcard_mailed', 'opener_queued', 'opener_sent', 'data_fix', 'follow_up')
                          then 'reply_received'::public.lead_stage else stage end,
             reopened_at = case when public.card_is_closed(stage) then now() else reopened_at end,
             reopened_reason = case when public.card_is_closed(stage) then 'Filled the website form' else reopened_reason end,
             county = coalesce(county, v_county), municipality = coalesce(municipality, v_city), property_zip = coalesce(property_zip, v_zip),
             updated_at = now()
       where id = lid;
      if public.card_is_closed(ex.stage) then
        insert into public.belt_events (lead_id, event, payload, by)
        values (lid, 'reopened', jsonb_build_object('app', '0364', 'why', 'filled the website form', 'from_stage', v_from, 'web_lead', wid), 'web');
      end if;
      -- a card nobody owns goes to whoever is working
      if public.card_caller(lid) is null then
        update public.leads set assigned_to = who, locked_to = who, locked_at = now() where id = lid;
      end if;
    end if;
  end if;

  -- the person and the number they gave
  pid := public.person_for(v_name, 'person', null, null, null, null, v_phone, 'web');
  if pid is not null then perform public.add_interest(lid, pid, 'other', 'web'); end if;
  if not exists (select 1 from public.contacts c where c.lead_id = lid and c.kind = 'phone' and c.value_normalized = v_phone) then
    insert into public.contacts (lead_id, kind, value, value_normalized, person_name, source, confidence, note, person_id)
    values (lid, 'phone', v_phone, v_phone, v_name, 'web', 1, 'They gave this number on the website form and asked to be called', pid);
  end if;

  -- the call goes to the top of the caller's list (Power hour keeps owed calls first)
  if v_match <> 'dnc_card' and not v_test then
    insert into public.tasks (lead_id, due_at, kind, owner, source, title, note, phone10, source_key)
    select lid, now(), 'call', public.card_caller(lid), 'call_next', 'Filled the website form: call now',
           'They filled the form on the website' || coalesce(': "' || nullif(v_said, '') || '"', '') || '. Call them back right away.',
           v_phone, 'web:' || wid::text
     where public.card_caller(lid) is not null
       and not exists (select 1 from public.tasks t where t.lead_id = lid and t.done_at is null and t.source = 'call_next');
  end if;

  update public.web_leads set lead_id = lid, match = v_match where id = wid;
  return jsonb_build_object('ok', true, 'id', wid, 'lead_id', lid, 'match', v_match, 'caller', public.card_caller(lid)::text, 'county', v_county);
end $$;

revoke all on function public.web_lead_take(jsonb) from public, anon, authenticated;
grant execute on function public.web_lead_take(jsonb) to service_role;

create or replace function public.web_leads_due(p_now timestamptz default now())
returns table(lead_id uuid, caller public.team_person, sent_at timestamptz, phone10 text, said text)
language sql
stable
security definer
set search_path = public
as $$
  with w as (
    select x.lead_id, x.at, x.phone10, concat_ws('. ', nullif(x.situation, ''), nullif(x.message, '')) as said
      from public.web_leads x join public.leads l on l.id = x.lead_id
     where not x.test
       and x.at > p_now - make_interval(hours => greatest(coalesce((select c.web_lead_hours from public.campaign_control c where c.id = 1), 48), 1))
       and x.at <= p_now
       and coalesce(x.match, '') <> 'dnc_card' and l.stage::text <> 'dnc'
       and coalesce(l.owner_name, '') not ilike 'TEST%'
       and public.is_caller_person(public.card_caller(l.id))
       and not public.call_now_dialed(x.lead_id, x.at)
       -- they rang us after the form and somebody picked up
       and not exists (select 1 from public.inbound_calls a where a.from10 = x.phone10 and a.status = 'answered' and a.created_at > x.at))
  select w.lead_id, public.card_caller(w.lead_id), min(w.at), (array_agg(w.phone10 order by w.at desc))[1], (array_agg(w.said order by w.at desc))[1]
    from w group by w.lead_id
$$;

revoke all on function public.web_leads_due(timestamptz) from public, anon;
grant execute on function public.web_leads_due(timestamptz) to authenticated, service_role;


-- call_now_claim: the website forms (block marked 0364)
CREATE OR REPLACE FUNCTION public.call_now_claim(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c      public.campaign_control;
  out    jsonb := '[]'::jsonb;
  today  date := (p_now at time zone 'America/Chicago')::date;
  gaps   integer[]; total integer; k integer; last_at timestamptz; aid uuid; r record; t record; p text; n_wait integer;
  m      public.team_members; mc public.team_members; who public.team_person; was public.team_person;
  heads  boolean; lead_min integer; move_min integer;
  gaps_owed integer[]; total_owed integer;
begin
  select * into c from public.campaign_control where id = 1;
  -- a test asked for by the desk (call_now_test) goes whatever the switch or the hour says
  for t in
    update public.call_now_dings d set sent_at = p_now
     where d.kind = 'test' and d.sent_at is null and d.at > p_now - interval '15 minutes'
    returning d.*
  loop
    select * into m from public.team_members where person = t.person limit 1;
    out := out || coalesce((select jsonb_build_object('id', t.id, 'kind', 'test', 'lead_id', t.lead_id, 'person', t.person::text,
      'email', null, 'n', 1, 'of', 1, 'owner_name', l.owner_name, 'address', l.property_address, 'municipality', l.municipality,
      'said', t.said, 'warm_at', t.at, 'estate', public.card_is_estate(l.id))
      from public.leads l where l.id = t.lead_id), '[]'::jsonb);
  end loop;
  if not coalesce(c.call_now_dings, true) or public.in_quiet_hours(p_now) then return out; end if;
  gaps := coalesce(c.call_now_gaps, '{5,10,30,30,30}'::integer[]);
  total := coalesce(array_length(gaps, 1), 0) + 1;
  gaps_owed := coalesce(c.call_now_gaps_owed, gaps);
  total_owed := coalesce(array_length(gaps_owed, 1), 0) + 1;

  for r in
    select w.lead_id, w.caller, w.warm_at, w.words, l.owner_name, l.property_address, l.municipality
      from public.warm_sellers(p_now) w join public.leads l on l.id = w.lead_id
     order by w.warm_at
  loop
    if public.call_now_dialed(r.lead_id, r.warm_at) then continue; end if;          -- they did it: nothing more
    -- 0347: a card with a booked call due is dinged for the booking (below), not twice
    if coalesce(c.booked_call_dings, true) and exists (select 1 from public.booked_calls_due(p_now) b where b.lead_id = r.lead_id) then continue; end if;
    -- 0355: a call they made that nobody picked up is dinged as a missed call (below), not twice
    if coalesce(c.missed_call_dings, true) and exists (select 1 from public.missed_calls_due(p_now) x where x.lead_id = r.lead_id) then continue; end if;
    -- 0364: a seller who filled the website form is dinged for the form (below), not twice
    if coalesce(c.web_lead_dings, true) and exists (select 1 from public.web_leads_due(p_now) x where x.lead_id = r.lead_id) then continue; end if;
    -- 0344: the card goes to whoever is working (call_now_who), once for each reply, before anyone is dinged
    was := null;
    who := public.call_now_who(r.caller, p_now);
    if who is not null and who <> r.caller
       and not exists (select 1 from public.call_now_dings x where x.kind = 'moved' and x.lead_id = r.lead_id and x.warm_at = r.warm_at) then
      select * into mc from public.team_members where person = who limit 1;
      perform public.card_move(r.lead_id, who, 'wrote back interested on ' || to_char(r.warm_at at time zone 'America/Chicago', 'Mon FMDD')
                                               || ' and ' || coalesce(mc.display_name, initcap(who::text)) || ' is the one working', 'system');
      insert into public.call_now_dings (kind, lead_id, person, card_caller, warm_at, n, of, said, at, sent_at)
      values ('moved', r.lead_id, who, r.caller, r.warm_at, 0, 0, r.words, p_now, p_now) on conflict do nothing;
      -- the reply call goes to the top of the new caller's list
      update public.tasks set due_at = least(due_at, p_now), notified_at = null
       where lead_id = r.lead_id and done_at is null and source = 'call_next' and owner = who;
      was := r.caller;
      r.caller := who;
    end if;
    if public.caller_is_off(r.caller, today) then continue; end if;
    -- 0343: the dings are counted for the card's caller NOW, so a card that moved starts again for its new caller
    select count(*), max(d.at) into k, last_at from public.call_now_dings d
     where d.kind = 'ding' and d.lead_id = r.lead_id and d.warm_at = r.warm_at and d.person = r.caller;
    -- a reply that was already old when its series would begin is on the daily line instead
    if k = 0 and r.warm_at < p_now - make_interval(hours => greatest(coalesce(c.call_now_backlog_hours, 24), 1)) then continue; end if;
    if k >= total then
      -- every ding went and nobody dialed: Colin is told once, half an hour after the last
      if last_at <= p_now - interval '30 minutes' then
        aid := null;
        insert into public.call_now_dings (kind, lead_id, person, card_caller, warm_at, n, of, said, at)
        values ('gave_up', r.lead_id, 'colin', r.caller, r.warm_at, k, total, r.words, p_now)
        on conflict do nothing returning id into aid;
        if aid is not null then
          select * into mc from public.team_members where person = r.caller limit 1;
          out := out || jsonb_build_object('id', aid, 'kind', 'gave_up', 'lead_id', r.lead_id, 'person', 'colin', 'email', null,
            'n', k, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
            'said', r.words, 'warm_at', r.warm_at, 'card_caller', r.caller::text, 'card_caller_name', coalesce(mc.display_name, initcap(r.caller::text)));
        end if;
      end if;
      continue;
    end if;
    if k >= 1 then
      if last_at > p_now - make_interval(mins => greatest(gaps[k], 1)) then continue; end if;
      if k >= greatest(coalesce(c.call_now_anytime, 2), 1) and not public.caller_can_act(r.caller, p_now) then continue; end if;
    end if;
    aid := null;
    insert into public.call_now_dings (kind, lead_id, person, card_caller, warm_at, n, of, said, at)
    values ('ding', r.lead_id, r.caller, r.caller, r.warm_at, k + 1, total, r.words, p_now)
    on conflict do nothing returning id into aid;
    if aid is null then continue; end if;
    select * into m from public.team_members where person = r.caller limit 1;
    out := out || jsonb_build_object('id', aid, 'kind', 'ding', 'lead_id', r.lead_id, 'person', r.caller::text,
      'email', case when k = 0 then nullif(btrim(m.alert_email), '') end,          -- the email backup goes once, with the first
      'n', k + 1, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
      'said', r.words, 'warm_at', r.warm_at, 'estate', public.card_is_estate(r.lead_id),
      'moved_from', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = was));
  end loop;

  -- 0355: a call we owe is dinged every couple of minutes (call_now_gaps_owed), not on the reply's gaps
  gaps := gaps_owed; total := total_owed;

  -- 0355: a call nobody picked up. warm_at is when they rang.
  if coalesce(c.missed_call_dings, true) then
    for r in
      select x.lead_id, x.caller, x.missed_at, x.phone10, l.owner_name, l.property_address, l.municipality
        from public.missed_calls_due(p_now) x join public.leads l on l.id = x.lead_id
       order by x.missed_at
    loop
      -- a booked call due on the same card is dinged for the booking (below), not twice
      if coalesce(c.booked_call_dings, true) and exists (select 1 from public.booked_calls_due(p_now) b where b.lead_id = r.lead_id) then continue; end if;
      -- the card goes to whoever is working, once for each missed call, before anyone is dinged
      was := null;
      who := public.call_now_who(r.caller, p_now);
      if who is not null and who <> r.caller
         and not exists (select 1 from public.call_now_dings x where x.kind = 'moved' and x.lead_id = r.lead_id and x.warm_at = r.missed_at) then
        select * into mc from public.team_members where person = who limit 1;
        perform public.card_move(r.lead_id, who, 'they rang at ' || to_char(r.missed_at at time zone 'America/Chicago', 'Mon FMDD FMHH12:MI AM')
                                                 || ', nobody picked up, and ' || coalesce(mc.display_name, initcap(who::text)) || ' is the one working', 'system');
        insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at, sent_at)
        values ('moved', 'missed', r.lead_id, who, r.caller, r.missed_at, 0, 0, p_now, p_now) on conflict do nothing;
        was := r.caller;
        r.caller := who;
      end if;
      if public.caller_is_off(r.caller, today) then continue; end if;
      select count(*), max(d.at) into k, last_at from public.call_now_dings d
       where d.kind = 'ding' and d.lead_id = r.lead_id and d.warm_at = r.missed_at and d.person = r.caller;
      select * into m from public.team_members where person = r.caller limit 1;
      if k >= total then
        if last_at <= p_now - interval '10 minutes' then
          aid := null;
          insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at)
          values ('gave_up', 'missed', r.lead_id, 'colin', r.caller, r.missed_at, k, total, p_now)
          on conflict do nothing returning id into aid;
          if aid is not null then
            out := out || jsonb_build_object('id', aid, 'kind', 'gave_up', 'why', 'missed', 'lead_id', r.lead_id, 'person', 'colin', 'email', null,
              'n', k, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
              'said', null, 'warm_at', r.missed_at, 'card_caller', r.caller::text,
              'card_caller_name', coalesce(m.display_name, initcap(r.caller::text)));
          end if;
        end if;
        continue;
      end if;
      if k >= 1 then
        if last_at > p_now - make_interval(mins => greatest(gaps[k], 1)) then continue; end if;
        -- the first goes at once; the rest only while the caller can act (their hours, or their app open)
        if not public.caller_can_act(r.caller, p_now) then continue; end if;
      end if;
      aid := null;
      insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at)
      values ('ding', 'missed', r.lead_id, r.caller, r.caller, r.missed_at, k + 1, total, p_now)
      on conflict do nothing returning id into aid;
      if aid is null then continue; end if;
      out := out || jsonb_build_object('id', aid, 'kind', 'ding', 'why', 'missed', 'lead_id', r.lead_id, 'person', r.caller::text,
        'email', case when k = 0 then nullif(btrim(m.alert_email), '') end,
        'n', k + 1, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
        'said', null, 'warm_at', r.missed_at, 'phone10', r.phone10, 'estate', public.card_is_estate(r.lead_id),
        'moved_from', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = was));
    end loop;
  end if;

  -- 0364: a seller who filled the form on the website (wicashhomebuyers.com). warm_at is when they sent it. A call we
  -- owe: the same two-minute gaps as a missed call, the card going first to whoever is working.
  if coalesce(c.web_lead_dings, true) then
    for r in
      select x.lead_id, x.caller, x.sent_at, x.phone10, x.said, l.owner_name, l.property_address, l.municipality
        from public.web_leads_due(p_now) x join public.leads l on l.id = x.lead_id
       order by x.sent_at
    loop
      if coalesce(c.booked_call_dings, true) and exists (select 1 from public.booked_calls_due(p_now) b where b.lead_id = r.lead_id) then continue; end if;
      if coalesce(c.missed_call_dings, true) and exists (select 1 from public.missed_calls_due(p_now) x where x.lead_id = r.lead_id) then continue; end if;
      was := null;
      who := public.call_now_who(r.caller, p_now);
      if who is not null and who <> r.caller
         and not exists (select 1 from public.call_now_dings x where x.kind = 'moved' and x.lead_id = r.lead_id and x.warm_at = r.sent_at) then
        select * into mc from public.team_members where person = who limit 1;
        perform public.card_move(r.lead_id, who, 'filled the website form at ' || to_char(r.sent_at at time zone 'America/Chicago', 'Mon FMDD FMHH12:MI AM')
                                                 || ' and ' || coalesce(mc.display_name, initcap(who::text)) || ' is the one working', 'system');
        insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, said, at, sent_at)
        values ('moved', 'web', r.lead_id, who, r.caller, r.sent_at, 0, 0, r.said, p_now, p_now) on conflict do nothing;
        update public.tasks set due_at = least(due_at, p_now), notified_at = null
         where lead_id = r.lead_id and done_at is null and source = 'call_next' and owner = who;
        was := r.caller;
        r.caller := who;
      end if;
      if public.caller_is_off(r.caller, today) then continue; end if;
      select count(*), max(d.at) into k, last_at from public.call_now_dings d
       where d.kind = 'ding' and d.lead_id = r.lead_id and d.warm_at = r.sent_at and d.person = r.caller;
      select * into m from public.team_members where person = r.caller limit 1;
      if k >= total then
        if last_at <= p_now - interval '10 minutes' then
          aid := null;
          insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, said, at)
          values ('gave_up', 'web', r.lead_id, 'colin', r.caller, r.sent_at, k, total, r.said, p_now)
          on conflict do nothing returning id into aid;
          if aid is not null then
            out := out || jsonb_build_object('id', aid, 'kind', 'gave_up', 'why', 'web', 'lead_id', r.lead_id, 'person', 'colin', 'email', null,
              'n', k, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
              'said', r.said, 'warm_at', r.sent_at, 'card_caller', r.caller::text,
              'card_caller_name', coalesce(m.display_name, initcap(r.caller::text)));
          end if;
        end if;
        continue;
      end if;
      if k >= 1 then
        if last_at > p_now - make_interval(mins => greatest(gaps[k], 1)) then continue; end if;
        if not public.caller_can_act(r.caller, p_now) then continue; end if;
      end if;
      aid := null;
      insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, said, at)
      values ('ding', 'web', r.lead_id, r.caller, r.caller, r.sent_at, k + 1, total, r.said, p_now)
      on conflict do nothing returning id into aid;
      if aid is null then continue; end if;
      out := out || jsonb_build_object('id', aid, 'kind', 'ding', 'why', 'web', 'lead_id', r.lead_id, 'person', r.caller::text,
        'email', case when k = 0 then nullif(btrim(m.alert_email), '') end,
        'n', k + 1, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
        'said', r.said, 'warm_at', r.sent_at, 'phone10', r.phone10, 'estate', public.card_is_estate(r.lead_id),
        'moved_from', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = was));
    end loop;
  end if;

  -- 0347: the booked calls. warm_at is the booked time; n = 0 is the heads-up before it.
  if coalesce(c.booked_call_dings, true) then
    lead_min := greatest(coalesce(c.booked_call_lead_min, 10), 0);
    move_min := greatest(coalesce(c.booked_call_move_min, 5), 0);
    for r in
      select b.lead_id, b.caller, b.booked_at, l.owner_name, l.property_address, l.municipality
        from public.booked_calls_due(p_now) b join public.leads l on l.id = b.lead_id
       order by b.booked_at
    loop
      if public.call_now_dialed(r.lead_id, r.booked_at - interval '30 minutes') then continue; end if;   -- they called: nothing more
      -- the card's own caller first; once they are late (or are off today) it goes to whoever is working, once a booking
      was := null;
      if public.caller_is_off(r.caller, today) or p_now >= r.booked_at + make_interval(mins => move_min) then
        who := public.call_now_who(r.caller, p_now);
        if who is not null and who <> r.caller
           and not exists (select 1 from public.call_now_dings x where x.kind = 'moved' and x.lead_id = r.lead_id and x.warm_at = r.booked_at) then
          select * into mc from public.team_members where person = who limit 1;
          perform public.card_move(r.lead_id, who, 'a call was booked for ' || to_char(r.booked_at at time zone 'America/Chicago', 'Mon FMDD FMHH12:MI AM')
                                                   || ' and ' || coalesce(mc.display_name, initcap(who::text)) || ' is the one working', 'system');
          insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at, sent_at)
          values ('moved', 'booked', r.lead_id, who, r.caller, r.booked_at, 0, 0, p_now, p_now) on conflict do nothing;
          was := r.caller;
          r.caller := who;
        end if;
      end if;
      if public.caller_is_off(r.caller, today) then continue; end if;
      select count(*) filter (where d.n >= 1), max(d.at) filter (where d.n >= 1), coalesce(bool_or(d.n = 0), false) into k, last_at, heads
        from public.call_now_dings d
       where d.kind = 'ding' and d.lead_id = r.lead_id and d.warm_at = r.booked_at and d.person = r.caller;
      select * into m from public.team_members where person = r.caller limit 1;
      if p_now < r.booked_at then
        -- the heads-up: once, before the time
        if heads or k > 0 or lead_min = 0 then continue; end if;
        aid := null;
        insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at)
        values ('ding', 'booked', r.lead_id, r.caller, r.caller, r.booked_at, 0, total, p_now)
        on conflict do nothing returning id into aid;
        if aid is null then continue; end if;
        out := out || jsonb_build_object('id', aid, 'kind', 'ding', 'why', 'booked', 'early', true, 'lead_id', r.lead_id, 'person', r.caller::text,
          'email', nullif(btrim(m.alert_email), ''), 'n', 0, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address,
          'municipality', r.municipality, 'said', null, 'warm_at', r.booked_at, 'booked_at', r.booked_at, 'estate', public.card_is_estate(r.lead_id),
          'moved_from', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = was));
        continue;
      end if;
      if k >= total then
        if last_at <= p_now - interval '10 minutes' then
          aid := null;
          insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at)
          values ('gave_up', 'booked', r.lead_id, 'colin', r.caller, r.booked_at, k, total, p_now)
          on conflict do nothing returning id into aid;
          if aid is not null then
            out := out || jsonb_build_object('id', aid, 'kind', 'gave_up', 'why', 'booked', 'lead_id', r.lead_id, 'person', 'colin', 'email', null,
              'n', k, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
              'said', null, 'warm_at', r.booked_at, 'booked_at', r.booked_at, 'card_caller', r.caller::text,
              'card_caller_name', coalesce(m.display_name, initcap(r.caller::text)));
          end if;
        end if;
        continue;
      end if;
      if k >= 1 then
        if last_at > p_now - make_interval(mins => greatest(gaps[k], 1)) then continue; end if;
        if k >= greatest(coalesce(c.call_now_anytime, 2), 1) and not public.caller_can_act(r.caller, p_now) then continue; end if;
      end if;
      aid := null;
      insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, at)
      values ('ding', 'booked', r.lead_id, r.caller, r.caller, r.booked_at, k + 1, total, p_now)
      on conflict do nothing returning id into aid;
      if aid is null then continue; end if;
      out := out || jsonb_build_object('id', aid, 'kind', 'ding', 'why', 'booked', 'early', false, 'lead_id', r.lead_id, 'person', r.caller::text,
        'email', case when k = 0 and not heads then nullif(btrim(m.alert_email), '') end,     -- the email goes once: with the heads-up when there was one
        'n', k + 1, 'of', total, 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
        'said', null, 'warm_at', r.booked_at, 'booked_at', r.booked_at, 'estate', public.card_is_estate(r.lead_id),
        'moved_from', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = was));
    end loop;
  end if;

  -- once a day, at the start of each caller's hours: how many are still waiting for a call
  foreach p in array array['thalia', 'adil'] loop
    if public.caller_is_off(p::public.team_person, today) or not public.caller_hours_now(p::public.team_person, p_now) then continue; end if;
    if exists (select 1 from public.call_now_dings d where d.kind = 'waiting' and d.person::text = p and d.day = today) then continue; end if;
    select count(*) into n_wait from public.warm_sellers(p_now) w
     where w.caller::text = p
       and not public.call_now_dialed(w.lead_id, greatest(w.warm_at, p_now - interval '20 hours'))
       and not exists (select 1 from public.call_now_dings d where d.kind = 'ding' and d.lead_id = w.lead_id and d.person = w.caller and d.at > p_now - interval '3 hours');
    if n_wait = 0 then continue; end if;
    aid := null;
    insert into public.call_now_dings (kind, person, card_caller, n, of, day, at)
    values ('waiting', p::public.team_person, p::public.team_person, n_wait, n_wait, today, p_now)
    on conflict do nothing returning id into aid;
    if aid is null then continue; end if;
    select * into m from public.team_members where person::text = p limit 1;
    out := out || jsonb_build_object('id', aid, 'kind', 'waiting', 'lead_id', null, 'person', p, 'email', nullif(btrim(m.alert_email), ''), 'count', n_wait);
  end loop;
  return out;
end $function$;

-- call_now_card: web_at, and what the form said
CREATE OR REPLACE FUNCTION public.call_now_card(p_lead_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare l public.leads; d record; ph record; me public.team_person := public.wpie_person(); res jsonb; thread jsonb; nxt uuid; n_more integer;
        booked timestamptz; since timestamptz; missed timestamptz; missed_phone text;
        web_at timestamptz; web_said text; web_phone text;
begin
  perform public.card_guard(p_lead_id);
  select * into l from public.leads where id = p_lead_id;
  if l.id is null then return null; end if;
  -- the reply this is about: the newest one read as interested, else their newest text, else a test ding's words
  select x.inbound_body as body, x.inbound_at as at, x.phone10 into d from public.reply_drafts x
   where x.lead_id = p_lead_id and x.intent = any (public.warm_intents()) order by x.inbound_at desc limit 1;
  if d.at is null then
    select i.body, i.received_at as at, i.from10 as phone10 into d from public.twilio_inbound i
     where i.lead_id = p_lead_id and not coalesce(i.is_opt_out, false) order by i.received_at desc limit 1;
  end if;
  if d.at is null then
    select t.said as body, t.at, null::text as phone10 into d from public.call_now_dings t
     where t.lead_id = p_lead_id and t.kind = 'test' order by t.at desc limit 1;
  end if;
  -- a booked call: the time the seller was given, while it is ahead or not a day old
  if l.belt in ('call_booked', 'call_missed') and coalesce(l.named_event, 'call') = 'call' and l.named_date > p_now - interval '24 hours' then
    booked := l.named_date;
  end if;
  -- 0355: a call of theirs nobody picked up, in the last two days: when they rang and the number they rang from
  select max(i.created_at), (array_agg(i.from10 order by i.created_at desc))[1] into missed, missed_phone
    from public.inbound_calls i
   where i.status = 'missed' and i.created_at > p_now - interval '48 hours' and i.created_at <= p_now
     and (i.lead_id = p_lead_id
          or (i.lead_id is null and exists (select 1 from public.contacts c where c.lead_id = p_lead_id and c.kind = 'phone' and c.value_normalized = i.from10)));
  if booked is not null then missed := null; missed_phone := null; end if;
  -- 0364: the website form they filled in the last two days: when, what they said, the number they gave
  select max(w.at), (array_agg(concat_ws('. ', nullif(w.situation, ''), nullif(w.message, '')) order by w.at desc))[1],
         (array_agg(w.phone10 order by w.at desc))[1] into web_at, web_said, web_phone
    from public.web_leads w where w.lead_id = p_lead_id and not w.test and w.at > p_now - interval '48 hours' and w.at <= p_now;
  -- "already dialed" counts from their reply, or from half an hour before the booked time once that is here
  since := coalesce(d.at, p_now - interval '20 hours');
  if missed is not null then since := greatest(since, missed); end if;
  if web_at is not null then since := greatest(since, web_at); end if;
  if booked is not null and booked - interval '30 minutes' <= p_now then since := greatest(since, booked - interval '30 minutes'); end if;
  -- the number: the one they wrote from when the card still holds it as usable, else the card's best
  select c.id, c.value_normalized as phone10, c.person_name into ph from public.contacts c
   where c.lead_id = p_lead_id and c.kind = 'phone' and coalesce(c.status, 'ok') = 'ok' and not coalesce(c.suppressed, false)
   order by (c.value_normalized = coalesce(missed_phone, web_phone, d.phone10)) desc, (coalesce(c.line_type, '') = 'landline'), c.block_rank nulls last, c.created_at limit 1;
  select coalesce(jsonb_agg(jsonb_build_object('who', z.who, 'body', z.body, 'at', z.at) order by z.at), '[]'::jsonb) into thread from (
    select y.* from (
      select 'us' as who, mm.body, coalesce(mm.sent_at, mm.created_at) as at from public.messages mm
       where mm.lead_id = p_lead_id and mm.channel = 'sms' and mm.direction = 'out' and coalesce(mm.status, '') not in ('failed', 'undelivered')
      union all
      select 'them', i.body, i.received_at from public.twilio_inbound i where i.lead_id = p_lead_id) y
     order by y.at desc limit 8) z;
  -- the caller's other sellers still waiting, newest first
  select count(*), (array_agg(w.lead_id order by w.warm_at desc))[1] into n_more, nxt from public.warm_sellers(p_now) w
   where w.lead_id <> p_lead_id and (w.caller = me or (public.is_owner() and w.caller = public.card_caller(p_lead_id)))
     and not public.call_now_dialed(w.lead_id, greatest(w.warm_at, p_now - interval '20 hours'));
  res := jsonb_build_object('lead_id', l.id, 'owner_name', l.owner_name, 'address', l.property_address, 'municipality', l.municipality,
    'reasons', to_jsonb(coalesce(l.reasons_to_sell, '{}'::text[])), 'estate', public.card_is_estate(l.id),
    'caller', public.card_caller(l.id)::text,
    'said', case when web_at is not null and (d.at is null or web_at >= d.at) then web_said else d.body end,
    'said_at', case when web_at is not null and (d.at is null or web_at >= d.at) then web_at else d.at end,
    'booked_at', booked, 'missed_at', missed, 'web_at', web_at,
    'phone10', ph.phone10, 'contact_id', ph.id, 'phone_name', ph.person_name,
    'dialed', public.call_now_dialed(l.id, since),
    'thread', thread, 'call_facts', coalesce(l.call_facts, '{}'::jsonb) - 'lane', 'talked', public.card_first_call_done(l.id), 'more', coalesce(n_more, 0), 'next_lead', nxt);
  return res;
end $function$;

-- call_now_list: the website forms
CREATE OR REPLACE FUNCTION public.call_now_list(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with booked as (
    select b.lead_id, b.caller, b.booked_at from public.booked_calls_due(p_now) b
     where (public.is_owner() or b.caller = public.wpie_person())
       and not public.call_now_dialed(b.lead_id, b.booked_at - interval '30 minutes')),
  -- 0364: sellers who filled the website form and have not been called
  web as (
    select x.lead_id, x.caller, x.sent_at, x.said from public.web_leads_due(p_now) x
     where (public.is_owner() or x.caller = public.wpie_person())
       and not exists (select 1 from booked b where b.lead_id = x.lead_id)),
  rows as (
    select 0 as grp, b.booked_at as ord_at, 0 as dialed_first,
           jsonb_build_object('lead_id', b.lead_id, 'caller', b.caller::text, 'owner_name', l.owner_name,
             'address', l.property_address, 'municipality', l.municipality, 'said', null, 'said_at', null,
             'dials', 0, 'last_dial', null, 'estate', public.card_is_estate(l.id), 'booked_at', b.booked_at) as j
      from booked b join public.leads l on l.id = b.lead_id
    union all
    select 1, w.warm_at, (w.dials > 0)::int,
           jsonb_build_object('lead_id', w.lead_id, 'caller', w.caller::text, 'owner_name', l.owner_name,
             'address', l.property_address, 'municipality', l.municipality, 'said', w.words, 'said_at', w.warm_at,
             'dials', w.dials, 'last_dial', w.last_dial, 'estate', public.card_is_estate(l.id), 'booked_at', null)
      from public.warm_sellers(p_now) w join public.leads l on l.id = w.lead_id
     where (public.is_owner() or w.caller = public.wpie_person())
       and not public.call_now_dialed(w.lead_id, greatest(w.warm_at, p_now - interval '20 hours'))
       and not exists (select 1 from booked b where b.lead_id = w.lead_id)
       and not exists (select 1 from web x where x.lead_id = w.lead_id)
    union all
    select 1, x.sent_at, 0,
           jsonb_build_object('lead_id', x.lead_id, 'caller', x.caller::text, 'owner_name', l.owner_name,
             'address', l.property_address, 'municipality', l.municipality, 'said', x.said, 'said_at', x.sent_at,
             'dials', 0, 'last_dial', null, 'estate', public.card_is_estate(l.id), 'booked_at', null, 'web', true)
      from web x join public.leads l on l.id = x.lead_id)
  select coalesce(jsonb_agg(r.j order by r.grp, r.dialed_first, case when r.grp = 0 then r.ord_at end, case when r.grp = 1 then r.ord_at end desc), '[]'::jsonb) from rows r
$function$;
