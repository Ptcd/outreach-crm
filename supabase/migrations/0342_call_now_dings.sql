-- 0342: a seller who writes back interested dings their caller until the caller dials.
--
-- Colin 2026-11-30, on 47 sellers who wrote back interested in two weeks and 3 reached by phone: "it's telling Tyler
-- and Thalia to make sure to call those people right away ... a notification that dings and then dings again every
-- like 5 minutes or something until they do it", then "it should ring or something and then have everything right
-- there in 1 touch that they will need to do to get it".
--
-- What this adds (the reply agent runs call_now_claim every minute and sends what it returns):
--   * the moment a reply is read as interested, the card's caller gets a ding with the seller's words; tapping it
--     opens the Call now screen (/call-now/<card>), which dials;
--   * it dings again after 5 minutes, then 10, then every 30 (campaign_control.call_now_gaps), six in all;
--   * it stops the moment the caller dials that card (a dial in progress counts), or the seller is no longer waiting
--     (reached, said no, parked, booked: whatever takes a card out of warm_sellers);
--   * the first two dings go at any hour outside quiet hours; the later ones only inside the caller's own hours
--     (caller_call_hours), and none on a day they are off: a ding nobody can act on gets the alerts switched off, and
--     the same alerts are what ring for a seller's call;
--   * when all six ran out with no dial, Colin gets one line naming the seller and the caller. The card stays theirs;
--   * sellers who were already waiting when this shipped (or whose series never started) are one line a day at the
--     start of the caller's hours: "N sellers who wrote back are waiting for your call", which opens the same screen.
-- Nothing here texts, calls or changes a card. Switch: campaign_control.call_now_dings.

alter table public.campaign_control
  add column if not exists call_now_dings          boolean not null default true,
  add column if not exists call_now_gaps           integer[] not null default '{5,10,30,30,30}',
  add column if not exists call_now_anytime        integer not null default 2,
  add column if not exists call_now_backlog_hours  integer not null default 24;
comment on column public.campaign_control.call_now_gaps is 'minutes between one ding and the next for a seller who wrote back interested; one more ding than gaps';
comment on column public.campaign_control.call_now_anytime is 'how many of the first dings go outside the caller''s own hours (never in quiet hours)';

create table if not exists public.call_now_dings (
  id          uuid primary key default gen_random_uuid(),
  kind        text not null check (kind in ('ding', 'waiting', 'gave_up', 'test')),
  lead_id     uuid references public.leads (id) on delete cascade,
  person      public.team_person not null,          -- who was told
  card_caller public.team_person,
  warm_at     timestamptz,                          -- the reply this series is about
  n           integer not null default 1,
  of          integer,
  said        text,
  day         date,                                 -- 'waiting': the Central day it was sent for
  at          timestamptz not null default now(),
  sent_at     timestamptz,
  pushed      integer,
  emailed     boolean,
  note        text
);
create unique index if not exists call_now_dings_series on public.call_now_dings (lead_id, warm_at, n) where kind = 'ding';
create unique index if not exists call_now_dings_gave_up on public.call_now_dings (lead_id, warm_at) where kind = 'gave_up';
create unique index if not exists call_now_dings_waiting on public.call_now_dings (person, day) where kind = 'waiting';
create index if not exists call_now_dings_at on public.call_now_dings (at desc);
alter table public.call_now_dings enable row level security;
grant select on public.call_now_dings to authenticated, service_role;
drop policy if exists call_now_dings_owner_read on public.call_now_dings;
create policy call_now_dings_owner_read on public.call_now_dings for select to authenticated using (public.is_owner());

-- Is this caller inside their own calling hours right now (caller_call_hours, Central)? No row: 8 AM to 9 PM.
create or replace function public.caller_hours_now(p_person public.team_person, p_now timestamptz default now())
returns boolean language sql stable security definer set search_path to 'public' as $$
  select coalesce(
    (select extract(isodow from (p_now at time zone 'America/Chicago'))::int = any (h.days)
            and (p_now at time zone 'America/Chicago')::time >= h.t_from and (p_now at time zone 'America/Chicago')::time < h.t_to
       from public.caller_call_hours h where h.person = p_person),
    (p_now at time zone 'America/Chicago')::time >= time '08:00' and (p_now at time zone 'America/Chicago')::time < time '21:00')
$$;

-- Has anyone dialed this card since then? A logged call, or a dial that is in progress or not logged yet.
create or replace function public.call_now_dialed(p_lead uuid, p_since timestamptz)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.messages m where m.lead_id = p_lead and m.channel = 'call' and m.sent_at > p_since
                    and coalesce(m.status, '') not like 'inbound%' and coalesce(m.status, '') <> 'call_notes')
      or exists (select 1 from public.leads l where l.id = p_lead and l.human_takeover_at > p_since)
$$;
revoke all on function public.call_now_dialed(uuid, timestamptz) from public, anon, authenticated;
grant execute on function public.call_now_dialed(uuid, timestamptz) to service_role;

-- What is due this minute. Each row handed out is written to the ledger first, so nothing is sent twice.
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
    select count(*), max(d.at) into k, last_at from public.call_now_dings d
     where d.kind = 'ding' and d.lead_id = r.lead_id and d.warm_at = r.warm_at;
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
       and not exists (select 1 from public.call_now_dings d where d.kind = 'ding' and d.lead_id = w.lead_id and d.at > p_now - interval '3 hours');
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

create or replace function public.call_now_sent(p_id uuid, p_pushed integer, p_emailed boolean, p_note text)
returns void language sql security definer set search_path to 'public' as $$
  update public.call_now_dings set sent_at = coalesce(sent_at, now()), pushed = p_pushed, emailed = p_emailed,
         note = nullif(btrim(coalesce(p_note, '')), '') where id = p_id
$$;
revoke all on function public.call_now_sent(uuid, integer, boolean, text) from public, anon, authenticated;
grant execute on function public.call_now_sent(uuid, integer, boolean, text) to service_role;

-- The desk's test: one ding to a person about a card, sent by the next minute's run the way a real one is.
create or replace function public.call_now_test(p_person text, p_lead uuid, p_said text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare aid uuid;
begin
  if p_person not in ('thalia', 'adil', 'colin') then return jsonb_build_object('ok', false, 'reason', 'who?'); end if;
  if not exists (select 1 from public.leads l where l.id = p_lead) then return jsonb_build_object('ok', false, 'reason', 'no such card'); end if;
  insert into public.call_now_dings (kind, lead_id, person, n, of, said)
  values ('test', p_lead, p_person::public.team_person, 1, 1, coalesce(nullif(btrim(p_said), ''), 'This is a test of the call-now alert. Tap it to see the call screen.'))
  returning id into aid;
  return jsonb_build_object('ok', true, 'id', aid);
end $$;
revoke all on function public.call_now_test(text, uuid, text) from public, anon, authenticated;
grant execute on function public.call_now_test(text, uuid, text) to service_role;

-- The Call now screen for one card: who, where, what they wrote, the number to dial, the last texts. The card's own
-- caller and the owners only (card_guard); nothing here changes anything.
create or replace function public.call_now_card(p_lead_id uuid, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare l public.leads; d record; ph record; me public.team_person := public.wpie_person(); res jsonb; thread jsonb; nxt uuid; n_more integer;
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
    'caller', public.card_caller(l.id)::text, 'said', d.body, 'said_at', d.at,
    'phone10', ph.phone10, 'contact_id', ph.id, 'phone_name', ph.person_name,
    'dialed', public.call_now_dialed(l.id, coalesce(d.at, p_now - interval '20 hours')),
    'thread', thread, 'more', coalesce(n_more, 0), 'next_lead', nxt);
  return res;
end $$;
grant execute on function public.call_now_card(uuid, timestamptz) to authenticated, service_role;

-- The caller's sellers who wrote back and are still waiting for a call, the ones never dialed first.
create or replace function public.call_now_list(p_now timestamptz default now())
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(jsonb_build_object('lead_id', w.lead_id, 'caller', w.caller::text, 'owner_name', l.owner_name,
           'address', l.property_address, 'municipality', l.municipality, 'said', w.words, 'said_at', w.warm_at,
           'dials', w.dials, 'last_dial', w.last_dial, 'estate', public.card_is_estate(l.id))
           order by (w.dials > 0), w.warm_at desc), '[]'::jsonb)
    from public.warm_sellers(p_now) w join public.leads l on l.id = w.lead_id
   where (public.is_owner() or w.caller = public.wpie_person())
     and not public.call_now_dialed(w.lead_id, greatest(w.warm_at, p_now - interval '20 hours'))
$$;
grant execute on function public.call_now_list(timestamptz) to authenticated, service_role;
