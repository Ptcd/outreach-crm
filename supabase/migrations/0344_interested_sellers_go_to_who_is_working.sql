-- 0344: an interested seller's card goes to whoever is working, and that caller is the one dinged.
--
-- Colin 2026-11-30. The ding (0342) went to the card's own caller, and on its first afternoon that was Tyler, who was
-- not on, for a seller writing "Selling it moving to North Carolina". Asked whether such a card should go to the
-- caller who is working: "Well we have to move cards to whoever is working, duh".
--
-- Who is working (call_now_who), for a seller who wrote back interested and has not been dialed since:
--   1. the card's own caller, when their app is open right now (softphone_seen in the last three minutes);
--   2. else the other caller, when theirs is;
--   3. else whoever has the phone that day (call_cover: Thalia on a weekday, Tyler on a weekend, the other when one is off).
-- A caller marked off today is never picked. When that is someone else, the card moves to them (card_move, the same
-- move as Colin's own), its reply call goes to the top of their list, and the dings start with them. A card moves
-- once for each reply: if the new caller does not dial either, Colin gets the "Not called" line and it stays put.
-- This also carries the sellers who were already waiting. The 24-hour move (warm_rescue, 0327) stays off: this
-- replaces it.

alter table public.call_now_dings drop constraint if exists call_now_dings_kind_check;
alter table public.call_now_dings add constraint call_now_dings_kind_check check (kind in ('ding', 'waiting', 'gave_up', 'test', 'moved'));
create unique index if not exists call_now_dings_moved on public.call_now_dings (lead_id, warm_at) where kind = 'moved';

create or replace function public.call_now_who(p_caller public.team_person, p_now timestamptz default now())
returns public.team_person language sql stable security definer set search_path to 'public' as $$
  with d as (select (p_now at time zone 'America/Chicago')::date as day),
  o as (select case p_caller::text when 'thalia' then 'adil' when 'adil' then 'thalia' end::public.team_person as who),
  up as (select s.person::text as person from public.softphone_seen s where s.last_at > p_now - interval '3 minutes')
  select case
    when p_caller::text not in ('thalia', 'adil') then p_caller
    when not public.caller_is_off(p_caller, d.day) and exists (select 1 from up where up.person = p_caller::text) then p_caller
    when not public.caller_is_off(o.who, d.day) and exists (select 1 from up where up.person = o.who::text) then o.who
    when public.call_cover(p_now) in ('thalia', 'adil') then public.call_cover(p_now)::public.team_person
    else p_caller end
  from d, o
$$;
revoke all on function public.call_now_who(public.team_person, timestamptz) from public, anon, authenticated;
grant execute on function public.call_now_who(public.team_person, timestamptz) to service_role;

create or replace function public.call_now_claim(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  c      public.campaign_control;
  out    jsonb := '[]'::jsonb;
  today  date := (p_now at time zone 'America/Chicago')::date;
  gaps   integer[]; total integer; k integer; last_at timestamptz; aid uuid; r record; t record; p text; n_wait integer;
  m      public.team_members; mc public.team_members; who public.team_person; was public.team_person;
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
