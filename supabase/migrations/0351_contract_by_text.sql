-- 0351: the contract by text. Colin 2026-12-02, shown that a seller who says yes to a texted number then waits for
-- someone to press Send offer on the card and for an email address we usually do not have: "ok" to this: a seller
-- says yes to a texted number, he gets one tap on his phone, and the signing link goes to them by text on the same
-- thread. His tap stays, because sending the contract binds the company.
--
--   * A yes (offer_update {response: accepted}) is step written_offer for Colin at once. The step signing_details
--     (Muse asks who signs and for an email) is gone: no email is needed.
--   * text_offer_contract_to(offer): who the contract would go to (the phone they are texting from, the name on the
--     card) and what stops it. The Approve screen shows it on the yes.
--   * contract_text_check(card, phone): the checks a text has to pass (not do-not-contact, a phone on the card that
--     has texted us and has not opted out, not quiet hours) and the number of ours the thread is on.
--   * contract_texted(...): the record. The message on the card holds the text with the link's token cut out: the
--     link itself is still kept nowhere, only its fingerprint.
--   * record_delivery: the carrier's delivered / undelivered for that text goes on the message and the contract.
--
-- Who may send is unchanged (quickGate): Colin at any price, a caller only at the agreed number, an agent never.
-- The sending itself is in the contract function (quick_send with via = 'text').

alter table public.contract_signers add column if not exists texted_at timestamptz, add column if not exists texted_to text;

create or replace function public.contract_text_check(p_lead_id uuid, p_phone text, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare
  l    public.leads;
  p    text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  ours text;
begin
  select * into l from public.leads where id = p_lead_id;
  if not found then return jsonb_build_object('ok', false, 'reason', 'No such card.'); end if;
  if public.lead_is_dnc(p_lead_id) then return jsonb_build_object('ok', false, 'reason', 'This card is Do Not Contact. Nothing is texted.'); end if;
  if p !~ '^[2-9][0-9]{9}$' then return jsonb_build_object('ok', false, 'reason', 'There is no phone to text the offer to.'); end if;
  if exists (select 1 from public.suppressed_phones s where s.phone10 = p) then
    return jsonb_build_object('ok', false, 'reason', 'This phone opted out of texts. Email the offer from the card instead.');
  end if;
  if not exists (select 1 from public.contacts c where c.lead_id = p_lead_id and c.kind = 'phone'
                  and right(regexp_replace(coalesce(c.value_normalized, c.value), '\D', '', 'g'), 10) = p
                  and not coalesce(c.dnc_app, false) and c.status is distinct from 'bad') then
    return jsonb_build_object('ok', false, 'reason', 'That phone is not a usable number on this card.');
  end if;
  -- the same thread: this phone has written to us about this card
  if not exists (select 1 from public.twilio_inbound t where t.lead_id = p_lead_id and t.from10 = p and not t.is_opt_out) then
    return jsonb_build_object('ok', false, 'reason', 'That phone has never texted us about this house, so there is no thread to send it on. Email the offer from the card.');
  end if;
  if public.in_quiet_hours(p_now) then
    return jsonb_build_object('ok', false, 'reason', 'Texts stop for the night. Tap again after '
      || btrim(to_char(public.quiet_hours_end(p_now) at time zone 'America/Chicago', 'FMHH12:MI AM')) || ' Central.');
  end if;
  select case when m.direction = 'out' then m.from_number else m.to_number end into ours
    from public.messages m
   where m.lead_id = p_lead_id and m.channel = 'sms'
     and right(regexp_replace(coalesce(case when m.direction = 'out' then m.to_number else m.from_number end, ''), '\D', '', 'g'), 10) = p
   order by m.sent_at desc nulls last limit 1;
  if ours is null then
    select t.to_number into ours from public.twilio_inbound t where t.lead_id = p_lead_id and t.from10 = p order by t.received_at desc limit 1;
  end if;
  if ours is null then return jsonb_build_object('ok', false, 'reason', 'Could not tell which of our numbers this thread is on. Email the offer from the card.'); end if;
  return jsonb_build_object('ok', true, 'to10', p, 'from', ours, 'voice', public.card_voice(p_lead_id));
end $$;
revoke all on function public.contract_text_check(uuid, text, timestamptz) from public, anon, authenticated;
grant execute on function public.contract_text_check(uuid, text, timestamptz) to service_role;

create or replace function public.text_offer_contract_to(o public.text_offers, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare
  p   text;
  nm  text;
  chk jsonb;
  warn text[] := '{}';
begin
  select t.from10 into p from public.twilio_inbound t where t.lead_id = o.lead_id and not t.is_opt_out order by t.received_at desc limit 1;
  if p is null then p := nullif(right(regexp_replace(coalesce(o.phone, ''), '\D', '', 'g'), 10), ''); end if;
  nm := nullif(btrim(o.signers), '');
  if nm is null then
    select nullif(btrim(c.person_name), '') into nm from public.contacts c
     where c.lead_id = o.lead_id and c.kind = 'phone' and right(regexp_replace(coalesce(c.value_normalized, c.value), '\D', '', 'g'), 10) = p
     order by (c.person_name is not null) desc limit 1;
  end if;
  chk := public.contract_text_check(o.lead_id, p, p_now);
  if public.card_is_estate(o.lead_id) then
    warn := warn || 'This is an estate: make sure the person texting is the one who may sign (the personal representative).'::text;
  end if;
  if coalesce(o.signers, '') ~* '(\s+and\s+|&|,|/)' then
    warn := warn || 'More than one person may be on the title. This sends one link to one phone: for two signers, send it from the card.'::text;
  end if;
  return jsonb_build_object('phone10', p, 'name', nm, 'can_text', coalesce((chk->>'ok')::boolean, false), 'why_not', chk->>'reason',
    'voice', chk->>'voice', 'warn', to_jsonb(warn), 'email', nullif(btrim(o.seller_email), ''),
    'out', (select jsonb_build_object('contract_id', c.id, 'status', c.status, 'sent_at', c.created_at)
              from public.contracts c where c.lead_id = o.lead_id and c.status = 'sent' order by c.created_at desc limit 1));
end $$;
revoke all on function public.text_offer_contract_to(public.text_offers, timestamptz) from public, anon, authenticated;
grant execute on function public.text_offer_contract_to(public.text_offers, timestamptz) to service_role;

-- The record of a signing link sent by text. p_body arrives with the token already cut out; it is cut again here so
-- the link can never be kept by mistake.
create or replace function public.contract_texted(p_id uuid, p_signer_id uuid, p_to10 text, p_from text, p_actor text, p_ok boolean default true,
  p_sid text default null, p_error text default null, p_body text default null, p_now timestamptz default now())
returns void language plpgsql security definer set search_path to 'public' as $$
declare
  lid uuid;
  b   text := regexp_replace(coalesce(p_body, ''), '/sign/[A-Za-z0-9_-]{16,}', '/sign/(link not kept)', 'g');
begin
  select lead_id into lid from public.contracts where id = p_id;
  if not found then return; end if;
  insert into public.contract_events (contract_id, signer_id, at, actor, kind, detail)
  values (p_id, p_signer_id, p_now, p_actor, case when p_ok then 'texted' else 'text_failed' end,
          jsonb_strip_nulls(jsonb_build_object('to', p_to10, 'from', p_from, 'sid', p_sid, 'error', left(p_error, 200))));
  if p_ok and p_signer_id is not null then
    update public.contract_signers set texted_at = p_now, texted_to = p_to10 where id = p_signer_id;
  end if;
  if lid is null then return; end if;
  if p_ok then
    insert into public.messages (lead_id, direction, channel, body, from_number, to_number, provider_sid, source_key, status, sent_at, created_by)
    values (lid, 'out', 'sms', b, p_from, '+1' || p_to10, p_sid,
            'contract:' || coalesce(p_signer_id::text, p_id::text) || ':' || floor(extract(epoch from p_now))::text, 'sent', p_now, null)
    on conflict (source_key) do nothing;
  else
    insert into public.messages (lead_id, direction, channel, body, sent_at, status)
    values (lid, 'out', 'note', format('The offer text to %s did not go: %s', p_to10, coalesce(left(p_error, 160), 'unknown')), p_now, 'contract');
  end if;
end $$;
revoke all on function public.contract_texted(uuid, uuid, text, text, text, boolean, text, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.contract_texted(uuid, uuid, text, text, text, boolean, text, text, text, timestamptz) to service_role;

-- text_offer_view: as it stands (0345), with the yes going straight to Colin's tap
CREATE OR REPLACE FUNCTION public.text_offer_view(o text_offers, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  r      public.text_offer_rules;
  l      public.leads;
  n      integer := public.text_offer_comp_count(o.comps);
  stop   text;
  sent   timestamptz;
  heard  timestamptz;
  con    record;
  step   text; who text; due timestamptz; gate text; say text;
  grok_on boolean; appr jsonb; cap jsonb; wants text; queued record;
begin
  select * into r from public.text_offer_rules where id = 1;
  grok_on := coalesce(r.grok_ok, false);
  select * into l from public.leads where id = o.lead_id;
  if o.status = 'closed' then
    return jsonb_build_object('step', 'closed', 'who', null, 'due_at', null, 'late', false, 'gate', o.closed_why, 'say', 'Closed: ' || coalesce(o.closed_why, ''));
  end if;
  stop := public.text_offer_record_stop(o.lead_id, (p_now at time zone 'America/Chicago')::date);
  if o.ok_at is not null then
    select min(m.created_at) into sent from public.messages m
     where m.lead_id = o.lead_id and m.direction = 'out' and m.channel = 'sms' and m.created_at >= o.ok_at
       and m.status not in ('failed', 'undelivered') and o.ok_number = any (public.text_amounts(m.body));
    if sent is not null then
      select max(t.received_at) into heard from public.twilio_inbound t
       where t.lead_id = o.lead_id and t.received_at > sent and not t.is_opt_out;
    end if;
  end if;

  if l.stage::text in ('dnc', 'dead') then
    step := 'close'; who := 'muse'; due := p_now; gate := 'the card is ' || case l.stage::text when 'dnc' then 'do-not-contact' else 'dead' end;
    say := 'Close this offer (offer_close): ' || gate || '.';
  elsif l.human_takeover_at is not null and o.accepted_at is null then
    step := 'caller_has_it'; who := 'caller'; gate := 'a caller took the thread';
    say := coalesce(initcap(l.human_takeover_by::text), 'A caller') || ' took this thread: it is theirs until it is handed back. The numbers stay on the card for them.';
  elsif o.accepted_at is not null then
    select c.id, c.status, c.created_at into con from public.contracts c
     where c.lead_id = o.lead_id and c.created_at >= o.accepted_at and c.status <> 'void' order by c.created_at desc limit 1;
    if con.id is not null and con.status = 'signed' then
      step := 'close'; who := 'muse'; due := p_now; say := 'Signed. Close the offer as under_contract.';
    elsif con.id is not null then
      step := 'signing'; who := 'seller'; due := public.text_offer_due(con.created_at, r.nudge_hours);
      say := 'The written offer is out for signature'
             || case when exists (select 1 from public.contract_signers sg where sg.contract_id = con.id and sg.texted_at is not null)
                     then ': the signing link went to them by text on this thread' else '' end
             || '. If it sits a day, one short text asking whether they could open it. Never send a link yourself and never restate the terms: a question about the contract is Colin''s.';
    else
      -- 0351 (Colin 2026-12-02, "ok"): a yes to a texted number goes straight to his one tap, which texts the signing
      -- link on this thread. No email is asked for first; who signs is his to check on the tap.
      step := 'written_offer'; who := 'colin'; due := public.text_offer_due(o.accepted_at, r.colin_hours);
      say := 'The seller said yes to ' || public.text_money(o.accepted_number) || '. Colin sends the written offer with one tap on the Approve screen: the signing link goes to them by text on this thread. MUSE: you send nothing about the contract and you do not ask for an email. If they ask, the paperwork is coming by text shortly. If they say someone else is on the title too, offer_update {signers}.';
    end if;
  elsif stop is not null and o.ok_at is null then
    step := 'stop'; who := 'muse'; due := p_now; gate := stop;
    say := 'No number: ' || stop || '. Close the offer as records and give the card its disposition.';
  elsif o.colin_said = 'pass' then
    step := 'passed'; who := 'muse'; due := public.text_offer_due(o.colin_at, r.send_hours); gate := 'Colin passed';
    say := 'Colin passed' || coalesce(': ' || o.colin_note, '') || '. Answer the seller politely with no number, then close the offer as passed.';
  elsif o.colin_said = 'ask' then
    step := 'answer_colin'; who := 'muse'; due := public.text_offer_due(o.colin_at, r.send_hours); gate := 'Colin asked a question';
    say := 'Colin asks: ' || coalesce(o.colin_note, '') || ' Answer with offer_update {answer}; it goes back to him with the number.';
  elsif o.asked_at is not null and (o.ok_at is null or o.ok_at < o.asked_at) and grok_on and o.ask_kind is distinct from 'grok'
        and (public.text_offer_approver(o, p_now))->>'who' = 'grok' then
    -- 0345: a figure the rule worked out from the seller's words, or their counter, is Grok's to approve
    step := 'approve'; who := 'grok'; due := public.text_offer_due(o.asked_at, r.ask_hours); gate := 'Grok''s approval';
    say := 'GROK: approve the number for the text with offer_approve {offer_id, number, basis}. '
           || case when o.ask_kind = 'counter'
                   then 'They countered ' || public.text_money(o.counter_number) || ' to our ' || public.text_money(o.ok_number) || '; you may go as high as '
                        || public.text_money(least(o.counter_number, coalesce(o.mao, o.number_top))) || '.'
                   else 'The rule''s figure from what the seller said about the house is ' || public.text_money(o.ask_number) || ' (worth '
                        || public.text_money(o.arv) || ' fixed up, repairs ' || public.text_money(o.repairs) || '): that figure or a lower one.' end
           || ' Check the comps and their words first. MUSE: text no figure until it is approved.';
  elsif o.asked_at is not null and (o.ok_at is null or o.ok_at < o.asked_at) then
    step := 'colin'; who := 'colin'; due := public.text_offer_due(o.asked_at, r.colin_hours); gate := 'Colin''s OK';
    say := 'Waiting for Colin''s OK on ' || public.text_money(o.ask_number)
           || case o.ask_kind when 'counter' then ' (their counter)' when 'their_number' then ' (the seller''s own number, under the rule''s offer)'
                              when 'grok' then ' (Grok''s number; this card is his to price)' else '' end
           || '. Text no figure until he has OK''d it.';
  elsif o.ok_at is not null and sent is null and exists (select 1 from public.reply_drafts d where d.lead_id = o.lead_id and d.status = 'queued'
          and o.ok_number = any (public.text_amounts(d.body))) then
    -- 0345: the text with the figure is already written and waiting for its time: nobody sends a second one
    select d.send_after into queued from public.reply_drafts d where d.lead_id = o.lead_id and d.status = 'queued'
       and o.ok_number = any (public.text_amounts(d.body)) order by d.created_at desc limit 1;
    step := 'number_queued'; who := 'desk'; due := queued.send_after; gate := 'the text is already queued';
    say := 'The text with ' || public.text_money(o.ok_number) || ' is already written and queued to go'
           || coalesce(' at ' || to_char(queued.send_after at time zone 'America/Chicago', 'Dy FMHH12:MI AM') || ' Central', '')
           || '. Do not text the number yourself: one number, once.';
  elsif o.ok_at is not null and sent is null then
    step := 'send_number'; who := 'muse'; due := public.text_offer_due(o.ok_at, r.send_hours);
    say := case when o.ok_by = 'grok' then 'Grok approved ' else 'Colin OK''d ' end || public.text_money(o.ok_number) || coalesce(' (' || o.colin_note || ')', '')
           || '. Text it now, as the one number, in plain words. That figure and no other; never "cash" or "as-is".'
           || case when o.number_inside is not null
                   then ' Nobody has seen the inside: say the figure goes by the outside and recent sales nearby and depends on the inside, and ask when they can talk.'
                   else '' end;
  elsif o.ok_at is not null and o.response is null and heard is not null then
    step := 'read_reply'; who := 'muse'; due := public.text_offer_due(heard, r.ask_hours);
    say := 'They answered the number. Record it: offer_update {response: accepted | counter | no, response_words, counter_number}. A counter goes to Colin before you answer it.';
  elsif o.ok_at is not null and o.response is null then
    step := 'wait_reply'; who := 'seller'; due := public.text_offer_due(sent, r.nudge_hours);
    say := case when p_now > sent + make_interval(days => r.silent_days) then 'No answer to the number in ' || r.silent_days::text || ' days: close the offer as silent.'
                else 'The number is with the seller. If a day passes, one short nudge, no new figure.' end;
    if p_now > sent + make_interval(days => r.silent_days) then who := 'muse'; step := 'close'; end if;
  elsif o.response = 'no' then
    step := 'close'; who := 'muse'; due := public.text_offer_due(o.response_at, r.send_hours);
    say := 'They said no to the number. Close the offer as declined and give the card its disposition (a check-back date if they left a door open).';
  elsif (o.trigger in ('yes_to_selling', 'caller_asked') or grok_on) and (o.arv is null or n < r.min_comps) then
    -- 0266: they said yes and a caller is being told to phone them. The comp comes first and in minutes, not after
    -- the condition question: the caller's opening and top number are worked from it.
    step := 'comp'; who := 'muse'; due := coalesce(o.comp_due_at, o.opened_at + make_interval(mins => r.yes_comp_minutes)); gate := 'a comp for the caller';
    say := case when o.arv is not null then 'Only ' || n::text || ' sold comp(s) with a price and a date: ' || r.min_comps::text
                  || ' are needed. Add them now, or close the offer as no_comp_set: the caller is told to give no number.'
                else case when o.trigger in ('yes_to_selling', 'caller_asked') then 'They said YES and a caller is being told to phone them.'
                          else 'They asked what we would pay: the number for the text comes from your comp and your prices.' end || ' Comp it NOW, inside ' || r.yes_comp_minutes::text
                  || ' minutes: sold comps near the house, then offer_update {arv, arv_basis, comps, sqft}. Send sqft with it. The caller has no number until your street look and your prices are on the card too: that is the next step, or send street and call_prices in the same offer_update. Fewer than '
                  || r.min_comps::text || ' sold comps is not a set to offer from: close as no_comp_set and the caller is told to give no number. Ask the condition question by text AFTER the comp is in, not before.' end;
  elsif (o.trigger in ('yes_to_selling', 'caller_asked') or (grok_on and o.lao is null)) and o.call_prices is null and o.ok_at is null then
    -- 0268 (Colin 2026-11-21: "I want muse to do it not the server"): the caller's prices are Muse's, worked from a
    -- look at the house, with what shows from the street in every row
    step := 'call_prices'; who := 'muse'; due := coalesce(o.valued_at, o.opened_at) + make_interval(mins => r.yes_comp_minutes); gate := 'the prices for the call';
    say := 'The value is in. Now YOUR prices for the caller, not the server''s. Look at the house on Street View: roof, siding, windows, porch, garage, yard, signs nobody lives there. Then offer_update {street: {image_date, seen: [{item, cost, note}], notes}, call_prices: [{inside, repairs, repairs_basis, open, top}, ...]}: two to five rows, one for each shape the inside could be in (for example "inside light", "inside medium", "inside heavy"), each row''s repairs holding everything in street.seen plus the inside work at that level. A roof you can see is in every row. open is '
           || round(r.lao_pct * 100)::text || '% of the value minus that row''s repairs and top is ' || round(r.mao_pct * 100)::text
           || '%, to the nearest $' || r.round_to::text || '; a row where the repairs eat it is {inside, repairs, repairs_basis, no_offer: true}. No Street View picture of the house: street {no_view: true, why}. Until this is in, the caller is told to give no number.';
  elsif o.trigger = 'caller_asked' then
    -- 0281: a caller asked for the comps from the card. Nothing on this offer is ever texted to the seller: when the
    -- comps and the prices are in, it is the caller's (and the deal sheet's)
    step := 'caller_has_it'; who := 'caller'; gate := 'asked from the card';
    say := 'A caller asked for this from the card: the comps and the prices are on it. Nothing here is texted to the seller.';
  elsif grok_on and o.ok_at is null and o.asked_at is null and o.lao is null and o.call_prices is not null
        and public.text_offer_wants_number(o, p_now) is not null and public.text_offer_cap(o) is not null then
    -- 0345: a seller who asked for a number (or said yes and cannot be reached) gets one without the condition
    -- question first: the opening of the row that fits, approved by Grok, said as depending on the inside
    wants := public.text_offer_wants_number(o, p_now); cap := public.text_offer_cap(o);
    if o.their_number is not null and o.their_number > o.arv and coalesce(o.flexible, 'unknown') <> 'flexible' then
      step := 'retail'; who := 'muse'; due := public.text_offer_due(greatest(o.valued_at, o.updated_at), r.send_hours); gate := 'their number is above what it is worth fixed up';
      say := 'Their number (' || public.text_money(o.their_number) || ') is above the comp centre (' || public.text_money(o.arv) || '): no number. Close the offer as retail and give the card its disposition, unless they said they would take less (then flexible: flexible).';
    else
      appr := public.text_offer_approver(o, p_now);
      due := public.text_offer_due(coalesce(o.call_prices_at, o.valued_at, o.opened_at), r.ask_hours);
      if appr->>'who' = 'grok' then
        step := 'approve'; who := 'grok'; gate := 'Grok''s approval';
        say := 'GROK: ' || wants || ', and nobody has seen the inside. Approve the number for the text with offer_approve {offer_id, number, inside, basis}. inside names the row of the prices it stands on: the row that fits what the seller said about the house, or "'
               || coalesce(cap->>'inside', '') || '" (opening ' || public.text_money((cap->>'first')::numeric) || ') when they have said nothing. Never above that row''s opening'
               || case when o.their_number is not null then ' or their own number (' || public.text_money(o.their_number) || ')' else '' end
               || '. MUSE: text no figure until it is approved.';
      else
        step := 'propose'; who := 'grok'; gate := 'Colin''s OK';
        say := 'GROK: ' || wants || '. This card is Colin''s to price (' || coalesce(appr->>'why', '?') || '). Send him your number with offer_approve {offer_id, number, inside, basis}: it goes to his phone for one tap. MUSE: nothing is texted until he says yes.';
      end if;
    end if;
  elsif o.condition_asked_at is null and coalesce(btrim(o.condition_words), '') = '' then
    step := 'ask_condition'; who := 'muse'; due := public.text_offer_due(o.opened_at, r.ask_hours); gate := 'the condition, in their words';
    say := 'Text the one condition question now, the big items only (roof, furnace, foundation, water, kitchen and baths), then offer_update {condition_asked: true}. If they already said it in the thread, send condition_words and the items instead. Start the comp in the same sitting.';
  elsif o.arv is null or n < r.min_comps then
    step := 'comp'; who := 'muse'; due := coalesce(o.comp_due_at, public.text_offer_due(o.opened_at, r.comp_hours)); gate := 'a comp set to stand on';
    say := case when o.arv is not null then 'Only ' || n::text || ' sold comp(s) with a price and a date: ' || r.min_comps::text || ' are needed. Add them, or close the offer as no_comp_set.'
                else 'Comp it now: sold comps near the house, then offer_update {arv, arv_basis, comps, sqft}. Fewer than ' || r.min_comps::text || ' sold comps is not a set to offer from: close as no_comp_set.' end;
  elsif coalesce(btrim(o.condition_words), '') = '' then
    step := 'wait_condition'; who := 'seller'; due := public.text_offer_due(o.condition_asked_at, r.nudge_hours); gate := 'the condition, in their words';
    say := case when p_now > o.condition_asked_at + make_interval(days => r.silent_days) then 'No answer to the condition question in ' || r.silent_days::text || ' days: close the offer as silent.'
                else 'Waiting for their answer on the condition. If a day passes, one short nudge.' end;
    if p_now > o.condition_asked_at + make_interval(days => r.silent_days) then who := 'muse'; step := 'close'; end if;
  elsif o.lao is null then
    step := 'read_condition'; who := 'muse'; due := public.text_offer_due(greatest(o.valued_at, o.updated_at), r.ask_hours); gate := 'a repair figure from their words';
    say := coalesce((public.text_offer_numbers(o.arv, o.sqft, o.repair_items, o.repair_level))->>'reason', 'no repair figure') || '. offer_update {repair_items} from what they named, or repair_level if they named no items. A vague answer is no offer: ask once more, or close as vague_condition.';
  elsif o.their_number is not null and o.their_number > o.arv and o.flexible <> 'flexible' then
    step := 'retail'; who := 'muse'; due := public.text_offer_due(greatest(o.valued_at, o.updated_at), r.send_hours); gate := 'their number is above what it is worth fixed up';
    say := 'Their number (' || public.text_money(o.their_number) || ') is above the comp centre (' || public.text_money(o.arv) || '): no number. Close the offer as retail and give the card its disposition, unless they said they would take less (then flexible: flexible).';
  else
    step := 'ask_colin'; who := 'muse'; due := p_now; gate := 'Colin''s OK';
    say := 'Everything is in. The number goes to Colin on the next pass of the clock (inside 15 minutes).';
  end if;
  return jsonb_build_object('step', step, 'who', who, 'due_at', due, 'late', coalesce(due < p_now, false) and who in ('muse', 'colin', 'grok'),
    'gate', gate, 'say', say, 'number_sent_at', sent, 'comp_count', n);
end $function$;

-- text_offers_for_colin: as it stands, with who the contract would go to
CREATE OR REPLACE FUNCTION public.text_offers_for_colin()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not public.is_team() then raise exception 'only the team'; end if;
  return (
    select coalesce(jsonb_agg(x.j order by (x.j->'next'->>'who' = 'colin') desc, x.j->'next'->>'due_at'), '[]'::jsonb) from (
      select public.agent_offer_row(o) || jsonb_build_object(
               'comps', o.comps, 'contract', case when o.accepted_at is not null then public.text_offer_contract_to(o, now()) end, 'ask_kind', o.ask_kind, 'ask_note', o.ask_note, 'rounds', o.rounds,
               'records', (select jsonb_build_object('tier', m.tier, 'why', m.family_list, 'equity', e.equity_grade, 'equity_line', e.equity_line)
                             from public.leads l left join public.lead_motivation m on m.lead_id = l.id left join public.equity_inputs e on e.lead_id = l.id
                            where l.id = o.lead_id)) as j
        from public.text_offers o where o.status = 'open') x);
end $function$;

-- record_delivery: as it stands, with the delivery of a signing link sent by text
CREATE OR REPLACE FUNCTION public.record_delivery(p_sid text, p_status text, p_error_code text DEFAULT NULL::text, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o public.planned_openers;
  c public.campaign_control;
  st text;
begin
  st := case lower(p_status) when 'delivered' then 'delivered'
                             when 'undelivered' then 'undelivered'
                             when 'failed' then 'undelivered'
                             else null end;
  select * into o from public.planned_openers where provider_sid = p_sid for update;
  if not found then
    -- 0351: a signing link sent by text is not a planned text; its delivery goes on the message and the contract
    if st is not null and exists (select 1 from public.messages m where m.provider_sid = p_sid and m.source_key like 'contract:%' and m.status is distinct from st) then
      update public.messages set status = st where provider_sid = p_sid and source_key like 'contract:%';
      insert into public.contract_events (contract_id, signer_id, at, actor, kind, detail)
      select sg.contract_id, sg.id, p_now, 'carrier', case st when 'delivered' then 'text_delivered' else 'text_undelivered' end,
             jsonb_strip_nulls(jsonb_build_object('code', nullif(p_error_code, '')))
        from public.messages m join public.contract_signers sg on sg.id::text = split_part(m.source_key, ':', 2)
       where m.provider_sid = p_sid and m.source_key like 'contract:%';
      return jsonb_build_object('ok', true, 'contract_text', st);
    end if;
    return jsonb_build_object('ok', false, 'reason', 'unknown_sid');
  end if;
  if st is not null and o.send_status in ('sent', 'uncertain', 'delivered') and o.send_status <> st then
    update public.planned_openers set send_status = st, error_code = coalesce(nullif(p_error_code, ''), error_code),
           send_updated_at = p_now where id = o.id;
    insert into public.opener_send_events (opener_id, plan_date, wpie_owner_id, attempt, event, provider_sid, error_code, actor, at)
    values (o.id, o.plan_date, o.wpie_owner_id, o.attempt, st, p_sid, nullif(p_error_code, ''), 'server', p_now);
    update public.messages set status = st where provider_sid = p_sid;
  end if;
  select * into c from public.campaign_control where id = 1;
  if nullif(p_error_code, '') is not null and p_error_code = any(c.pause_codes) then
    perform public.trip_pause(format('Twilio error %s on delivery: account or registration problem', p_error_code), p_now);
  end if;
  perform public.check_filter_rule(p_now);
  return jsonb_build_object('ok', true);
end $function$;
