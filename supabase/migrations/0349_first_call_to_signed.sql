-- 0349: from the first call to the signed offer, with no step left to memory.
--
-- Colin 2026-12-02: "We need to e2e build the logic of thalia and Tyler having the initial convo, scheduling the
-- followup with the offer, them getting the data from grok and separately call lists with info from grok, and then
-- them getting pinged to do their followup calls at the times it's supposed to happen and giving the offers and then
-- having the ability to send the email to sign if the people agree".
--
-- What was there: the first-call script and its booked call back (belt call_booked), Grok's comp, prices and story
-- (asked only by a text "yes" or the card's button), the Deal sheet's number, the booked-call ding (0347), Send offer.
-- What was missing between them:
--   1. Booking the call back on a first call asked Grok for nothing. The number depended on someone pressing the
--      card's button. Now the booking itself asks: a comp nobody texts (trigger caller_asked, so it is Grok's) and the
--      story and script, both wanted at once, with what the seller said on the first call handed to Grok.
--   2. Nothing said a booked call was coming up with no number (1340 Meadow Lark Ln, 3:00 PM that day: "You have no
--      number for this house"). Two hours before, Colin and the card's caller are each told once.
--   3. The Call now screen for a booked call had neither the number nor what the seller said the first time. The
--      screen now gets the first call's answers (the page adds the Deal sheet, Grok's story and Send offer).
--   4. Grok's notes were on the card page and not where a list is dialed. The page change is in the app; here the
--      morning lists ask for a story on each caller's first cards, so the list starts with Grok's notes on it.

alter table public.campaign_control
  add column if not exists booked_call_work      boolean not null default true,
  add column if not exists booked_call_ready_min integer not null default 120,
  add column if not exists power_list_briefs     integer not null default 10;
comment on column public.campaign_control.booked_call_work is 'a booked call back asks Grok for the comp, the prices and the story (0349)';
comment on column public.campaign_control.booked_call_ready_min is 'minutes before a booked call back at which Colin and the caller are told it has no number yet';
comment on column public.campaign_control.power_list_briefs is 'each morning, how many of the first cards on a caller''s list get a story and script asked of Grok (0 = none)';

alter table public.call_now_dings drop constraint if exists call_now_dings_kind_check;
alter table public.call_now_dings add constraint call_now_dings_kind_check check (kind in ('ding', 'waiting', 'gave_up', 'test', 'moved', 'no_number'));
create unique index if not exists call_now_dings_no_number on public.call_now_dings (lead_id, warm_at, person) where kind = 'no_number';

-- What a caller tapped and typed on a call, in plain words, for an agent to read (the page has its own labels).
create or replace function public.call_facts_plain(p_lead_id uuid)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_object_agg(e.key, x.line) filter (where x.line <> ''), '{}'::jsonb)
    from public.leads l, jsonb_each(coalesce(l.call_facts, '{}'::jsonb)) e,
         lateral (select btrim(concat_ws('; ',
                    nullif((select string_agg(replace(c, '_', ' '), ', ') from jsonb_array_elements_text(case when jsonb_typeof(e.value->'value'->'choices') = 'array' then e.value->'value'->'choices' else '[]'::jsonb end) c), ''),
                    nullif(btrim(coalesce(e.value->'value'->>'text', '')), ''),
                    nullif(btrim(coalesce(e.value->'value'->>'number', '')), ''))) as line) x
   where l.id = p_lead_id and e.key not in ('lane', 'next_step')
$$;
revoke all on function public.call_facts_plain(uuid) from public, anon;
grant execute on function public.call_facts_plain(uuid) to authenticated, service_role;

-- Someone has talked this card through on the phone: the script holds an answer.
create or replace function public.card_first_call_done(p_lead_id uuid)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select public.call_facts_plain(p_lead_id) <> '{}'::jsonb
$$;
revoke all on function public.card_first_call_done(uuid) from public, anon;
grant execute on function public.card_first_call_done(uuid) to authenticated, service_role;

-- 1. A call back booked for a time asks Grok for what the caller needs on it.
create or replace function public.booked_call_asks_grok()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare c public.campaign_control; o public.text_offers; at_ text; due timestamptz; why text; told timestamptz;
begin
  begin
    select * into c from public.campaign_control where id = 1;
    if not coalesce(c.booked_call_work, true) then return null; end if;
    if coalesce(new.named_event, 'call') <> 'call' or new.named_date is null or new.named_date < now() then return null; end if;
    if public.card_is_closed(new.stage) or new.stage::text = 'under_contract' then return null; end if;
    if public.card_caller(new.id)::text not in ('thalia', 'adil') then return null; end if;      -- Colin's own calls are his
    at_ := btrim(to_char(new.named_date at time zone 'America/Chicago', 'Dy Mon FMDD, FMHH12:MI AM'));
    due := least(now() + interval '30 minutes', greatest(new.named_date - interval '30 minutes', now() + interval '5 minutes'));
    -- a value from the last 30 days stands; otherwise a comp is opened that is never texted to the seller
    select * into o from public.text_offers t where t.lead_id = new.id
       and (t.status = 'open' or (t.arv is not null and t.valued_at > now() - interval '30 days'))
     order by (t.status = 'open') desc, t.opened_at desc limit 1;
    if not found then
      perform public.agent_offer_open(new.id, 'caller_asked', 'A call back is booked for ' || at_ || ' Central. The caller says the number on that call.', null, 'card');
    elsif o.status = 'open' and o.arv is null and (o.comp_due_at is null or o.comp_due_at > due) then
      update public.text_offers set comp_due_at = due where id = o.id;
    end if;
    -- the story and the script: written afresh when the caller has learned something since the last one
    why := 'a call back is booked for ' || at_ || ': the caller gives the number on it';
    select max((e.value->>'at')::timestamptz) into told from jsonb_each(coalesce(new.call_facts, '{}'::jsonb)) e where e.key not in ('lane', 'next_step');
    if exists (select 1 from public.call_briefs b where b.lead_id = new.id and b.status = 'ready' and told is not null and b.written_at < told) then
      update public.call_briefs set status = 'wanted', wanted_at = now(), wanted_by = 'system', wanted_why = why, due_at = due + interval '20 minutes',
             claimed_by = null, claimed_at = null, updated_at = now() where lead_id = new.id;
    else
      perform public.call_brief_want(new.id, 'system', why, due + interval '20 minutes');
    end if;
  exception when others then
    null;                                          -- a booking is never lost to this
  end;
  return null;
end $$;
drop trigger if exists booked_call_asks_grok on public.leads;
create trigger booked_call_asks_grok after update of belt, named_date on public.leads
  for each row when (new.belt = 'call_booked' and (old.belt is distinct from new.belt or old.named_date is distinct from new.named_date))
  execute function public.booked_call_asks_grok();

-- 2. A booked call back that has no number two hours before: Colin and the caller are each told, once a booking.
create or replace function public.booked_number_claim(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare c public.campaign_control; r record; w jsonb; has boolean; out jsonb := '[]'::jsonb; aid uuid; p text; reason text; m public.team_members;
begin
  select * into c from public.campaign_control where id = 1;
  if not coalesce(c.booked_call_dings, true) or public.in_quiet_hours(p_now) then return out; end if;
  for r in
    select l.id as lead_id, public.card_caller(l.id) as caller, l.named_date as booked_at, l.owner_name, l.property_address, l.municipality
      from public.leads l
     where l.belt = 'call_booked' and coalesce(l.named_event, 'call') = 'call' and l.named_date > p_now
       and l.named_date <= p_now + make_interval(mins => greatest(coalesce(c.booked_call_ready_min, 120), 0))
       and l.parked_at is null and not public.lead_is_dnc(l.id)
       and public.card_caller(l.id)::text in ('thalia', 'adil')
       and public.card_first_call_done(l.id)            -- a first conversation gives no number, so none is owed yet
       and not exists (select 1 from public.call_now_dings d where d.lead_id = l.id and d.kind = 'no_number' and d.warm_at = l.named_date)
     order by l.named_date
  loop
    w := public.deal_sheet_work(r.lead_id, p_now);
    has := w is not null and (nullif(w->>'number', '') is not null
           or exists (select 1 from jsonb_array_elements(case when jsonb_typeof(w->'by_condition') = 'array' then w->'by_condition' else '[]'::jsonb end) e where nullif(e->>'number', '') is not null));
    if has then continue; end if;
    reason := coalesce(nullif(w->'verdict'->>'next', ''), nullif(w->>'why', ''), 'There is no value on the card yet.');
    foreach p in array array['colin', r.caller::text] loop
      select * into m from public.team_members tm where tm.person::text = p limit 1;
      aid := null;
      insert into public.call_now_dings (kind, why, lead_id, person, card_caller, warm_at, n, of, said, at)
      values ('no_number', 'booked', r.lead_id, p::public.team_person, r.caller, r.booked_at, 1, 1, left(reason, 300), p_now)
      on conflict do nothing returning id into aid;
      if aid is null then continue; end if;
      out := out || jsonb_build_object('id', aid, 'kind', 'no_number', 'why', 'booked', 'lead_id', r.lead_id, 'person', p,
        'email', nullif(btrim(m.alert_email), ''), 'owner_name', r.owner_name, 'address', r.property_address, 'municipality', r.municipality,
        'said', reason, 'warm_at', r.booked_at, 'booked_at', r.booked_at, 'estate', public.card_is_estate(r.lead_id),
        'card_caller', r.caller::text, 'card_caller_name', (select coalesce(tm.display_name, initcap(tm.person::text)) from public.team_members tm where tm.person = r.caller limit 1));
    end loop;
  end loop;
  return out;
end $$;
revoke all on function public.booked_number_claim(timestamptz) from public, anon, authenticated;
grant execute on function public.booked_number_claim(timestamptz) to service_role;

-- 4. Each morning the first cards on a caller's list get a story and a script asked of Grok.
create or replace function public.power_list_briefs_want(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare c public.campaign_control; n integer := 0; r record; top integer;
begin
  select * into c from public.campaign_control where id = 1;
  top := least(greatest(coalesce(c.power_list_briefs, 10), 0), 40);
  if top = 0 then return jsonb_build_object('ok', true, 'asked', 0, 'off', true); end if;
  for r in
    select x.lead_id from (
      select t.lead_id, t.owner, row_number() over (partition by t.owner order by t.due_at, t.created_at) as place
        from public.tasks t join public.leads l on l.id = t.lead_id
       where t.done_at is null and t.source = 'power_hour' and t.owner::text in ('thalia', 'adil')
         and t.due_at < p_now + interval '18 hours' and not public.card_is_closed(l.stage)) x
     where x.place <= top
       and not exists (select 1 from public.call_briefs b where b.lead_id = x.lead_id and (b.status = 'wanted' or b.written_at > p_now - interval '14 days'))
  loop
    perform public.call_brief_want(r.lead_id, 'system', 'on the caller''s list today: the story and what to open with', p_now + interval '6 hours');
    n := n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'asked', n);
end $$;
revoke all on function public.power_list_briefs_want(timestamptz) from public, anon, authenticated;
grant execute on function public.power_list_briefs_want(timestamptz) to service_role;
do $do$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'wpie-power-list-briefs';
    -- after the lists are ranked (wpie-power-lists runs at :35 of the same hours); asking twice asks nothing new
    perform cron.schedule('wpie-power-list-briefs', '50 10,11,12 * * *', 'select public.power_list_briefs_want()');
  end if;
end
$do$;

-- What Grok is told about a booked call back.
update public.live_work_packet set body = body || E'\n\n' ||
  'A CALL BACK IS BOOKED (0349). A card in live_work with call_booked_at is one where the caller has already talked to the seller '
  || 'and told them "I will call you back at that time with a number". first_call holds what the seller said on that call (why they are selling, the walk through the house, '
  || 'when they need it done, who decides, their number, what is owed). Do the comp and the prices by the shape of the inside as on any card, '
  || 'then read first_call and the recording (call_recordings) and put the one number the caller should say on the sheet with deal_price, '
  || 'using the shape of the inside the seller described. Then the story and the script (call_brief_set): the story as the seller told it, said back to them, '
  || 'the fix we offer, and the number last. All of it before call_booked_at: a caller with no number at that time has nothing to say. '
  || 'If the sheet says Colin prices this one, say so on the desk at once with the comp, do not wait for the time.'
 where id = 1 and body not like '%A CALL BACK IS BOOKED (0349)%';

-- Grok's live work: a booked call back carries its time and what the seller said on the first call (0349)
create or replace function public.agent_live_work(p_now timestamp with time zone DEFAULT now(), p_who text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $$
declare cards jsonb; n integer; n_late integer; body text; n_held integer := 0; grok_on boolean := false;
        is_muse boolean := lower(coalesce(p_who, '')) like 'muse%';
begin
  -- 0297 (Colin 2026-11-22: "Go"): the comp, the prices and the story on a yes are Grok's first. Muse took a median of
  -- ten hours to value a yes while answering texts inside five minutes. Muse sees such a card only when Grok has not
  -- been at the door for ten minutes, or the card has waited twenty.
  select exists (select 1 from public.agent_calls c join public.agent_keys k on k.id = c.key_id
                  where lower(k.name) like 'grok%' and k.revoked_at is null and c.at > p_now - interval '10 minutes') into grok_on;
  with y as (
    select o.lead_id, o.opened_at, o.trigger_text, public.text_offer_view(o, p_now) as v
      from public.text_offers o where o.status = 'open' and o.trigger in ('yes_to_selling', 'caller_asked', 'asked_number')
  ), w as (
    select l.id as lead_id, l.owner_name, l.property_address, l.municipality, l.county,
           coalesce(y.opened_at, b.wanted_at) as since, y.trigger_text,
           case when (y.v->>'who' = 'muse' and y.v->>'step' in ('comp', 'call_prices'))
                  or (y.v->>'who' = 'grok' and not is_muse) then y.v end as step,   -- 0345: a number waiting for Grok's approval
           coalesce(b.status = 'wanted', false) as brief_wanted, b.due_at as brief_due,
           case when b.claimed_at > p_now - interval '45 minutes' then b.claimed_by end as claimed_by,
           public.card_asked_for_grok(l.id) as asked
      from public.leads l
      left join y on y.lead_id = l.id
      left join public.call_briefs b on b.lead_id = l.id
     where not public.card_is_closed(l.stage) and l.stage::text <> 'under_contract'
  ), t as (
    select w.*, (w.step is not null and coalesce((w.step->>'late')::boolean, false)) or (w.brief_wanted and w.brief_due < p_now) as late,
           (is_muse and grok_on and coalesce(w.since, p_now) > p_now - interval '20 minutes') as held
      from w where (w.step is not null or w.brief_wanted)
       -- 0283: a card a caller asked for from its button is Grok's alone (Colin 2026-11-22)
       and not (w.asked and lower(coalesce(p_who, '')) like 'muse%')
  )
  select coalesce(jsonb_agg(jsonb_build_object('lead_id', t.lead_id, 'owner_name', t.owner_name, 'address', t.property_address, 'city', t.municipality,
           'county', t.county, 'caller', public.room_name(public.card_caller(t.lead_id)::text), 'said_yes_at', t.since,
           'call_booked_at', (select case when lb.belt in ('call_booked', 'call_missed') and coalesce(lb.named_event, 'call') = 'call' and lb.named_date > p_now - interval '6 hours' then lb.named_date end from public.leads lb where lb.id = t.lead_id),
           'first_call', public.call_facts_plain(t.lead_id), 'their_words', left(t.trigger_text, 300), 'late', t.late, 'claimed_by', t.claimed_by,
           'todo', (case when t.step is null then '[]'::jsonb
                         else jsonb_build_array(jsonb_build_object('what', t.step->>'step', 'due_at', t.step->>'due_at', 'late', (t.step->>'late')::boolean, 'do', t.step->>'say')) end)
                || (case when t.step->>'step' = 'comp'
                         then jsonb_build_array(jsonb_build_object('what', 'call_prices', 'do', 'Right after the comp: the street look and your prices (packet, part 2).')) else '[]'::jsonb end)
                || (case when not t.brief_wanted then '[]'::jsonb
                         else jsonb_build_array(jsonb_build_object('what', 'brief', 'due_at', t.brief_due, 'late', coalesce(t.brief_due < p_now, false),
                                'do', 'The story, what is owed, the unknowns and the script: call_briefs_wanted has this card''s records, then call_brief_set.')) end))
           order by t.since desc nulls last), '[]'::jsonb), count(*), count(*) filter (where t.late), (select count(*) from t h where h.held)
    into cards, n, n_late, n_held
    from (select * from t where not held order by since desc nulls last limit 15) t;
  if n = 0 then
    return jsonb_build_object('live', 0, 'with_grok', n_held, 'say', 'Nothing live: no card is waiting on you. Carry on with this run.'
      || case when n_held > 0 then ' (' || n_held::text || ' with Grok first: the comp and the prices on a yes are Grok''s; a card comes to you if Grok is away ten minutes or it has waited twenty.)' else '' end);
  end if;
  select p.body into body from public.live_work_packet p where p.id = 1;
  return jsonb_build_object('live', n, 'late', n_late, 'with_grok', n_held,
    'say', n::text || case when n = 1 then ' card is' else ' cards are' end || ' waiting on you'
           || case when n_late > 0 then ' (' || n_late::text || ' late)' else '' end
           || ': a seller said yes, a caller asked for comps from the card, or a number for a text is waiting for approval (offer_approve). A caller cannot give a number until you are done. '
           || 'Call live_work, read the packet, and work the cards before anything else in this run, the newest first.',
    'packet', body, 'cards', cards);
end $$;

-- 3. The Call now screen: what the caller tapped and typed on the first call (0349)
create or replace function public.call_now_card(p_lead_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $$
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
    'thread', thread, 'call_facts', coalesce(l.call_facts, '{}'::jsonb) - 'lane', 'talked', public.card_first_call_done(l.id), 'more', coalesce(n_more, 0), 'next_lead', nxt);
  return res;
end $$;
