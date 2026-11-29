-- 0335: on Saturdays and Sundays every seller's call rings the weekend caller, and the card is his.
--
-- Colin 2026-11-29, after the count showed Saturday is the biggest day for sellers calling back (29 of 83 calls in
-- five weeks) and that 12 weekend calls on Thalia's cards had rung nobody at work (she is off every Saturday and
-- Sunday): "We need to make it so Tyler gets all the calls on Saturdays and sundays ... make it so all calls his or
-- thalias ring him and he can see the cards."
--
-- A card has one owner end to end and the other caller cannot see it (0249), so "he can see the cards" is done the
-- only way that rule allows: the card MOVES to him (card_move, the same move as Colin's card_reassign) when the call
-- comes in, and it stays his. The seller talked to Tyler; Tyler keeps the seller.
--
--   * weekend_call_cover(at): the weekend caller (campaign_control.weekend_text_caller, the same setting the weekend
--     texts use), on a Saturday or a Sunday, unless that caller is marked off that day.
--   * inbound_call_ring_who: the old who-to-ring answer, read only, with one new first rule: a call on either caller's
--     card rings the cover alone. Colin's own cards still ring Colin. The seller gets the full ring (staffed) from
--     8 AM to 9 PM on those days, not the 15 seconds given when nobody is inside their hours.
--   * inbound_call_ring: what the phone server and the phone assistant call. It asks the reader, and when the call is
--     happening now and the card is the other caller's, moves the card. A failure there never fails the ring.
-- To stop it: set campaign_control.weekend_text_caller to null (that also lifts the weekend-texts rule, 0278), or
-- mark the weekend caller off for the day.

create or replace function public.weekend_call_cover(p_at timestamptz default now()) returns text
language sql stable security definer set search_path to 'public' as $$
  select case when extract(isodow from p_at at time zone 'America/Chicago') in (6, 7) then
    (select cc.weekend_text_caller::text from public.campaign_control cc
      where cc.id = 1 and cc.weekend_text_caller is not null
        and cc.weekend_text_caller::text in ('thalia', 'adil')
        and not public.caller_is_off(cc.weekend_text_caller::public.team_person, (p_at at time zone 'America/Chicago')::date)) end
$$;
revoke all on function public.weekend_call_cover(timestamptz) from public, anon;
grant execute on function public.weekend_call_cover(timestamptz) to authenticated, service_role;

CREATE OR REPLACE FUNCTION public.inbound_call_ring_who(p_digits text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with d as (select right(regexp_replace(coalesce(p_digits, ''), '\D', '', 'g'), 10) as ph),
  last_dialer as (
    select case lower(e.by) when 'tyler' then 'adil' else lower(e.by) end as who from public.belt_events e, d
     where e.event = 'human_call_started' and e.at > p_at - interval '60 minutes' and e.at <= p_at
       and right(regexp_replace(coalesce(e.payload->>'phone', ''), '\D', '', 'g'), 10) = d.ph and d.ph <> ''
       and lower(e.by) in ('thalia', 'adil', 'tyler', 'colin')
     order by e.at desc limit 1),
  card as (
    select l.id, l.owner_name, l.property_address, l.municipality, coalesce(l.locked_to::text, public.card_caller(l.id)::text) as who
      from public.contacts c join public.leads l on l.id = c.lead_id, d
     where c.kind = 'phone' and c.value_normalized = d.ph and d.ph <> ''
     order by (l.locked_to is not null) desc, l.locked_at desc nulls last limit 1),
  locked as (select who from card where who in ('thalia', 'adil', 'colin')),
  -- 0335: on a Saturday or a Sunday a call on either caller's card rings the weekend caller (Colin 2026-11-29)
  cover as (select public.weekend_call_cover(p_at) as who),
  covered as (select (select who from cover) is not null and (select who from locked) in ('thalia', 'adil') as yes),
  shift as (select public.on_shift_person(p_at)::text as who,
                   extract(isodow from p_at at time zone 'America/Chicago') between 1 and 5
                   and (p_at at time zone 'America/Chicago')::time >= time '16:00' and (p_at at time zone 'America/Chicago')::time < time '18:00' as power_hour),
  ring as (
    select case
      when (select yes from covered) then array[(select who from cover)]
      when (select who from last_dialer) is not null and (select who from locked) is distinct from 'colin' then array[(select who from last_dialer)]
      when (select who from locked) is not null then array[(select who from locked)]
      when (select power_hour from shift) then array['thalia', 'adil']
      when (select who from shift) = 'colin' then array['colin', 'thalia', 'adil']
      else array[(select who from shift)] end as who)
  select jsonb_build_object(
    'ring', to_jsonb((select who from ring)),
    'return_call', (select who from last_dialer) is not null and (select who from locked) is distinct from 'colin',
    'locked_to', (select who from locked),
    'dialed_by', (select who from last_dialer),
    -- 0316: a return call means someone was just dialing; otherwise a caller inside their hours
    'staffed', (select who from last_dialer) is not null or public.callers_working(p_at)
               -- 0335: the weekend caller takes every weekend call, so the seller gets the full ring from 8 AM to 9 PM
               or ((select who from cover) is not null and (p_at at time zone 'America/Chicago')::time >= time '08:00'
                   and (p_at at time zone 'America/Chicago')::time < time '21:00'),
    'cover', case when (select yes from covered) then (select who from cover) end,
    'cover_for', case when (select yes from covered) and (select who from locked) is distinct from (select who from cover) then (select who from locked) end,
    'whatsapp', (select coalesce(jsonb_object_agg(m.person::text, m.alert_whatsapp), '{}'::jsonb)
                   from public.team_members m where m.person::text in (select unnest(r.who) from ring r) and m.alert_whatsapp is not null),
    'card', (select jsonb_build_object('lead_id', c.id, 'owner_name', c.owner_name, 'address', c.property_address, 'municipality', c.municipality,
                                       'lang', public.phone_lang(p_digits)) from card c))
$function$;


create or replace function public.inbound_call_ring(p_digits text, p_at timestamptz default now()) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r jsonb := public.inbound_call_ring_who(p_digits, p_at);
        v_lead uuid := nullif(r->'card'->>'lead_id', '')::uuid; moved jsonb;
        nm_was text; nm_now text;
begin
  -- only a call that is happening now moves a card: a question about another moment (a test, a look back) reads only
  if r->>'cover_for' is not null and v_lead is not null and abs(extract(epoch from (now() - p_at))) < 300 then
    begin
      select split_part(m.display_name, ' ', 1) into nm_was from public.team_members m where m.person::text = r->>'cover_for';
      select split_part(m.display_name, ' ', 1) into nm_now from public.team_members m where m.person::text = r->>'cover';
      moved := public.card_move(v_lead, (r->>'cover')::public.team_person,
                 'the seller called on a weekend: ' || coalesce(nm_was, r->>'cover_for') || ' is off, so the call rang ' || coalesce(nm_now, r->>'cover'), 'weekend_calls');
      r := r || jsonb_build_object('moved', coalesce((moved->>'ok')::boolean, false));
    exception when others then
      r := r || jsonb_build_object('moved', false);      -- the call still rings; the card can be moved by hand
    end;
  end if;
  return r;
end $$;

revoke all on function public.inbound_call_ring_who(text, timestamptz) from public, anon;
grant execute on function public.inbound_call_ring_who(text, timestamptz) to service_role;
grant execute on function public.inbound_call_ring(text, timestamptz) to service_role;
