-- 0352: someone who says they are not the owner is one wrong number, never a no on the card.
--
-- Colin 2026-12-03, after a man on a recycled number rang from a hidden number to say we keep calling him: "Yes check
-- them and fix the logic". His text ("Carlos no longer has this number, and no I do not own any properties.") had
-- closed Carlos Rangel's card, 1633 Holmes Ave, Racine, with eight other numbers never tried. The count since Oct 15:
-- 34 cards closed that way. The word rules did not know these texts ("My name isn't Ellyn", "This is not Todd", "Nope
-- don't know them", "Never was"), so Claude read them, said interest no and identity not confirmed, and the trigger
-- below closed the card on the no alone.
--
-- The rule itself is in the laptop's wpie/reply/rules.py (_WRONG_PERSON_RE, exported to the functions): those texts are
-- now intent wrong_number, which marks that one phone bad and leaves the card open. A plain "No" or "No I'm not" still
-- closes the card: that may be the owner of record saying they no longer own it. Here:
--   1. belt_on_reply_facts never closes a card on a draft read as a wrong number.
--   2. reply_record_decision: the wrong number is marked bad on every card that lists it under the same person.
--   3. text_pool: a card left open in opener_sent by a wrong-number reply gets its next number, like a card in data_fix.
-- The cards already closed were put back by the desk the same day (laptop data/campaign/wrong_person_reopen_2026-12-03.csv).

CREATE OR REPLACE FUNCTION public.belt_on_reply_facts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if new.lead_id is null or new.kind = 'belt' or new.is_test or new.facts is null or new.facts is not distinct from old.facts then return new; end if;
  -- Claude read a plain no, or that they don't own it, in a text the rules could not place ("Good", "I just put
  -- $1.3 million into it"): the card is dead and its draft leaves Needs you (Colin 2026-10-24). Not for a question,
  -- not when Claude also saw a number, a later or a callback.
  -- 0352: a text read as a wrong number is one number, never a no on the card
  if (new.facts->>'interest' = 'no' or new.facts->>'still_owns' = 'false') and new.kind = 'candidate'
     and coalesce(new.intent, '') <> 'wrong_number' and coalesce(new.outcome, '') <> 'wrong_number'
     and position('?' in coalesce(new.inbound_body, '')) = 0 and coalesce(new.facts->>'price_expectation', '') = ''
     and coalesce(new.facts->>'callback_slot', '') = '' and coalesce(new.facts->>'other_property', '') = '' then
    perform public.belt_event(new.lead_id, 'inbound_text', jsonb_build_object('key', 'facts_no:' || new.id::text, 'intent', new.intent,
      'kind', new.kind, 'outcome', 'not_interested', 'said', left(coalesce(new.inbound_body, ''), 300), 'at', new.inbound_at,
      'facts', new.facts), 'reply agent', now());
    update public.reply_drafts set status = 'superseded', updated_at = now(),
           note = coalesce(note, '') || ' | closed: ' || case when new.facts->>'still_owns' = 'false' then 'does not own it' else 'not interested' end
     where id = new.id and status = 'awaiting_approval';
    return new;
  end if;
  if coalesce((new.facts->>'nurture')::boolean, false) or nullif(new.facts->>'callback_slot', '') is not null then
    perform public.belt_event(new.lead_id, 'inbound_text', jsonb_build_object('key', 'facts:' || new.id::text, 'intent', new.intent, 'kind', new.kind,
      'outcome', new.outcome, 'said', left(coalesce(new.inbound_body, ''), 300), 'at', new.inbound_at, 'facts', new.facts,
      'callback_slot', new.facts->>'callback_slot'), 'reply agent', now());
  end if;
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.reply_record_decision(p_sid text, p_intent text, p_kind text, p_removal boolean, p_outcome text, p_body text, p_draft_source text, p_note text, p_rules_version text, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  t public.twilio_inbound;
  c public.campaign_control;
  st text;
  did uuid;
  owner_phones text[];
  oid bigint;
  who text;
  removal boolean := p_removal;
begin
  select * into t from public.twilio_inbound where sid = p_sid;
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown_inbound'); end if;
  select * into c from public.campaign_control where id = 1;
  update public.reply_drafts set status = 'superseded', updated_at = p_now
   where phone10 = t.from10 and status in ('awaiting_approval', 'would_send', 'queued') and inbound_at < t.received_at;

  who := public.caller_texting(t.lead_id);
  if who is not null then
    -- a caller has texted this card: the AI is off it for good (Colin 2026-11-07). Nothing is queued or sent by the
    -- reply agent; a suggested line is kept for the caller to see. A STOP is still law; a 'hostile' read is not.
    if removal and p_intent <> 'opt_out' then removal := false; end if;
  end if;
  st := case
    when who is not null then case when p_kind = 'candidate' or coalesce(btrim(p_body), '') <> '' then 'awaiting_approval' else 'no_reply' end
    -- the sender agent answers (agent_runs_texting): read, recorded, nothing queued and nothing for the team to approve
    when c.agent_runs_texting then 'no_reply'
    when p_body is null or btrim(p_body) = '' then case when p_kind = 'candidate' then 'awaiting_approval' else 'no_reply' end
    when p_kind = 'candidate' then 'awaiting_approval'
    when c.routine_enabled then 'queued'
    else 'would_send' end;
  insert into public.reply_drafts (inbound_sid, phone10, our_number, lead_id, inbound_body, inbound_at, intent, kind, outcome,
                                   note, body, draft_source, status, send_after, rules_version, created_at, updated_at)
  values (t.sid, t.from10, t.to_number, t.lead_id, t.body, t.received_at, p_intent, p_kind, p_outcome, p_note,
          nullif(btrim(coalesce(p_body, '')), ''), p_draft_source, st,
          case when st = 'queued' then public.auto_reply_at(p_now) else null end,
          p_rules_version, p_now, p_now)
  on conflict (inbound_sid) do nothing
  returning id into did;
  if did is null then return jsonb_build_object('ok', false, 'reason', 'already_decided'); end if;

  oid := (select l.wpie_owner_id from public.leads l where l.id = t.lead_id);
  if removal and p_outcome = 'wrong_number' then
    -- not the owner, asked to stop: this phone only; the card stays open for the owner's other numbers
    perform public.block_wrong_person_phone(t.lead_id, t.from10, 'reply_agent');
    update public.leads set stage = 'data_fix' where id = t.lead_id and stage in ('postcard_mailed', 'opener_queued', 'opener_sent', 'reply_received')
         and not public.card_has_live_phone(t.lead_id);   -- 0312: other numbers left to try
  elsif removal then
    select coalesce(array_agg(distinct ct.value_normalized), '{}') into owner_phones
      from public.contacts ct join public.leads l on l.id = ct.lead_id
     where ct.kind = 'phone' and ct.value_normalized is not null and (ct.value_normalized = t.from10 or l.wpie_owner_id = oid);
    owner_phones := array_append(owner_phones, t.from10);
    insert into public.suppressed_phones (phone10, reason, source)
      select distinct p, case when p = t.from10 then 'removal_reply' else 'removal_reply_other_phone' end, 'reply_agent'
        from unnest(owner_phones) p where p ~ '^[0-9]{10}$'
    on conflict (phone10) do nothing;
    update public.contacts set suppressed = true where value_normalized = any(owner_phones);
    update public.leads set stage = 'dnc' where id = t.lead_id;
  elsif p_outcome = 'wrong_number' then
    update public.contacts set status = 'bad', note = coalesce(note || '; ', '') || 'wrong number (reply agent)'
     where value_normalized = t.from10 and lead_id = t.lead_id;
    -- 0352: the same number listed under the same person on another card is not theirs there either
    update public.contacts o set status = 'bad', note = concat_ws('; ', o.note, 'wrong number (said so on another card)')
     where o.kind = 'phone' and o.value_normalized = t.from10 and o.lead_id <> t.lead_id and o.status is distinct from 'bad'
       and exists (select 1 from public.contacts s where s.lead_id = t.lead_id and s.kind = 'phone' and s.value_normalized = t.from10
                    and nullif(btrim(s.person_name), '') is not null and lower(btrim(s.person_name)) = lower(btrim(o.person_name)));
    update public.leads set stage = 'data_fix' where id = t.lead_id and stage in ('postcard_mailed', 'opener_queued', 'opener_sent', 'reply_received')
         and not public.card_has_live_phone(t.lead_id);   -- 0312: other numbers left to try
  elsif who is not null and p_removal and not removal then
    null;   -- the caller decides what a hostile text means
  elsif p_outcome = 'not_interested' then
    update public.leads set stage = 'dead', dead_reason = coalesce(nullif(p_note, ''), 'not interested')
     where id = t.lead_id and stage in ('postcard_mailed', 'opener_queued', 'opener_sent', 'reply_received', 'ai_qualifying');
  else
    update public.leads set stage = case when p_kind = 'candidate' then 'reply_received'::public.lead_stage else 'ai_qualifying'::public.lead_stage end
     where id = t.lead_id and stage in ('postcard_mailed', 'opener_queued', 'opener_sent');
  end if;
  update public.leads set last_inbound_at = greatest(coalesce(last_inbound_at, t.received_at), t.received_at) where id = t.lead_id;
  return jsonb_build_object('ok', true, 'id', did, 'status', st);
end $function$;

CREATE OR REPLACE FUNCTION public.text_pool(p_now timestamp with time zone DEFAULT now())
 RETURNS TABLE(lead_id uuid, kind text, step integer, phone text, tier text, need_why text, due_day date, block text, ord bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with d as (select (p_now at time zone 'America/Chicago')::date as day),
  -- 0272: threads that speak in the name of a caller who is off today
  off_name as (select n.lead_id from d, public.text_name_off(d.day) n),
  firsts as (
    select l.id, l.stacked_at, l.created_at, ph.phone,
           coalesce(f.tier, m.tier) as tier, coalesce(f.equity, e.equity_grade) as equity, sd.sale_date,
           coalesce(sd.sale_date >= d.day + 14, false) as sale_ahead,
           coalesce(f.need_why, m.family_list) as need_why,
           coalesce(case when ph.phone is null and exists (select 1 from public.contacts c2 where c2.lead_id = l.id and c2.kind = 'phone' and c2.status = 'ok'
                                                              and public.phone_is_shared(c2.value_normalized)) then 'phone_shared'
                         when ph.phone is null then 'no_textable_phone' end,
                    public.card_hold_block(l.id, p_now), public.card_record_block(l.id, d.day),
                    -- 0257: the owner said STOP on another number of theirs; the send check refuses every card of theirs
                    case when public.owner_opted_out(l.wpie_owner_id) then 'owner_opted_out' end,
                    (select 'name_off_today' from off_name o where o.lead_id = l.id limit 1)) as block
      from d, public.leads l
      left join public.text_fitness f on f.wpie_owner_id = l.wpie_owner_id and l.wpie_owner_id > 0
      left join public.lead_motivation m on m.lead_id = l.id
      left join public.equity_inputs e on e.lead_id = l.id
      left join public.card_sale_dates sd on sd.lead_id = l.id
      left join lateral (
        select c.value_normalized as phone from public.contacts c
         where c.lead_id = l.id and c.kind = 'phone' and c.status = 'ok' and not c.dnc_app and not c.suppressed and not c.dnc_vendor
           and c.dnc_scrub <> 'dnc' and public.agent_phone_ok(c.value_normalized, c.line_type)
           and not exists (select 1 from public.suppressed_phones s where s.phone10 = c.value_normalized)
           and not exists (select 1 from public.twilio_inbound ti where ti.from10 = c.value_normalized)
           and public.phone_person_block(c.value_normalized) is null
           and not public.phone_is_shared(c.value_normalized)   -- 0257: the send check refuses it (phone_shared)
         -- 0301: among the numbers a card has, one whose block belongs to a wireless carrier goes first
         order by (lower(coalesce(c.line_type, '')) in ('mobile', 'wireless', 'cell', 'cellular')) desc, coalesce(c.block_rank, 1), c.created_at, c.value_normalized
         limit 1) ph on true
     where l.stage in ('opener_queued', 'postcard_mailed')
       and not exists (select 1 from public.planned_openers po where po.lead_id = l.id and po.step = 1
                        and po.send_status in ('planned', 'would_send', 'sending', 'sent', 'delivered'))
       and not exists (select 1 from public.messages mm where mm.lead_id = l.id and mm.direction = 'out' and mm.channel = 'sms')),
  first_text as (
    -- the latest first text that was not a bounce: the phone this thread runs on
    select distinct on (m.lead_id) m.lead_id, right(regexp_replace(m.to_number, '\D', '', 'g'), 10) as phone, m.sent_at as first_at
      from public.messages m join public.leads l on l.id = m.lead_id
     where l.stage = 'opener_sent' and m.direction = 'out' and m.channel = 'sms' and m.is_opener
       and m.provider_sid is not null and coalesce(m.status, '') not in ('undelivered', 'failed')
     order by m.lead_id, m.sent_at desc),
  thread as (
    select f.lead_id, f.phone, f.first_at, count(m.*)::int as n, max(m.sent_at) as last_at
      from first_text f join public.messages m on m.lead_id = f.lead_id and m.direction = 'out' and m.channel = 'sms'
       and m.provider_sid is not null and right(regexp_replace(m.to_number, '\D', '', 'g'), 10) = f.phone and m.sent_at >= f.first_at
     group by 1, 2, 3),
  due as (
    select t.lead_id, t.phone, t.n + 1 as step, t.last_at,
           (t.first_at at time zone 'America/Chicago')::date + (case t.n + 1 when 2 then 2 when 3 then 9 when 4 then 16 else 23 end) as raw_day
      from thread t where t.n between 1 and 4),
  follow as (
    select x.lead_id as id, x.step, x.phone, x.due_day, fm.tier, fm.need_why,
           coalesce(public.card_hold_block(x.lead_id, p_now), public.card_record_block(x.lead_id, d.day),
                    public.followup_send_block(x.lead_id, x.phone, x.step),   -- 0257
                    (select 'name_off_today' from off_name o where o.lead_id = x.lead_id limit 1)) as block
      from d, (select u.*, case when extract(isodow from u.raw_day) = 7 and coalesce((select cc.no_sundays from public.campaign_control cc where cc.id = 1), true) then u.raw_day + 1 else u.raw_day end as due_day from due u) x
      join public.leads l on l.id = x.lead_id
      left join lateral (select coalesce(f.tier, m.tier) as tier, coalesce(f.need_why, m.family_list) as need_why
                           from (select 1) one
                           left join public.text_fitness f on f.wpie_owner_id = l.wpie_owner_id and l.wpie_owner_id > 0
                           left join public.lead_motivation m on m.lead_id = l.id) fm on true
     where x.due_day <= d.day and x.last_at < p_now - interval '1 day'
       -- they wrote back, from any phone on the card (or a phone that belongs to it)
       and not exists (select 1 from public.twilio_inbound ti where ti.lead_id = l.id
                         or ti.from10 in (select c.value_normalized from public.contacts c where c.lead_id = l.id and c.kind = 'phone'))
       and not exists (select 1 from public.messages m where m.lead_id = l.id and m.direction = 'in' and m.channel = 'sms')
       -- a call that REACHED them ends the texting; a dial nobody answered does not
       and not exists (select 1 from public.messages m where m.lead_id = l.id and m.channel = 'call'
                         and coalesce(m.status, '') not in ('no_answer', 'voicemail', 'inbound_missed', 'missed', 'busy', 'failed', 'canceled', 'blocked', 'wrong_number', 'call_notes', 'inbound_call_notes'))
       and not exists (select 1 from public.suppressed_phones s where s.phone10 = x.phone)
       and exists (select 1 from public.contacts c where c.lead_id = l.id and c.kind = 'phone' and c.value_normalized = x.phone and c.status = 'ok'
                    and not c.dnc_app and not c.suppressed and not c.dnc_vendor and c.dnc_scrub <> 'dnc')
       and public.phone_person_block(x.phone) is null
       and not exists (select 1 from public.planned_openers po where po.lead_id = l.id and po.send_status in ('planned', 'would_send', 'sending'))),
  -- the owner's next number: the texted number was someone else's (0079), or every first text to the card bounced
  -- on a dead number and nobody was reached (0225), and another usable mobile is on the card
  next_numbers as (
    select l.id, ph.value_normalized as phone, l.updated_at, coalesce(f.tier, m.tier) as tier, coalesce(f.need_why, m.family_list) as need_why,
           coalesce(public.card_hold_block(l.id, p_now), public.card_record_block(l.id, d.day),
                    (select 'name_off_today' from off_name o where o.lead_id = l.id limit 1)) as block
      from d, public.leads l
      left join public.text_fitness f on f.wpie_owner_id = l.wpie_owner_id and l.wpie_owner_id > 0
      left join public.lead_motivation m on m.lead_id = l.id
      cross join lateral (
        select c.value_normalized from public.contacts c
         where c.lead_id = l.id and c.kind = 'phone' and c.status = 'ok' and not c.dnc_app and not c.suppressed and not c.dnc_vendor
           and c.dnc_scrub <> 'dnc' and public.agent_phone_ok(c.value_normalized, c.line_type)
           and public.phone_person_block(c.value_normalized) is null
           and public.next_phone_problem(l.id, c.value_normalized) is null
           and not public.phone_is_shared(c.value_normalized)   -- 0257
         order by coalesce(c.block_rank, 1), c.created_at, c.value_normalized limit 1) ph      -- 0301
     where (l.stage = 'data_fix'
            -- 0352: a wrong-number reply left the card open with numbers to try, and no number still good has had a text
            or (l.stage = 'opener_sent' and l.belt is null
                and exists (select 1 from public.reply_drafts rd where rd.lead_id = l.id and rd.outcome = 'wrong_number')
                and not exists (select 1 from public.planned_openers g join public.contacts gc on gc.lead_id = g.lead_id and gc.kind = 'phone' and gc.value_normalized = g.phone
                                 where g.lead_id = l.id and g.send_status in ('sending', 'sent', 'delivered', 'uncertain') and gc.status = 'ok'))
            or (l.stage = 'opener_sent'
                and exists (select 1 from public.planned_openers b where b.lead_id = l.id and b.step = 1 and b.send_status in ('undelivered', 'failed'))
                and not exists (select 1 from public.planned_openers g where g.lead_id = l.id and g.send_status in ('sending', 'sent', 'delivered', 'uncertain'))))
       and not exists (select 1 from public.planned_openers po where po.lead_id = l.id and po.send_status in ('planned', 'would_send', 'sending')))
  select f.id, 'first', 1, f.phone, f.tier, f.need_why, null::date, f.block,
         -- a sale ahead is the first text of the day, soonest sale first (0233)
         row_number() over (order by (f.block is null) desc, f.sale_ahead desc, case when f.sale_ahead then f.sale_date end nulls last,
                                     case f.tier when 'A' then 1 when 'B' then 2 when 'C' then 3 when 'D' then 4 else 5 end,
                                     f.sale_date nulls last, (coalesce(f.equity, '') in ('clear', 'likely')) desc,
                                     f.stacked_at desc nulls last, f.created_at desc, f.id)
    from firsts f
  union all
  select w.id, 'followup', w.step, w.phone, w.tier, w.need_why, w.due_day, w.block,
         row_number() over (order by (w.block is null) desc, w.step, w.due_day, w.id)
    from follow w
  union all
  select n.id, 'next_number', 1, n.phone, n.tier, n.need_why, null::date, n.block,
         row_number() over (order by (n.block is null) desc,
                                     case n.tier when 'A' then 1 when 'B' then 2 when 'C' then 3 when 'D' then 4 else 5 end, n.updated_at, n.id)
    from next_numbers n
$function$;
