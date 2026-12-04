-- 0353: a number by text needs no tap from Colin, and every number text says it depends on the condition.
--
-- Colin 2026-12-04, with four numbers waiting on his phone (a multi-unit, a house with no street picture, one with an
-- old street picture, "not an ordinary house"): "sure send but make sure to say it'll depend on condition or some
-- shit, also remove the blocker for sending offers, a written text means fuck all". A figure in a text binds nobody;
-- the contract does, and that tap stays his (0351).
--
-- With text_offer_rules.colin_tap off (text_offer_tap_set; on is the default here, so 0345 stands until it is said):
--   * the Deal sheet's "Colin prices this one" no longer sends a text number to his phone. Grok approves it inside the
--     same bounds as any other (the row's opening, the rule's figure, the seller's own number, the day's limit).
--   * what is still his: a card he passed on or asked about, and a counter with no top to hold it to.
--   * his own number on the Deal sheet stops being a wait and becomes the most a text may say.
-- With text_offer_rules.say_depends on: the first text that puts a figure to a seller is refused unless it says the
-- figure depends on the condition (or the inside, or the shape it is in), and the step that tells the sender to text
-- the number says so. A figure the seller has already been texted may be repeated without it.
-- Colin is still told of every figure Grok approves. Nothing here touches the caller's Deal sheet.

alter table public.text_offer_rules
  add column if not exists colin_tap boolean not null default true,
  add column if not exists colin_tap_by text,
  add column if not exists colin_tap_at timestamptz,
  add column if not exists colin_tap_why text,
  add column if not exists say_depends boolean not null default false;

create or replace function public.text_offer_tap_set(p_tap boolean, p_say_depends boolean, p_by text, p_why text)
returns jsonb language plpgsql security definer set search_path to 'public' as $fn$
begin
  if coalesce(btrim(p_by), '') = '' or coalesce(btrim(p_why), '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'say who and why: this decides whether a figure waits for Colin before a seller sees it');
  end if;
  update public.text_offer_rules set colin_tap = coalesce(p_tap, true), say_depends = coalesce(p_say_depends, false),
         colin_tap_by = btrim(p_by), colin_tap_at = now(), colin_tap_why = btrim(p_why), updated_at = now(), updated_by = btrim(p_by) where id = 1;
  return jsonb_build_object('ok', true, 'colin_tap', coalesce(p_tap, true), 'say_depends', coalesce(p_say_depends, false));
end $fn$;
revoke all on function public.text_offer_tap_set(boolean, boolean, text, text) from public, anon, authenticated;
grant execute on function public.text_offer_tap_set(boolean, boolean, text, text) to service_role;

-- Whose yes a figure on this offer needs: Grok's, inside the bounds, or Colin's.
create or replace function public.text_offer_approver(o public.text_offers, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $fn$
declare sheet jsonb; tap boolean := coalesce((select r.colin_tap from public.text_offer_rules r where r.id = 1), true);
begin
  if o.colin_said in ('pass', 'ask') or exists (select 1 from jsonb_array_elements(coalesce(o.rounds, '[]'::jsonb)) x where x->>'what' in ('colin_asked', 'pass')) then
    return jsonb_build_object('who', 'colin', 'why', 'Colin passed on this card or asked about it');
  end if;
  if exists (select 1 from public.deal_sheets s where s.lead_id = o.lead_id and (s.colin_pass or (tap and s.colin_open is not null))) then
    return jsonb_build_object('who', 'colin', 'why', case when tap then 'Colin put his own number or a pass on the Deal sheet' else 'Colin passed on the Deal sheet' end);
  end if;
  if o.ask_kind = 'counter' and coalesce(o.mao, o.number_top) is null then
    return jsonb_build_object('who', 'colin', 'why', 'there is no top on this offer to hold a counter to');
  end if;
  if not tap then
    -- 0353: a figure in a text binds nobody. The Deal sheet's "Colin prices this one" is for the caller's number.
    return jsonb_build_object('who', 'grok', 'why', null);
  end if;
  sheet := public.deal_sheet_work(o.lead_id, p_now);
  if sheet->>'stage' in ('colin_prices', 'no_fit', 'passed') or jsonb_array_length(coalesce(sheet->'gate', '[]'::jsonb)) > 0 then
    return jsonb_build_object('who', 'colin', 'why', coalesce(
      (select string_agg(g, '; ') from jsonb_array_elements_text(coalesce(sheet->'gate', '[]'::jsonb)) g),
      'the Deal sheet sends it to him (' || coalesce(sheet->>'stage', '') || ')'));
  end if;
  return jsonb_build_object('who', 'grok', 'why', null);
end $fn$;

-- the price gate
CREATE OR REPLACE FUNCTION public.text_offer_problem(p_lead_id uuid, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare amts numeric[]; o public.text_offers; bad numeric;
begin
  if not coalesce((select r.gate_on from public.text_offer_rules r where r.id = 1), true) then return null; end if;
  amts := public.text_amounts(p_body);
  if coalesce(array_length(amts, 1), 0) = 0 then return null; end if;
  select * into o from public.text_offers where lead_id = p_lead_id and status = 'open';
  if not found then
    return 'a dollar figure in a text needs Colin''s OK first (Colin 2026-11-13) and this card has no open offer: offer_open, then offer_worklist walks it to his OK';
  end if;
  select a into bad from unnest(amts) a where not (a = any (o.ok_numbers)) limit 1;
  if bad is not null then
    return case when coalesce(array_length(o.ok_numbers, 1), 0) = 0
      then 'Colin has not OK''d a number for this card yet (Colin 2026-11-13: check with me first): ' || coalesce((public.text_offer_view(o))->>'say', 'see offer_worklist')
      else public.text_money(bad) || ' is not a figure Colin OK''d for this card (he OK''d ' || (select string_agg(public.text_money(x), ', ') from unnest(o.ok_numbers) x)
           || '). A new figure goes to him first: record their counter with offer_update' end;
  end if;
  -- 0353: the first text that puts a figure to the seller says it depends on the condition
  if coalesce((select r.say_depends from public.text_offer_rules r where r.id = 1), false) and o.accepted_at is null
     and not (p_body ~* 'depend' and p_body ~* '(condition|inside|shape)')
     and exists (select 1 from unnest(amts) a
                  where not exists (select 1 from public.messages m
                                     where m.lead_id = p_lead_id and m.direction = 'out' and m.channel = 'sms'
                                       and coalesce(m.status, '') not in ('failed', 'undelivered') and a = any (public.text_amounts(m.body)))) then
    return 'this text gives a figure the seller has not seen yet and does not say it depends on the condition (Colin 2026-12-04). Say it in the same text, for example: "I''d be around '
           || public.text_money(amts[1]) || ', and that depends on the condition inside."';
  end if;
  return null;
end $function$;

-- Grok's bounds
CREATE OR REPLACE FUNCTION public.agent_offer_approve(p jsonb, p_agent text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o public.text_offers; r public.text_offer_rules; v jsonb; cap jsonb; appr jsonb; n numeric; lim numeric; top_ numeric; kind text;
  basis text := nullif(btrim(coalesce(p->>'basis', '')), ''); inside text; what text; today_n integer; at_ timestamptz := now();
  c_open numeric; c_top numeric;
begin
  select * into r from public.text_offer_rules where id = 1;
  if lower(coalesce(p_agent, '')) not like 'grok%' then
    return jsonb_build_object('ok', false, 'reason', 'only Grok approves a number for a text (Colin 2026-12-01). Whoever texts sends the figure the step names once it is approved.');
  end if;
  if not coalesce(r.grok_ok, false) then
    return jsonb_build_object('ok', false, 'reason', 'Grok''s approval is switched off: every figure waits for Colin');
  end if;
  if nullif(p->>'offer_id', '') is not null then
    select * into o from public.text_offers where id = (p->>'offer_id')::uuid for update;
  else
    select * into o from public.text_offers where lead_id = nullif(p->>'lead_id', '')::uuid and status = 'open' for update;
  end if;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no open offer for that card'); end if;
  if o.status <> 'open' then return jsonb_build_object('ok', false, 'reason', 'this offer is closed (' || coalesce(o.closed_why, '') || ')'); end if;
  v := public.text_offer_view(o, at_);
  if v->>'step' not in ('approve', 'propose') then
    return jsonb_build_object('ok', false, 'reason', 'there is nothing to approve on this offer. Its step is ' || coalesce(v->>'step', '?') || ': ' || coalesce(v->>'say', ''));
  end if;
  n := nullif(regexp_replace(coalesce(p->>'number', ''), '[^0-9.]', '', 'g'), '')::numeric;
  if n is null or n < 1000 then return jsonb_build_object('ok', false, 'reason', 'number is the figure to text, in dollars'); end if;
  if basis is null or length(basis) < 20 then
    return jsonb_build_object('ok', false, 'reason', 'basis: one or two sentences on why this number (which comps carry the value, which row of the prices and why that row, what the seller said). Colin reads it.');
  end if;
  if o.asked_at is not null and o.ask_kind = 'counter' then
    kind := 'counter'; top_ := coalesce(o.mao, o.number_top); inside := o.number_inside;
    lim := least(o.counter_number, top_); what := 'their counter held to the top';
  elsif o.asked_at is not null and o.ask_kind in ('first', 'their_number') then
    kind := o.ask_kind; lim := o.ask_number; top_ := o.mao; inside := null; what := 'the rule''s figure from what the seller said about the house';
  else
    cap := public.text_offer_cap(o, p->>'inside');
    if cap is null then
      return jsonb_build_object('ok', false, 'reason', 'no row of the prices is named "' || coalesce(p->>'inside', '') || '" with an opening. The rows: '
        || coalesce((select string_agg('"' || (x->>'inside') || '"', ', ') from jsonb_array_elements(coalesce(o.call_prices, '[]'::jsonb)) x), 'none'));
    end if;
    kind := 'first'; lim := (cap->>'first')::numeric; top_ := (cap->>'top')::numeric; inside := cap->>'inside';
    what := case when cap->>'from' = 'their_words' then 'the rule''s figure from what the seller said about the house'
                 else 'the opening of the row "' || coalesce(inside, '') || '"' || case when o.their_number is not null and o.their_number <= lim then ', held to the seller''s own number' else '' end end;
  end if;
  if lim is not null and not coalesce(r.colin_tap, true) then
    -- 0353: no tap, so Colin's own number on the Deal sheet is the most a text may say (his top, for a counter)
    select s.colin_open, s.colin_top into c_open, c_top from public.deal_sheets s where s.lead_id = o.lead_id;
    if c_open is not null and (case when kind = 'counter' then coalesce(c_top, c_open) else c_open end) < lim then
      lim := case when kind = 'counter' then coalesce(c_top, c_open) else c_open end;
      what := 'Colin''s own number on the Deal sheet';
    end if;
  end if;
  if lim is null then return jsonb_build_object('ok', false, 'reason', 'there is no figure on this offer to approve against'); end if;
  if n > lim then
    return jsonb_build_object('ok', false, 'reason', public.text_money(n) || ' is above ' || what || ' (' || public.text_money(lim) || '). Approve that figure or a lower one.');
  end if;
  if n < lim * 0.5 and what <> 'Colin''s own number on the Deal sheet' then
    return jsonb_build_object('ok', false, 'reason', public.text_money(n) || ' is less than half of ' || what || ' (' || public.text_money(lim) || '): check the figure.');
  end if;

  if v->>'step' = 'propose' then
    appr := public.text_offer_approver(o, at_);
    update public.text_offers set ask_kind = 'grok', ask_number = n, asked_at = at_, colin_pinged_at = null, colin_reminded_at = null, colin_said = null,
           ask_note = 'Grok''s number' || case when inside is not null then ', assuming the inside is "' || inside || '"' else '' end
                      || '. Yours to price because ' || coalesce(appr->>'why', '?') || '. Grok: ' || left(basis, 600),
           number_inside = inside, number_top = top_,
           rounds = rounds || jsonb_build_object('at', at_, 'what', 'proposed', 'by', 'grok', 'agent', p_agent, 'number', n, 'inside', inside, 'basis', left(basis, 600)),
           updated_at = at_
     where id = o.id;
    select * into o from public.text_offers where id = o.id;
    return jsonb_build_object('ok', true, 'sent_to', 'colin', 'number', n,
      'say', 'This card is Colin''s to price (' || coalesce(appr->>'why', '?') || '): your number is on his phone for one tap. Nothing is texted until he says yes.',
      'offer', public.agent_offer_row(o, at_));
  end if;

  select count(*) into today_n from public.text_offers t
   where t.ok_by = 'grok' and (t.ok_at at time zone 'America/Chicago')::date = (at_ at time zone 'America/Chicago')::date;
  if today_n >= r.grok_day_cap then
    return jsonb_build_object('ok', false, 'reason', today_n::text || ' numbers approved today, which is the day''s limit (' || r.grok_day_cap::text || '). The rest tomorrow; Colin raises the limit.');
  end if;
  perform set_config('wpie.offer_by_rule', 'grok', true);
  update public.text_offers set ok_number = n, ok_at = at_, ok_numbers = array(select distinct unnest(ok_numbers || n)),
         colin_said = 'ok', colin_note = left(basis, 600), colin_at = at_,
         ask_number = coalesce(ask_number, n), ask_kind = coalesce(ask_kind, 'first'), asked_at = coalesce(asked_at, at_),
         response = null, response_words = null, response_at = null, counter_number = null, late_posted = null, auto_told_at = null,
         number_inside = inside, number_top = top_,
         rounds = rounds || jsonb_build_object('at', at_, 'what', 'ok', 'by', 'grok', 'agent', p_agent, 'number', n, 'kind', kind, 'inside', inside, 'basis', left(basis, 600)),
         updated_at = at_
   where id = o.id;
  perform set_config('wpie.offer_by_rule', '', true);
  update public.leads set notes = concat_ws(' | ', notes, to_char(at_ at time zone 'America/Chicago', 'YYYY-MM-DD') || ' Grok approved ' || public.text_money(n)
         || ' as the number to text' || case when inside is not null then ' (assumes the inside is "' || inside || '")' else '' end
         || ' (Colin 2026-12-01: Grok approves, Muse sends)') where id = o.lead_id;
  select * into o from public.text_offers where id = o.id;
  return jsonb_build_object('ok', true, 'approved', n, 'say', 'Approved. The next step is the text with that one figure (send_number).', 'offer', public.agent_offer_row(o, at_));
end $function$;

-- the one next step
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
                   when coalesce(r.say_depends, false)
                   then ' Say in the same text that the figure depends on the condition inside, and ask when they can talk.'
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
