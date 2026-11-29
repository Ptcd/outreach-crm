-- 0337: one caller has the phone each day. Monday to Friday every seller's call rings Thalia; Saturday and Sunday,
-- Tyler. Whoever it rings gets the card.
--
-- Colin 2026-11-29, after his test call to Tyler worked: "Monday to Friday all day all calls to thalia and sat sun all
-- calls to adil then if a call comes in they see that card no matter what". 0335 did this for weekends only.
--
--   * campaign_control.weekday_call_caller (new, 'thalia') and weekend_text_caller ('adil', the weekend texts' own
--     setting) name the two. call_cover(at) is the one for that Central day, or nobody when that caller is marked off
--     for the day: then the other caller has the phone, and when both are off the old rules decide.
--   * A call on either caller's card rings the day's caller alone, and when the call is happening now the card MOVES
--     to them (inbound_call_ring, unchanged from 0335). A card has one owner and the other caller cannot see it
--     (0249), so "they see that card no matter what" is the move, and the card stays theirs.
--   * A number on no card rings the day's caller too, from 8 AM to 9 PM; outside those hours the old shift rule.
--   * Every seller gets the full 45-second ring from 8 AM to 9 PM, every day.
-- Two things stay as they were, on purpose:
--   * a seller ringing back within the hour of a caller dialing them reaches that caller (a conversation in progress
--     is not handed to someone who was not in it), and that card does not move;
--   * a card locked to Colin rings Colin.

alter table public.campaign_control add column if not exists weekday_call_caller public.team_person default 'thalia';
update public.campaign_control set weekday_call_caller = 'thalia' where id = 1 and weekday_call_caller is null;

create or replace function public.call_cover(p_at timestamptz default now()) returns text
language sql stable security definer set search_path to 'public' as $$
  with d as (select (p_at at time zone 'America/Chicago')::date as day, extract(isodow from p_at at time zone 'America/Chicago') in (6, 7) as weekend),
  pick as (select case when d.weekend then cc.weekend_text_caller else cc.weekday_call_caller end as who
             from public.campaign_control cc, d where cc.id = 1),
  other as (select case p.who::text when 'thalia' then 'adil' when 'adil' then 'thalia' end::public.team_person as who from pick p)
  select case
    when p.who is null or p.who::text not in ('thalia', 'adil') then null
    when not public.caller_is_off(p.who, d.day) then p.who::text
    -- the day's caller is marked off: the other caller has the phone that day, unless off too
    when not public.caller_is_off(o.who, d.day) then o.who::text
  end
  from pick p, other o, d
$$;
revoke all on function public.call_cover(timestamptz) from public, anon;
grant execute on function public.call_cover(timestamptz) to authenticated, service_role;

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
  -- 0337: one caller has the phone each day (Colin 2026-11-29: "Monday to Friday all day all calls to thalia and sat
  -- sun all calls to adil"). A seller ringing back the caller who dialed them in the last hour still reaches that caller.
  cover as (select public.call_cover(p_at) as who),
  returning_call as (select (select who from last_dialer) is not null and (select who from locked) is distinct from 'colin' as yes),
  open_hours as (select (p_at at time zone 'America/Chicago')::time >= time '08:00' and (p_at at time zone 'America/Chicago')::time < time '21:00' as yes),
  covered as (select (select who from cover) is not null and (select who from locked) in ('thalia', 'adil') and not (select yes from returning_call) as yes),
  shift as (select public.on_shift_person(p_at)::text as who,
                   extract(isodow from p_at at time zone 'America/Chicago') between 1 and 5
                   and (p_at at time zone 'America/Chicago')::time >= time '16:00' and (p_at at time zone 'America/Chicago')::time < time '18:00' as power_hour),
  ring as (
    select case
      when (select yes from covered) then array[(select who from cover)]
      when (select who from last_dialer) is not null and (select who from locked) is distinct from 'colin' then array[(select who from last_dialer)]
      when (select who from locked) is not null then array[(select who from locked)]
      -- a number on no card, or on a card nobody holds: the day's caller, in the hours a seller gets the full ring
      when (select who from cover) is not null and (select yes from open_hours) then array[(select who from cover)]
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
               -- the day's caller takes every call, so the seller gets the full ring from 8 AM to 9 PM (0335, 0337)
               or ((select who from cover) is not null and (select yes from open_hours)),
    'cover', case when (select yes from covered) then (select who from cover) end,
    'cover_for', case when (select yes from covered) and (select who from locked) is distinct from (select who from cover) then (select who from locked) end,
    'whatsapp', (select coalesce(jsonb_object_agg(m.person::text, m.alert_whatsapp), '{}'::jsonb)
                   from public.team_members m where m.person::text in (select unnest(r.who) from ring r) and m.alert_whatsapp is not null),
    'card', (select jsonb_build_object('lead_id', c.id, 'owner_name', c.owner_name, 'address', c.property_address, 'municipality', c.municipality,
                                       'lang', public.phone_lang(p_digits)) from card c))
$function$;

CREATE OR REPLACE FUNCTION public.inbound_call_ring(p_digits text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
                 'the seller called on a ' || btrim(to_char(p_at at time zone 'America/Chicago', 'Day')) || ', and that day''s calls ring ' || coalesce(nm_now, r->>'cover') || ' (it was ' || coalesce(nm_was, r->>'cover_for') || '''s card)', 'weekend_calls');
      r := r || jsonb_build_object('moved', coalesce((moved->>'ok')::boolean, false));
    exception when others then
      r := r || jsonb_build_object('moved', false);      -- the call still rings; the card can be moved by hand
    end;
  end if;
  return r;
end $function$;


drop function if exists public.weekend_call_cover(timestamptz);
