-- 0345: Grok approves the number, Muse texts it.
--
-- Colin 2026-12-01: "setup the system so grok is allowed to approve offers to muse to send out, muse has to get the
-- offer from grok". Since 0245 the server OK'd the rule's own figure by itself, but the rule's figure needs the seller's
-- answer to the condition question, and that question was asked on 1 of 23 open offers: 81 offers opened since 11-13,
-- 4 numbers OK'd, none answered. Sellers who asked "what would you pay" got "I'll come back to you".
--
-- Now, with text_offer_rules.grok_ok on:
--   * the rule no longer OKs a figure by itself (text_offer_auto_ok stands down). A figure reaches a text only when
--     Grok approved it (agent_offer_approve, door tool offer_approve) or Colin did. The price gate (text_offer_problem)
--     is unchanged: a text may carry only a figure in the offer's ok_numbers, so Muse has to get it from Grok.
--   * a seller who asked for a number gets one without the condition question first: comp, then the prices by the
--     shape of the inside (call_prices), then Grok approves the opening of the row that fits (the lightest when the
--     seller has said nothing), and the text says the figure depends on the inside.
--   * a seller who said yes and whom nobody can reach by phone (unreached_dials calls over unreached_days days, no
--     conversation) is treated the same.
--   * what Grok may approve is bounded here, not by Grok: never above the rule's figure or the row's opening, never
--     above the seller's own number, a counter never above the top, grok_day_cap a day. A card the Deal sheet sends to
--     Colin (a condo, a manufactured home, no street picture, comps far apart, his own number or pass on it) is his:
--     Grok's number goes to his phone for one tap (step propose, then colin).
--   * Colin is told of every figure Grok approves.
-- Off (the default here, switched on in production by text_offer_grok_set): 0245 stands as it was.

alter table public.text_offer_rules
  add column if not exists grok_ok boolean not null default false,
  add column if not exists grok_ok_by text,
  add column if not exists grok_ok_at timestamptz,
  add column if not exists grok_ok_why text,
  add column if not exists grok_day_cap integer not null default 10,
  add column if not exists unreached_dials integer not null default 6,
  add column if not exists unreached_days integer not null default 2;

alter table public.text_offers
  add column if not exists number_inside text,      -- the row of call_prices the figure stands on; null when it came from the seller's words
  add column if not exists number_top numeric;      -- the most a counter may be taken to on that row

alter table public.text_offers drop constraint if exists text_offers_ask_kind_check;
alter table public.text_offers add constraint text_offers_ask_kind_check
  check (ask_kind = any (array['first'::text, 'counter'::text, 'their_number'::text, 'grok'::text]));

-- What a first number and a counter may be at most. From the seller's own words when the rule has a figure; else from
-- the named row of the prices by condition (the row with the highest opening when none is named).
create or replace function public.text_offer_cap(o public.text_offers, p_inside text default null)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $fn$
declare x jsonb; want text := nullif(lower(btrim(coalesce(p_inside, ''))), ''); open_ numeric;
begin
  if o.lao is not null and o.mao is not null then
    return jsonb_build_object('from', 'their_words', 'first', least(o.lao, coalesce(o.their_number, o.lao)), 'top', o.mao, 'inside', null);
  end if;
  if o.call_prices is null or jsonb_typeof(o.call_prices) <> 'array' then return null; end if;
  select y.j into x from (
    select j, nullif(regexp_replace(coalesce(j->>'open', ''), '[^0-9.]', '', 'g'), '')::numeric as op
      from jsonb_array_elements(o.call_prices) j
     where not coalesce((j->>'no_offer')::boolean, false)) y
   where y.op is not null and y.op > 0 and (want is null or lower(btrim(y.j->>'inside')) = want)
   order by y.op desc limit 1;
  if x is null then return null; end if;
  open_ := nullif(regexp_replace(coalesce(x->>'open', ''), '[^0-9.]', '', 'g'), '')::numeric;
  return jsonb_build_object('from', 'call_prices', 'first', least(open_, coalesce(o.their_number, open_)),
    'top', nullif(regexp_replace(coalesce(x->>'top', ''), '[^0-9.]', '', 'g'), '')::numeric, 'inside', x->>'inside', 'repairs', x->'repairs');
end $fn$;

-- Does this seller get a number by text before anyone has heard about the inside? Null when not.
create or replace function public.text_offer_wants_number(o public.text_offers, p_now timestamptz default now())
returns text language plpgsql stable security definer set search_path to 'public' as $fn$
declare r public.text_offer_rules; dials integer; reached integer;
begin
  select * into r from public.text_offer_rules where id = 1;
  if o.trigger = 'caller_asked' then return null; end if;                 -- a caller's comp is never texted
  if o.trigger = 'asked_number' then return 'They asked for a number by text'; end if;
  -- the short ways people ask ("Offer?", "How much you willing to spend") count too
  if exists (select 1 from public.twilio_inbound t where t.lead_id = o.lead_id and not t.is_opt_out
              and (public.text_asks_for_number(t.body)
                   or t.body ~* '^[[:space:]]*(an?[[:space:]]+)?(offer|price|number)[[:space:]]*[?]+[[:space:]]*$'
                   or t.body ~* 'how[[:space:]]+much[[:space:]]+(are[[:space:]]+)?(you|u|ya)[[:space:]]+(willing|offering|paying|looking)'
                   or t.body ~* 'willing[[:space:]]+to[[:space:]]+(spend|pay|offer)')) then
    return 'They asked for a number by text';
  end if;
  if o.trigger = 'yes_to_selling' and o.opened_at <= p_now - make_interval(days => r.unreached_days) then
    select count(*), count(*) filter (where m.status = any (public.warm_talk_statuses())) into dials, reached
      from public.messages m
     where m.lead_id = o.lead_id and m.channel = 'call' and coalesce(m.status, '') not like 'inbound%' and coalesce(m.status, '') <> 'call_notes'
       and coalesce(m.sent_at, m.created_at) >= o.opened_at - interval '1 day';
    if reached = 0 and dials >= r.unreached_dials then
      return 'They said yes to selling, ' || dials::text || ' calls since and nobody reached';
    end if;
  end if;
  return null;
end $fn$;

-- Whose yes a figure on this offer needs: Grok's, inside the bounds, or Colin's.
create or replace function public.text_offer_approver(o public.text_offers, p_now timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path to 'public' as $fn$
declare sheet jsonb;
begin
  if o.colin_said in ('pass', 'ask') or exists (select 1 from jsonb_array_elements(coalesce(o.rounds, '[]'::jsonb)) x where x->>'what' in ('colin_asked', 'pass')) then
    return jsonb_build_object('who', 'colin', 'why', 'Colin passed on this card or asked about it');
  end if;
  if exists (select 1 from public.deal_sheets s where s.lead_id = o.lead_id and (s.colin_pass or s.colin_open is not null)) then
    return jsonb_build_object('who', 'colin', 'why', 'Colin put his own number or a pass on the Deal sheet');
  end if;
  if o.ask_kind = 'counter' and coalesce(o.mao, o.number_top) is null then
    return jsonb_build_object('who', 'colin', 'why', 'there is no top on this offer to hold a counter to');
  end if;
  sheet := public.deal_sheet_work(o.lead_id, p_now);
  if sheet->>'stage' in ('colin_prices', 'no_fit', 'passed') or jsonb_array_length(coalesce(sheet->'gate', '[]'::jsonb)) > 0 then
    return jsonb_build_object('who', 'colin', 'why', coalesce(
      (select string_agg(g, '; ') from jsonb_array_elements_text(coalesce(sheet->'gate', '[]'::jsonb)) g),
      'the Deal sheet sends it to him (' || coalesce(sheet->>'stage', '') || ')'));
  end if;
  return jsonb_build_object('who', 'grok', 'why', null);
end $fn$;

-- who OK'd the figure: the rule, Grok, or Colin
CREATE OR REPLACE FUNCTION public.text_offer_mark_ok_by()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  if new.ok_at is not null and new.ok_at is distinct from old.ok_at then
    new.ok_by := case current_setting('wpie.offer_by_rule', true) when '1' then 'rule' when 'grok' then 'grok' else 'colin' end;
  end if;
  return new;
end $function$;

-- 0345: with Grok approving, the rule no longer OKs a figure by itself
CREATE OR REPLACE FUNCTION public.text_offer_auto_ok(p_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r public.text_offer_rules; o public.text_offers; v jsonb; n numeric; at_ timestamptz; why text; sheet jsonb;
begin
  select * into r from public.text_offer_rules where id = 1;
  if not coalesce(r.auto_ok, false) then return false; end if;
  if coalesce(r.grok_ok, false) then return false; end if;             -- 0345: the figure is Grok's to approve, not the rule's
  select * into o from public.text_offers where id = p_id for update;
  if not found or o.status <> 'open' then return false; end if;
  if o.asked_at is null or (o.ok_at is not null and o.ok_at >= o.asked_at) then return false; end if;   -- nothing is waiting
  if o.colin_said is not null then return false; end if;                                                -- he passed, or asked: his
  if exists (select 1 from jsonb_array_elements(o.rounds) x where x->>'what' in ('colin_asked', 'pass')) then
    return false;                                                        -- a card he asked about or passed on stays his, answer and all
  end if;
  n := o.ask_number;
  if n is null or n <= 0 or o.mao is null or n > o.mao then return false; end if;                       -- never above the most
  if public.text_offer_comp_count(o.comps) < r.min_comps then return false; end if;
  -- 0271: the deal sheet outranks the rule. Colin's own number on the card (when the rule's figure is above it), his
  -- pass, or a card the sheet's gate sends to him: the figure waits for his tap, as it did before 0245.
  if exists (select 1 from public.deal_sheets s where s.lead_id = o.lead_id
              and (s.colin_pass or (s.colin_open is not null and n > coalesce(s.colin_top, s.colin_open)))) then return false; end if;
  sheet := public.deal_sheet_work(o.lead_id, p_now);
  if sheet->>'stage' in ('colin_prices', 'no_fit', 'passed') or jsonb_array_length(coalesce(sheet->'gate', '[]'::jsonb)) > 0 then return false; end if;
  v := public.text_offer_view(o, p_now);
  if v->>'step' <> 'colin' then return false; end if;                    -- a caller has it, the records stop it, the card is closed
  at_ := greatest(p_now, o.asked_at);
  why := 'by the rule, no tap: ' || case o.ask_kind when 'counter' then 'their counter, inside the most (' || public.text_money(o.mao) || ')'
                                                    when 'their_number' then 'the seller''s own number, under the rule''s offer'
                                                    else 'the rule''s offer' end;
  perform set_config('wpie.offer_by_rule', '1', true);
  update public.text_offers set ok_number = n, ok_at = at_, ok_numbers = array(select distinct unnest(ok_numbers || n)),
         colin_said = 'ok', colin_note = why, colin_at = at_, response = null, response_words = null, response_at = null, counter_number = null,
         late_posted = null, auto_told_at = null,
         rounds = rounds || jsonb_build_object('at', at_, 'what', 'ok', 'by', 'rule', 'asked', o.ask_number, 'number', n, 'kind', o.ask_kind), updated_at = at_
   where id = p_id;
  perform set_config('wpie.offer_by_rule', '', true);
  update public.leads set notes = concat_ws(' | ', notes, to_char(at_ at time zone 'America/Chicago', 'YYYY-MM-DD') || ' the rule OK''d ' || public.text_money(n)
         || ' as the number to text, no tap (Colin 2026-11-16: let Muse make offers)') where id = o.lead_id;
  return true;
end $function$;

-- the one next step: Grok's approval comes before the text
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
      say := 'The written offer is out for signature. If it sits a day, a short text asking whether the email arrived.';
    elsif coalesce(btrim(o.signers), '') = '' or coalesce(btrim(o.seller_email), '') = '' then
      step := 'signing_details'; who := 'muse'; due := public.text_offer_due(o.accepted_at, r.send_hours);
      say := 'They said yes to ' || public.text_money(o.accepted_number) || '. Ask who signs (everyone on the title) and the email the papers go to, then offer_update {signers, seller_email}. Colin sends the written offer; you never do.';
    else
      step := 'written_offer'; who := 'colin'; due := public.text_offer_due(o.accepted_at, r.colin_hours);
      say := 'The seller said yes to ' || public.text_money(o.accepted_number) || '. Colin sends the written offer from the card (Send offer) to ' || o.seller_email || '.';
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


-- Grok approves the number for a text (door tool offer_approve), or, on a card that is Colin's to price, sends him its
-- number for one tap. The bounds are here.
create or replace function public.agent_offer_approve(p jsonb, p_agent text)
returns jsonb language plpgsql security definer set search_path to 'public' as $fn$
declare
  o public.text_offers; r public.text_offer_rules; v jsonb; cap jsonb; appr jsonb; n numeric; lim numeric; top_ numeric; kind text;
  basis text := nullif(btrim(coalesce(p->>'basis', '')), ''); inside text; what text; today_n integer; at_ timestamptz := now();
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
  if lim is null then return jsonb_build_object('ok', false, 'reason', 'there is no figure on this offer to approve against'); end if;
  if n > lim then
    return jsonb_build_object('ok', false, 'reason', public.text_money(n) || ' is above ' || what || ' (' || public.text_money(lim) || '). Approve that figure or a lower one.');
  end if;
  if n < lim * 0.5 then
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
end $fn$;

-- Colin said a number himself, in words, and the desk enters it (his own tap in the app is text_offer_decide).
create or replace function public.text_offer_ok_by_word(p_lead_id uuid, p_number numeric, p_inside text, p_note text, p_by text)
returns jsonb language plpgsql security definer set search_path to 'public' as $fn$
declare o public.text_offers; cap jsonb; at_ timestamptz := now(); inside text;
begin
  if coalesce(btrim(p_by), '') = '' or coalesce(btrim(p_note), '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'say who entered it and Colin''s own words: this puts a figure in front of a seller on his say');
  end if;
  select * into o from public.text_offers where lead_id = p_lead_id and status = 'open' for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no open offer on that card'); end if;
  if p_number is null or p_number < 1000 then return jsonb_build_object('ok', false, 'reason', 'the number is in dollars'); end if;
  cap := public.text_offer_cap(o, p_inside);
  inside := case when o.lao is not null then null else coalesce(cap->>'inside', nullif(btrim(coalesce(p_inside, '')), '')) end;
  update public.text_offers set ok_number = p_number, ok_at = at_, ok_numbers = array(select distinct unnest(ok_numbers || p_number)),
         colin_said = 'ok', colin_note = btrim(p_note), colin_at = at_,
         ask_number = coalesce(ask_number, p_number), ask_kind = coalesce(ask_kind, 'first'), asked_at = coalesce(asked_at, at_),
         response = null, response_words = null, response_at = null, counter_number = null, late_posted = null,
         number_inside = inside, number_top = coalesce(o.mao, (cap->>'top')::numeric),
         rounds = rounds || jsonb_build_object('at', at_, 'what', 'ok', 'by', 'colin', 'entered_by', btrim(p_by), 'number', p_number, 'inside', inside, 'note', btrim(p_note)),
         updated_at = at_
   where id = o.id;
  update public.leads set notes = concat_ws(' | ', notes, to_char(at_ at time zone 'America/Chicago', 'YYYY-MM-DD') || ' Colin OK''d ' || public.text_money(p_number)
         || ' as the number to text (' || btrim(p_note) || ')') where id = o.lead_id;
  return jsonb_build_object('ok', true, 'number', p_number, 'inside', inside);
end $fn$;

create or replace function public.text_offer_grok_set(p_on boolean, p_by text, p_why text)
returns jsonb language plpgsql security definer set search_path to 'public' as $fn$
begin
  if coalesce(btrim(p_by), '') = '' or coalesce(btrim(p_why), '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'say who and why: this decides who may put a figure in front of a seller');
  end if;
  update public.text_offer_rules set grok_ok = coalesce(p_on, false), grok_ok_by = btrim(p_by), grok_ok_at = now(), grok_ok_why = btrim(p_why),
         updated_at = now(), updated_by = btrim(p_by) where id = 1;
  return jsonb_build_object('ok', true, 'grok_ok', coalesce(p_on, false));
end $fn$;

revoke all on function public.text_offer_cap(public.text_offers, text) from public, anon, authenticated;
revoke all on function public.text_offer_wants_number(public.text_offers, timestamptz) from public, anon, authenticated;
revoke all on function public.text_offer_approver(public.text_offers, timestamptz) from public, anon, authenticated;
revoke all on function public.agent_offer_approve(jsonb, text) from public, anon, authenticated;
revoke all on function public.text_offer_ok_by_word(uuid, numeric, text, text, text) from public, anon, authenticated;
revoke all on function public.text_offer_grok_set(boolean, text, text) from public, anon, authenticated;
grant execute on function public.text_offer_cap(public.text_offers, text) to service_role;
grant execute on function public.text_offer_wants_number(public.text_offers, timestamptz) to service_role;
grant execute on function public.text_offer_approver(public.text_offers, timestamptz) to service_role;
grant execute on function public.agent_offer_approve(jsonb, text) to service_role;
grant execute on function public.text_offer_ok_by_word(uuid, numeric, text, text, text) to service_role;
grant execute on function public.text_offer_grok_set(boolean, text, text) to service_role;

-- the live work packet: the fourth job
update public.live_work_packet set body = body || E'\n\n' ||
'SINCE 2026-12-01 (0345, Colin: "grok is allowed to approve offers to muse to send out, muse has to get the offer from grok"): THE NUMBER FOR A TEXT IS GROK''S TO APPROVE.
A card in live_work with the step "approve" has a seller waiting for a number by text: they asked for one, or they said yes and nobody can reach them by phone. Grok: check the comps and what the seller wrote, then offer_approve {offer_id, number, inside, basis}. inside names the row of the prices the figure stands on: the row that fits what the seller said about the house, the lightest row only when they have said nothing. number is that row''s opening or lower, never above the seller''s own number. basis is one or two sentences Colin reads. The server refuses a figure above the row, and holds a counter to the row''s top.
A card with the step "propose" is Colin''s to price (a condo, a manufactured home, no street picture, comps far apart): the same call sends your number to his phone for one tap.
Muse: the figure you text is the one the step send_number names, and no other. When nobody has seen the inside, say the figure goes by the outside and recent sales nearby and depends on the inside, and ask when they can talk. Never "cash" or "as-is".
Do not approve to be done with a card. A number with weak comps is worse than no number: say what is missing in the room.'
 where id = 1;

-- 0345: a counter on a figure that stood on a row of the prices is held to that row's top
CREATE OR REPLACE FUNCTION public.agent_offer_update(p jsonb, p_agent text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o public.text_offers; r public.text_offer_rules; items text[]; unknown text; c numeric; lvl text; resp text; now_ timestamptz := now();
  txt text;
begin
  select * into r from public.text_offer_rules where id = 1;
  if nullif(p->>'offer_id', '') is not null then
    select * into o from public.text_offers where id = (p->>'offer_id')::uuid for update;
  else
    select * into o from public.text_offers where lead_id = nullif(p->>'lead_id', '')::uuid and status = 'open' for update;
  end if;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no open offer for that card: offer_open first'); end if;
  if o.status <> 'open' then return jsonb_build_object('ok', false, 'reason', 'this offer is closed (' || coalesce(o.closed_why, '') || ')'); end if;

  -- what the seller said
  if p ? 'need' then o.need := nullif(btrim(p->>'need'), ''); end if;
  if p ? 'their_number' then
    o.their_number := nullif(regexp_replace(coalesce(p->>'their_number', ''), '[^0-9.]', '', 'g'), '')::numeric;
  end if;
  if p ? 'their_words' then o.their_words := nullif(btrim(p->>'their_words'), ''); end if;
  if p ? 'flexible' then
    if p->>'flexible' not in ('firm', 'flexible', 'unknown') then return jsonb_build_object('ok', false, 'reason', 'flexible is firm, flexible or unknown'); end if;
    o.flexible := p->>'flexible';
  end if;
  if p ? 'timeline' then o.timeline := nullif(btrim(p->>'timeline'), ''); end if;
  if p ? 'signers' then o.signers := nullif(btrim(p->>'signers'), ''); end if;
  if p ? 'seller_email' then
    txt := lower(btrim(coalesce(p->>'seller_email', '')));
    if txt <> '' and txt !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then return jsonb_build_object('ok', false, 'reason', 'that is not an email address'); end if;
    o.seller_email := nullif(txt, '');
  end if;
  if p ? 'occupancy' then o.occupancy := nullif(btrim(p->>'occupancy'), ''); end if;
  if p ? 'phone' then o.phone := nullif(right(regexp_replace(coalesce(p->>'phone', ''), '\D', '', 'g'), 10), ''); end if;

  -- the condition, in their words, and the repair figure that comes from it
  if coalesce((p->>'condition_asked')::boolean, false) and o.condition_asked_at is null then o.condition_asked_at := now_; end if;
  if p ? 'condition_words' then o.condition_words := nullif(btrim(p->>'condition_words'), ''); end if;
  if p ? 'repair_items' then
    if jsonb_typeof(p->'repair_items') <> 'array' then return jsonb_build_object('ok', false, 'reason', 'repair_items is a list'); end if;
    select coalesce(array_agg(distinct lower(btrim(x))), '{}') into items from jsonb_array_elements_text(p->'repair_items') x where btrim(x) <> '';
    select string_agg(i, ', ') into unknown from unnest(items) i where not (r.items ? i);
    if unknown is not null then
      return jsonb_build_object('ok', false, 'reason', 'not a repair item: ' || unknown || '. The items are: '
        || (select string_agg(k || ' ' || public.text_money((r.items->>k)::numeric), ', ' order by k) from jsonb_object_keys(r.items) k));
    end if;
    o.repair_items := items;
  end if;
  if p ? 'repair_level' then
    lvl := nullif(lower(btrim(coalesce(p->>'repair_level', ''))), '');
    if lvl is not null and lvl not in ('light', 'medium', 'heavy') then return jsonb_build_object('ok', false, 'reason', 'repair_level is light, medium or heavy'); end if;
    o.repair_level := lvl;
  end if;
  if (coalesce(array_length(o.repair_items, 1), 0) > 0 or o.repair_level is not null) and coalesce(btrim(o.condition_words), '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'a repair figure comes from the seller''s own words: send condition_words (what they wrote) with it');
  end if;

  -- the comp
  -- 0270: what kind of building it is; anything but a site-built house goes to Colin for a number
  if p ? 'property_kind' then
    txt := nullif(lower(btrim(coalesce(p->>'property_kind', ''))), '');
    if txt is not null and txt not in ('site_built', 'manufactured', 'condo', 'multi', 'land', 'other') then
      return jsonb_build_object('ok', false, 'reason', 'property_kind is site_built, manufactured (a mobile, modular or double-wide home), condo, multi (five or more units), land or other');
    end if;
    o.property_kind := txt;
  end if;
  if p ? 'sqft' then o.sqft := nullif(regexp_replace(coalesce(p->>'sqft', ''), '[^0-9]', '', 'g'), '')::integer; end if;
  if p ? 'arv' then
    c := nullif(regexp_replace(coalesce(p->>'arv', ''), '[^0-9.]', '', 'g'), '')::numeric;
    if c is null or c <= 0 then return jsonb_build_object('ok', false, 'reason', 'arv is the after-repair value in dollars'); end if;
    if coalesce(btrim(coalesce(p->>'arv_basis', o.arv_basis)), '') = '' then return jsonb_build_object('ok', false, 'reason', 'say how you got the value (arv_basis): which sales, which sources'); end if;
    if jsonb_typeof(coalesce(p->'comps', o.comps)) <> 'array' or jsonb_array_length(coalesce(p->'comps', o.comps)) = 0 then
      return jsonb_build_object('ok', false, 'reason', 'send the comps with the value: address, sold_price, sold_date, sqft, distance, url, note');
    end if;
    -- 0268: prices worked from another value do not stand; Muse sends them again with the new one
    if o.arv is distinct from c and not (p ? 'call_prices') then o.call_prices := null; o.call_prices_by := null; o.call_prices_at := null; end if;
    o.arv := c; o.valued_by := coalesce(p_agent, 'agent'); o.valued_at := now_;
  end if;
  if p ? 'arv_basis' then o.arv_basis := nullif(btrim(p->>'arv_basis'), ''); end if;
  if p ? 'comps' then
    if jsonb_typeof(p->'comps') <> 'array' then return jsonb_build_object('ok', false, 'reason', 'comps is a list'); end if;
    o.comps := p->'comps';
  end if;

  -- 0268: the street look and the prices for the call are Muse's; the server only checks them
  if p ? 'street' or p ? 'call_prices' then
    txt := public.text_offer_call_prices_why(o.arv, o.sqft, coalesce(p->'street', o.street), coalesce(p->'call_prices', o.call_prices));
    if txt is not null then return jsonb_build_object('ok', false, 'reason', txt); end if;
    o.street := coalesce(p->'street', o.street);
    if p ? 'call_prices' then o.call_prices := p->'call_prices'; o.call_prices_by := coalesce(p_agent, 'agent'); o.call_prices_at := now_; end if;
  end if;

  -- Colin asked something: the answer goes back to him with the number
  if nullif(btrim(coalesce(p->>'answer', '')), '') is not null then
    if o.colin_said is distinct from 'ask' then return jsonb_build_object('ok', false, 'reason', 'Colin has not asked anything on this offer'); end if;
    o.rounds := o.rounds || jsonb_build_object('at', now_, 'what', 'answered', 'colin_asked', o.colin_note, 'answer', btrim(p->>'answer'));
    o.ask_note := 'You asked: ' || coalesce(o.colin_note, '') || ' Muse: ' || btrim(p->>'answer');
    o.colin_said := null; o.colin_note := null; o.asked_at := now_; o.colin_pinged_at := null; o.colin_reminded_at := null;
  end if;

  -- the seller's answer to the number
  if p ? 'response' then
    resp := lower(btrim(coalesce(p->>'response', '')));
    if resp not in ('accepted', 'counter', 'no') then return jsonb_build_object('ok', false, 'reason', 'response is accepted, counter or no'); end if;
    if o.ok_at is null then return jsonb_build_object('ok', false, 'reason', 'no number has been OK''d and texted yet: there is nothing to answer'); end if;
    if coalesce(btrim(p->>'response_words'), '') = '' then return jsonb_build_object('ok', false, 'reason', 'send what they wrote (response_words)'); end if;
    o.response := resp; o.response_words := btrim(p->>'response_words'); o.response_at := now_;
    if resp = 'counter' then
      c := nullif(regexp_replace(coalesce(p->>'counter_number', ''), '[^0-9.]', '', 'g'), '')::numeric;
      if c is null or c <= 0 then return jsonb_build_object('ok', false, 'reason', 'a counter needs counter_number, in dollars'); end if;
      o.counter_number := c;
      -- every new figure is Colin's: their counter when it is inside the most, else the most itself
      o.ask_kind := 'counter'; o.ask_number := least(c, coalesce(o.mao, o.number_top)); o.asked_at := now_; o.colin_pinged_at := null; o.colin_reminded_at := null; o.colin_said := null;
      o.ask_note := 'They countered ' || public.text_money(c) || ' to our ' || public.text_money(o.ok_number) || ': "' || left(o.response_words, 300) || '". '
                 || case when coalesce(o.mao, o.number_top) is null then 'There is no top on this offer.'
                         when c <= coalesce(o.mao, o.number_top) then 'That is inside the most the rule allows (' || public.text_money(coalesce(o.mao, o.number_top)) || ').'
                         else 'That is above the most the rule allows (' || public.text_money(coalesce(o.mao, o.number_top)) || '); the figure here is the most.' end;
      o.rounds := o.rounds || jsonb_build_object('at', now_, 'what', 'counter', 'their', c, 'ours', o.ok_number, 'asked', o.ask_number);
    elsif resp = 'accepted' then
      o.accepted_number := o.ok_number; o.accepted_at := now_;
      o.rounds := o.rounds || jsonb_build_object('at', now_, 'what', 'accepted', 'number', o.ok_number);
    else
      o.rounds := o.rounds || jsonb_build_object('at', now_, 'what', 'no', 'number', o.ok_number);
    end if;
  end if;

  update public.text_offers t set need = o.need, their_number = o.their_number, their_words = o.their_words, flexible = o.flexible, timeline = o.timeline,
         signers = o.signers, seller_email = o.seller_email, occupancy = o.occupancy, phone = o.phone,
         condition_asked_at = o.condition_asked_at, condition_words = o.condition_words, repair_items = o.repair_items, repair_level = o.repair_level,
         sqft = o.sqft, arv = o.arv, arv_basis = o.arv_basis, comps = o.comps, valued_by = o.valued_by, valued_at = o.valued_at,
         property_kind = o.property_kind, street = o.street, call_prices = o.call_prices, call_prices_by = o.call_prices_by, call_prices_at = o.call_prices_at,
         ask_kind = o.ask_kind, ask_number = o.ask_number, ask_note = o.ask_note, asked_at = o.asked_at, colin_pinged_at = o.colin_pinged_at,
         colin_reminded_at = o.colin_reminded_at, colin_said = o.colin_said, colin_note = o.colin_note,
         response = o.response, response_words = o.response_words, response_at = o.response_at, counter_number = o.counter_number,
         accepted_number = o.accepted_number, accepted_at = o.accepted_at, rounds = o.rounds, updated_at = now_
   where t.id = o.id;
  perform public.text_offer_refresh(o.id, now_);
  select * into o from public.text_offers where id = o.id;
  return jsonb_build_object('ok', true, 'offer', public.agent_offer_row(o, now_));
end $function$;


-- 0345: Colin is told of every figure Grok approves, as he is of the rule's
CREATE OR REPLACE FUNCTION public.text_offer_ping_claim(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare out jsonb := '[]'::jsonb; o public.text_offers; v jsonb; l public.leads;
begin
  if public.in_quiet_hours(p_now) then return out; end if;
  for o in select * from public.text_offers where status = 'open' order by asked_at nulls last for update skip locked loop
    v := public.text_offer_view(o, p_now);
    select * into l from public.leads where id = o.lead_id;
    if o.ok_by in ('rule', 'grok') and o.ok_at is not null and o.auto_told_at is null then
      update public.text_offers set auto_told_at = p_now where id = o.id;
      out := out || jsonb_build_object('kind', 'auto', 'offer_id', o.id, 'lead_id', o.lead_id, 'address', l.property_address, 'owner_name', l.owner_name,
        'number', o.ok_number, 'by', o.ok_by, 'inside', o.number_inside, 'ask_kind', o.ask_kind, 'note', case when o.ok_by = 'grok' then o.colin_note else o.ask_note end, 'arv', o.arv, 'repairs', o.repairs, 'repairs_basis', o.repairs_basis,
        'most', o.mao, 'their_number', o.their_number, 'sold_comps', public.text_offer_comp_count(o.comps));
    elsif v->>'step' = 'colin' and o.colin_pinged_at is null then
      update public.text_offers set colin_pinged_at = p_now where id = o.id;
      out := out || jsonb_build_object('kind', 'ask', 'offer_id', o.id, 'lead_id', o.lead_id, 'address', l.property_address, 'owner_name', l.owner_name,
        'number', o.ask_number, 'ask_kind', o.ask_kind, 'note', o.ask_note, 'arv', o.arv, 'repairs', o.repairs, 'repairs_basis', o.repairs_basis,
        'most', o.mao, 'their_number', o.their_number, 'sold_comps', public.text_offer_comp_count(o.comps));
    elsif v->>'step' = 'colin' and (v->>'late')::boolean and o.colin_reminded_at is null then
      update public.text_offers set colin_reminded_at = p_now where id = o.id;
      out := out || jsonb_build_object('kind', 'reminder', 'offer_id', o.id, 'lead_id', o.lead_id, 'address', l.property_address, 'owner_name', l.owner_name, 'number', o.ask_number);
    elsif v->>'step' = 'written_offer' and o.written_pinged_at is null then
      update public.text_offers set written_pinged_at = p_now where id = o.id;
      out := out || jsonb_build_object('kind', 'written', 'offer_id', o.id, 'lead_id', o.lead_id, 'address', l.property_address, 'owner_name', l.owner_name,
        'number', o.accepted_number, 'signers', o.signers, 'seller_email', o.seller_email);
    end if;
  end loop;
  return out;
end $function$;


CREATE OR REPLACE FUNCTION public.agent_offer_row(o text_offers, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object('offer_id', o.id, 'lead_id', o.lead_id, 'owner_name', l.owner_name, 'address', l.property_address, 'city', l.municipality,
    'county', l.county, 'phone', o.phone, 'opened_at', o.opened_at, 'opened_by', o.opened_by, 'their_words_that_opened_it', o.trigger_text,
    'next', public.text_offer_view(o, p_now),
    'seller', jsonb_build_object('need', o.need, 'their_number', o.their_number, 'their_words', o.their_words, 'flexible', o.flexible,
      'timeline', o.timeline, 'signers', o.signers, 'seller_email', o.seller_email, 'occupancy', o.occupancy,
      'condition_asked_at', o.condition_asked_at, 'condition_words', o.condition_words, 'repair_items', o.repair_items, 'repair_level', o.repair_level),
    'comp', jsonb_build_object('arv', o.arv, 'basis', o.arv_basis, 'sold_comps', public.text_offer_comp_count(o.comps), 'sqft', o.sqft, 'due_at', o.comp_due_at, 'valued_at', o.valued_at,
      'street', o.street, 'call_prices', o.call_prices, 'call_prices_at', o.call_prices_at),
    'numbers', jsonb_build_object('repairs', o.repairs, 'repairs_basis', o.repairs_basis, 'offer', o.lao, 'most', o.mao, 'wholesale', o.wholesale,
      'asked_of_colin', o.ask_number, 'asked_at', o.asked_at, 'colin_said', o.colin_said, 'colin_note', o.colin_note,
      'ok_number', o.ok_number, 'ok_at', o.ok_at, 'figures_you_may_text', o.ok_numbers, 'approved_by', o.ok_by, 'assumes_inside', o.number_inside, 'top_for_a_counter', coalesce(o.mao, o.number_top)),
    'answer', jsonb_build_object('response', o.response, 'words', o.response_words, 'counter', o.counter_number, 'accepted', o.accepted_number, 'accepted_at', o.accepted_at))
    from public.leads l where l.id = o.lead_id
$function$;


CREATE OR REPLACE FUNCTION public.agent_offer_worklist(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with rows as (select public.agent_offer_row(o, p_now) as j from public.text_offers o where o.status = 'open')
  select jsonb_build_object(
    'now', p_now,
    'yours', coalesce((select jsonb_agg(j order by (j->'next'->>'late')::boolean desc, j->'next'->>'due_at') from rows where j->'next'->>'who' = 'muse'), '[]'::jsonb),
    'waiting_on_grok', coalesce((select jsonb_agg(j order by j->'next'->>'due_at') from rows where j->'next'->>'who' = 'grok'), '[]'::jsonb),
    'waiting_on_colin', coalesce((select jsonb_agg(j order by j->'next'->>'due_at') from rows where j->'next'->>'who' = 'colin'), '[]'::jsonb),
    'waiting_on_the_seller', coalesce((select jsonb_agg(j order by j->'next'->>'due_at') from rows where j->'next'->>'who' = 'seller'), '[]'::jsonb),
    'with_a_caller', coalesce((select jsonb_agg(j) from rows where j->'next'->>'who' = 'caller'), '[]'::jsonb),
    'call_tasks_nobody_dialed', public.text_offer_calls_not_dialed(p_now),
    'rule', (select jsonb_build_object('offer', round(r.lao_pct * 100)::text || '% of the after-repair value minus repairs, to the nearest ' || public.text_money(r.round_to),
               'most', round(r.mao_pct * 100)::text || '% of the value minus repairs: a counter above it is not taken',
               'repair_items', r.items, 'repairs_by_the_square_foot', r.per_ft, 'sold_comps_needed', r.min_comps,
               'figures_without_a_tap', coalesce(r.auto_ok, false) or coalesce(r.grok_ok, false), 'grok_approves', coalesce(r.grok_ok, false),
               'colin', case when coalesce(r.grok_ok, false)
                 then 'Colin 2026-12-01: "grok is allowed to approve offers to muse to send out, muse has to get the offer from grok". A figure reaches a text only when Grok approved it (offer_approve, steps approve and propose) or Colin did. Muse texts the figure the step send_number names and no other: the door refuses every other figure, so never work one out yourself. A seller who asked for a number gets one without the condition question first, said as depending on the inside. A card that is Colin''s to price goes to his phone. Colin sends the written offer; no agent does.'
                 when coalesce(r.auto_ok, false)
                 then 'Colin 2026-11-16: "Let Muse make offers." The server OKs the rule''s own figure by itself (the offer, the seller''s own number under it, a counter up to the most), and your step becomes send_number. You still text only a figure in figures_you_may_text: the door refuses any other, so never work one out yourself. A card Colin passed on or asked about stays his. Colin sends the written offer; you never do.'
                 else 'Every figure is Colin''s to OK before it is texted. The door refuses any other dollar figure. Colin sends the written offer; you never do.' end)
               from public.text_offer_rules r where r.id = 1))
$function$;


CREATE OR REPLACE FUNCTION public.agent_live_work(p_now timestamp with time zone DEFAULT now(), p_who text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
           'county', t.county, 'caller', public.room_name(public.card_caller(t.lead_id)::text), 'said_yes_at', t.since, 'their_words', left(t.trigger_text, 300), 'late', t.late, 'claimed_by', t.claimed_by,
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
end $function$;

