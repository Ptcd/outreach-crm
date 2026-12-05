-- 0355: a call we owe dings until it is dialed: a booked call, and a call nobody picked up.
--
-- Colin 2026-12-04: "Why did thalia not get incessantly pinged at 330 and first thing in the morning about that missed
-- call". The records for that day:
--   * 407 N Stone Street, Augusta, booked for 3:30 PM. Thalia was dinged at 3:20, 3:30, 3:36 and 3:47 and dialed at
--     3:54. The gaps were the interested-reply ones (5, 10, then 30 minutes), so the fifth would have come at 4:17.
--   * 21 Falling Creek Drive, Janesville. The owner rang at 8:34 AM; Thalia's app was shut. A missed call sends one
--     alert, once (0139), and nothing after it; this caller's number was on no card until an agent added it at 9:15,
--     so there was no call-back task either. Nobody called her all day.
--
-- Now:
--   1. campaign_control.call_now_gaps_owed (every 2 minutes, 15 in all) is the series for a call we owe. A booked
--      call uses it from the booked minute; the interested-reply series keeps call_now_gaps.
--   2. A missed call dings the same way (why = 'missed'): missed_calls_due() is every call in the last
--      missed_call_hours (48) that nobody picked up and nobody has dialed back, on a card, or from a number that was
--      on no card when it rang and is on exactly one live card now. Not a do-not-contact card, a blocked or bad
--      number, a test card, or a card that is Colin's. The card first goes to whoever is working (call_now_who), as
--      for a reply. The first ding goes at once; the rest go only while the caller can act.
--   3. "Can act" (caller_can_act) is the caller's own hours OR their app open right now. Before, the dings after the
--      second waited for the hours table, which says Thalia starts at 3:30 PM; she has been in the app from 9 AM.
--      The interested-reply series uses it too.
--   4. All dings gone and no dial: Colin's "Not called" line comes 10 minutes after the last one for a call we owe
--      (30 for a reply).
--   5. The Call now screen knows a missed call: it says when they rang and dials the number they rang from.
-- Switch: campaign_control.missed_call_dings. Nothing here texts or calls a seller.

alter table public.campaign_control
  add column if not exists call_now_gaps_owed integer[] not null default '{2,2,2,2,2,2,2,2,2,2,2,2,2,2}',
  add column if not exists missed_call_dings boolean not null default true,
  add column if not exists missed_call_hours integer not null default 48;

alter table public.call_now_dings drop constraint if exists call_now_dings_why_check;
alter table public.call_now_dings add constraint call_now_dings_why_check check (why = any (array['reply', 'booked', 'missed']));

-- The caller can act on a ding right now: inside their own hours, or their app is open.
create or replace function public.caller_can_act(p_person public.team_person, p_now timestamptz default now())
returns boolean language sql stable security definer set search_path to 'public' as $fn$
  select public.caller_hours_now(p_person, p_now)
      or exists (select 1 from public.softphone_seen s where s.person = p_person and s.last_at > p_now - interval '3 minutes')
$fn$;
revoke all on function public.caller_can_act(public.team_person, timestamptz) from public, anon;
grant execute on function public.caller_can_act(public.team_person, timestamptz) to authenticated, service_role;

-- Every call nobody picked up that nobody has dialed back: one row a card, from its earliest such call.
create or replace function public.missed_calls_due(p_now timestamptz default now())
returns table (lead_id uuid, caller public.team_person, missed_at timestamptz, phone10 text)
language sql stable security definer set search_path to 'public' as $fn$
  with w as (select make_interval(hours => greatest(coalesce((select c.missed_call_hours from public.campaign_control c where c.id = 1), 48), 1)) as back),
  raw as (
    select coalesce(i.lead_id, k.lead_id) as lead_id, i.created_at as at, i.from10
      from public.inbound_calls i cross join w
      left join lateral (
        -- a number that was on no card when it rang: the one live card that holds it now
        select (array_agg(distinct c.lead_id))[1] as lead_id, count(distinct c.lead_id) as n
          from public.contacts c join public.leads l on l.id = c.lead_id
         where i.lead_id is null and c.kind = 'phone' and c.value_normalized = i.from10 and coalesce(c.status::text, 'ok') = 'ok'
           and not public.card_is_closed(l.stage)) k on true
     where i.status = 'missed' and i.created_at > p_now - w.back and i.created_at <= p_now
       and coalesce(i.from10, '') ~ '^[0-9]{10}$'
       and (i.lead_id is not null or k.n = 1)
  ),
  ok as (
    select raw.* from raw join public.leads l on l.id = raw.lead_id
     where l.stage::text <> 'dnc' and coalesce(l.owner_name, '') not ilike 'TEST%'
       and public.is_caller_person(public.card_caller(l.id))
       and not exists (select 1 from public.suppressed_phones s where s.phone10 = raw.from10)
       and not exists (select 1 from public.contacts c where c.lead_id = raw.lead_id and c.kind = 'phone' and c.value_normalized = raw.from10
                          and (coalesce(c.status::text, 'ok') = 'bad' or coalesce(c.suppressed, false) or coalesce(c.dnc_app, false)))
       and not public.call_now_dialed(raw.lead_id, raw.at)
       and not exists (select 1 from public.inbound_calls a where a.from10 = raw.from10 and a.status = 'answered' and a.created_at > raw.at)
  )
  select ok.lead_id, public.card_caller(ok.lead_id), min(ok.at), (array_agg(ok.from10 order by ok.at desc))[1] from ok group by ok.lead_id
$fn$;
revoke all on function public.missed_calls_due(timestamptz) from public, anon, authenticated;
grant execute on function public.missed_calls_due(timestamptz) to service_role;

-- the dings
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

-- the Call now screen
CREATE OR REPLACE FUNCTION public.call_now_card(p_lead_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare l public.leads; d record; ph record; me public.team_person := public.wpie_person(); res jsonb; thread jsonb; nxt uuid; n_more integer;
        booked timestamptz; since timestamptz; missed timestamptz; missed_phone text;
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
  -- "already dialed" counts from their reply, or from half an hour before the booked time once that is here
  since := coalesce(d.at, p_now - interval '20 hours');
  if missed is not null then since := greatest(since, missed); end if;
  if booked is not null and booked - interval '30 minutes' <= p_now then since := greatest(since, booked - interval '30 minutes'); end if;
  -- the number: the one they wrote from when the card still holds it as usable, else the card's best
  select c.id, c.value_normalized as phone10, c.person_name into ph from public.contacts c
   where c.lead_id = p_lead_id and c.kind = 'phone' and coalesce(c.status, 'ok') = 'ok' and not coalesce(c.suppressed, false)
   order by (c.value_normalized = coalesce(missed_phone, d.phone10)) desc, (coalesce(c.line_type, '') = 'landline'), c.block_rank nulls last, c.created_at limit 1;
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
    'caller', public.card_caller(l.id)::text, 'said', d.body, 'said_at', d.at, 'booked_at', booked, 'missed_at', missed,
    'phone10', ph.phone10, 'contact_id', ph.id, 'phone_name', ph.person_name,
    'dialed', public.call_now_dialed(l.id, since),
    'thread', thread, 'call_facts', coalesce(l.call_facts, '{}'::jsonb) - 'lane', 'talked', public.card_first_call_done(l.id), 'more', coalesce(n_more, 0), 'next_lead', nxt);
  return res;
end $function$;
