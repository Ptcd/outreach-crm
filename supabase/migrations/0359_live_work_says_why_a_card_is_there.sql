-- 0359: live_work says why a card is there, and said_yes_at is only a seller's yes.
--
-- Since 0349 (2026-12-02) the morning job power_list_briefs_want asks Grok for a story on the first ten cards of each
-- caller's list, and live_work listed each with 'said_yes_at' = the time the story was asked (coalesce of the offer's
-- opened_at and call_briefs.wanted_at). Seven cards read "said yes at 4:50 AM" on 2026-12-08 with no seller words
-- (desk 843), and Muse held comps all week on what it called false-yes stamps. Nothing wrote a yes: the field was
-- named for the one reason a card used to be there. Now said_yes_at is set only for an offer opened on a yes,
-- why_here names the reason, and asked_at keeps the time.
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
    select o.lead_id, o.opened_at, o.trigger, o.trigger_text, public.text_offer_view(o, p_now) as v
      from public.text_offers o where o.status = 'open' and o.trigger in ('yes_to_selling', 'caller_asked', 'asked_number')
  ), w as (
    select l.id as lead_id, l.owner_name, l.property_address, l.municipality, l.county,
           coalesce(y.opened_at, b.wanted_at) as since, y.trigger as offer_trigger, y.trigger_text,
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
           'county', t.county, 'caller', public.room_name(public.card_caller(t.lead_id)::text), 'said_yes_at', case when t.offer_trigger = 'yes_to_selling' then t.since end,
           -- 0359: a card is here for one of four reasons, and only one is a seller's yes
           'why_here', case t.offer_trigger when 'yes_to_selling' then 'the seller said yes'
                                            when 'asked_number' then 'the seller asked for a number'
                                            when 'caller_asked' then 'the caller asked for comps from the card'
                                            else 'a story asked for a card on the caller''s list or a booked call (no seller yes)' end,
           'asked_at', t.since,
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
           || ': a seller said yes, a seller asked for a number, a caller asked for comps from the card, a story was asked for a card on a caller''s list, '
           || 'or a number for a text is waiting for approval (offer_approve). why_here says which: said_yes_at is set only on a seller''s yes, never on a story asked for the call list. A caller cannot give a number until you are done. '
           || 'Call live_work, read the packet, and work the cards before anything else in this run, the newest first.',
    'packet', body, 'cards', cards);
end $function$;
