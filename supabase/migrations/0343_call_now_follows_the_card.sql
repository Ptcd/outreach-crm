-- 0343: a card that moves to the other caller dings its new caller from the start.
--
-- Colin 2026-11-30, minutes after 0342 went on: "it should hopefully ping thalia to call meadow lark". It had dinged
-- Tyler twice (the card was his, and he was not on that day); the card was moved to Thalia at Colin's word, and her
-- first ding would have been the third of the series, held for her hours. The series is now counted per caller: the
-- card's caller today gets ding one at once, whoever was dinged before. Nothing else changes.

drop index if exists public.call_now_dings_series;
create unique index if not exists call_now_dings_series on public.call_now_dings (lead_id, warm_at, person, n) where kind = 'ding';

create or replace function public.call_now_claim(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  c      public.campaign_control;
  out    jsonb := '[]'::jsonb;
  today  date := (p_now at time zone 'America/Chicago')::date;
  gaps   integer[]; total integer; k integer; last_at timestamptz; aid uuid; r record; t record; p text; n_wait integer;
  m      public.team_members; mc public.team_members;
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
    if public.caller_is_off(r.caller, today) then continue; end if;
    if public.call_now_dialed(r.lead_id, r.warm_at) then continue; end if;          -- they did it: nothing more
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
      'said', r.words, 'warm_at', r.warm_at, 'estate', public.card_is_estate(r.lead_id));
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
