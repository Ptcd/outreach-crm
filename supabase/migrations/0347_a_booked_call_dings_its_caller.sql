-- 0347: a booked call dings its caller until they dial.
--
-- Colin 2026-12-02. The call script that went on the cards that day gives no number on the first call: it ends "I'll
-- call you back tomorrow at {time} with a real number". In the five weeks before, none of the 6 booked call backs that
-- came due was dialed within two days, and nothing alerted a caller for one the way an interested reply does (0342).
-- Asked whether a booked call should ding the caller until they dial, like an interested reply: "Yeah".
--
-- A booked call is a card on the belt call_booked (call_missed once the time has passed) whose named_date is the time
-- the seller was given. For each one whose caller is Thalia or Tyler:
--   * ten minutes before (campaign_control.booked_call_lead_min) the card's caller gets a heads-up, with the email;
--   * at the booked minute they get the Call now ding, the one that opens the screen and dials; then again after 5
--     minutes, 10, and every 30 (call_now_gaps), six in all, the same hours rule as a reply's series;
--   * it stops on a dial (from half an hour before the booked time on), or when the card is no longer booked for that
--     time (re-booked, moved off the belt, do-not-contact, parked);
--   * the heads-up and the booked minute go to the card's own caller. From five minutes after (booked_call_move_min),
--     or at once when that caller is off that day, the card goes to whoever is working (call_now_who, 0344), once for
--     each booking, and the dings start with them;
--   * all six gone with no dial: Colin gets one line. A booking already a day old when this would start gets none.
-- A card with a booked call due is left out of the interested-reply series, so one seller never dings twice.
-- Colin's own booked calls are his (0243) and are not touched. Switch: campaign_control.booked_call_dings.
-- Nothing here texts or calls a seller.

alter table public.campaign_control
  add column if not exists booked_call_dings     boolean not null default true,
  add column if not exists booked_call_lead_min  integer not null default 10,
  add column if not exists booked_call_move_min  integer not null default 5;
comment on column public.campaign_control.booked_call_lead_min is 'minutes before a booked call that its caller gets the heads-up (0: none)';
comment on column public.campaign_control.booked_call_move_min is 'minutes after the booked time, with no dial, before the card goes to whoever is working';

alter table public.call_now_dings add column if not exists why text not null default 'reply';
alter table public.call_now_dings drop constraint if exists call_now_dings_why_check;
alter table public.call_now_dings add constraint call_now_dings_why_check check (why in ('reply', 'booked'));
comment on column public.call_now_dings.why is 'reply: a seller wrote back interested (warm_at is their reply). booked: a booked call (warm_at is the booked time; n = 0 is the heads-up before it)';

-- The booked calls whose time is here (or inside the heads-up), newest booking of each card, for a caller's card.
create or replace function public.booked_calls_due(p_now timestamptz default now())
returns table (lead_id uuid, caller public.team_person, booked_at timestamptz)
language sql stable security definer set search_path to 'public' as $$
  select l.id, public.card_caller(l.id), l.named_date
    from public.leads l, public.campaign_control c
   where c.id = 1
     and l.belt in ('call_booked', 'call_missed') and coalesce(l.named_event, 'call') = 'call' and l.named_date is not null
     and l.named_date <= p_now + make_interval(mins => greatest(coalesce(c.booked_call_lead_min, 10), 0))
     and l.named_date > p_now - make_interval(hours => greatest(coalesce(c.call_now_backlog_hours, 24), 1))
     and l.parked_at is null and not public.lead_is_dnc(l.id)
     and public.card_caller(l.id)::text in ('thalia', 'adil')
$$;
revoke all on function public.booked_calls_due(timestamptz) from public, anon, authenticated;
grant execute on function public.booked_calls_due(timestamptz) to service_role;

create or replace function public.call_now_claim(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  c      public.campaign_control;
  out    jsonb := '[]'::jsonb;
  today  date := (p_now at time zone 'America/Chicago')::date;
  gaps   integer[]; total integer; k integer; last_at timestamptz; aid uuid; r record; t record; p text; n_wait integer;
  m      public.team_members; mc public.team_members; who public.team_person; was public.team_person;
  heads  boolean; lead_min integer; move_min integer;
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

  for r in
    select w.lead_id, w.caller, w.warm_at, w.words, l.owner_name, l.property_address, l.municipality
      from public.warm_sellers(p_now) w join public.leads l on l.id = w.lead_id
     order by w.warm_at
  loop
    if public.call_now_dialed(r.lead_id, r.warm_at) then continue; end if;          -- they did it: nothing more
    -- 0347: a card with a booked call due is dinged for the booking (below), not twice
    if coalesce(c.booked_call_dings, true) and exists (select 1 from public.booked_calls_due(p_now) b where b.lead_id = r.lead_id) then continue; end if;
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
      if k >= greatest(coalesce(c.call_now_anytime, 2), 1) and not public.caller_hours_now(r.caller, p_now) then continue; end if;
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
        if last_at <= p_now - interval '30 minutes' then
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
        if k >= greatest(coalesce(c.call_now_anytime, 2), 1) and not public.caller_hours_now(r.caller, p_now) then continue; end if;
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
end $$;
revoke all on function public.call_now_claim(timestamptz) from public, anon, authenticated;
grant execute on function public.call_now_claim(timestamptz) to service_role;

-- The Call now screen for one card, now with the booked time when a call is booked (0347).
create or replace function public.call_now_card(p_lead_id uuid, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare l public.leads; d record; ph record; me public.team_person := public.wpie_person(); res jsonb; thread jsonb; nxt uuid; n_more integer;
        booked timestamptz; since timestamptz;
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
  -- "already dialed" counts from their reply, or from half an hour before the booked time once that is here
  since := coalesce(d.at, p_now - interval '20 hours');
  if booked is not null and booked - interval '30 minutes' <= p_now then since := greatest(since, booked - interval '30 minutes'); end if;
  -- the number: the one they wrote from when the card still holds it as usable, else the card's best
  select c.id, c.value_normalized as phone10, c.person_name into ph from public.contacts c
   where c.lead_id = p_lead_id and c.kind = 'phone' and coalesce(c.status, 'ok') = 'ok' and not coalesce(c.suppressed, false)
   order by (c.value_normalized = d.phone10) desc, (coalesce(c.line_type, '') = 'landline'), c.block_rank nulls last, c.created_at limit 1;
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
    'caller', public.card_caller(l.id)::text, 'said', d.body, 'said_at', d.at, 'booked_at', booked,
    'phone10', ph.phone10, 'contact_id', ph.id, 'phone_name', ph.person_name,
    'dialed', public.call_now_dialed(l.id, since),
    'thread', thread, 'more', coalesce(n_more, 0), 'next_lead', nxt);
  return res;
end $$;
grant execute on function public.call_now_card(uuid, timestamptz) to authenticated, service_role;

-- The caller's list: the booked calls whose time is here first, then the sellers who wrote back, never dialed first.
create or replace function public.call_now_list(p_now timestamptz default now())
returns jsonb language sql stable security definer set search_path to 'public' as $$
  with booked as (
    select b.lead_id, b.caller, b.booked_at from public.booked_calls_due(p_now) b
     where (public.is_owner() or b.caller = public.wpie_person())
       and not public.call_now_dialed(b.lead_id, b.booked_at - interval '30 minutes')),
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
       and not exists (select 1 from booked b where b.lead_id = w.lead_id))
  select coalesce(jsonb_agg(r.j order by r.grp, r.dialed_first, case when r.grp = 0 then r.ord_at end, case when r.grp = 1 then r.ord_at end desc), '[]'::jsonb) from rows r
$$;
grant execute on function public.call_now_list(timestamptz) to authenticated, service_role;
