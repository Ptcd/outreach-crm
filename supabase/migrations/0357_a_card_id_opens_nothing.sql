-- 0357: a card's id opens nothing for the other caller, and neither does an old help line.
--
-- Colin 2026-12-05, after Tyler sent him a picture of 1719 S 2nd St (Thalia's card since Nov 30): "Fix your logic why
-- the fuck can he see anything about her card and vice versa". The picture was from Nov 17, when the card was his, and
-- no table gives a caller a row of the other caller's card. But the read rules (0249, 0250) cover tables, and a
-- handful of server functions run above them and never asked whose card it was:
--   card_interests(card)      the people on the card and every phone, and "other cards" of the same person
--   belt_card(card)           the belt line, with the seller's last text in it
--   card_links(card)          linked cards, with owner and address
--   call_facts_plain(card)    what the seller said on the first call
--   text_offers_for_colin()   every open text offer, both callers' cards, to any login on the team
--   voice_match_card(address) an address to a card id and owner name
--   new_caller / card_from_text   handed back the id of the other caller's card for a phone number
--   lock_card_to(card, person)    would lock an unlocked card assigned to the other caller
-- None is reachable from a screen without the card's id, and the card page shows nothing for a card that is not
-- yours; an old alert or a saved link carries the id. Each now answers nothing (or refuses) for a card that
-- card_not_yours() says is not the login's.
--
-- And the help line (0263): a caller reads what was written to them by name. Grok's notes to Tyler about 1719 S 2nd St
-- (prices, the seller's story) stayed in his thread after the card moved. A line now carries the cards its
-- addresses name (room_line_cards, written when the line is), and a line somebody else wrote is hidden from a caller
-- when an address in it belongs only to cards that caller may not see. Their own lines stay.


CREATE OR REPLACE FUNCTION public.belt_card(p_lead_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'belt', l.belt, 'label', public.belt_label(l.belt), 'step', l.belt_step, 'steps', public.belt_max_step(l.belt),
    'next_stop_at', l.next_stop_at, 'next_stop_who', l.next_stop_who, 'next_stop_say', l.next_stop_say,
    'named_date', l.named_date, 'named_event', l.named_event, 'unanswered', l.unanswered_count, 'elderly_or_ill', l.elderly_or_ill, 'grief', l.grief,
    'line', case when l.belt is null then 'Not on a belt yet'
                 else concat_ws(' · ', 'On belt: ' || public.belt_label(l.belt),
                        case when l.belt_step > 0 and public.belt_max_step(l.belt) > 0 then format('stop %s of %s', l.belt_step, public.belt_max_step(l.belt)) end,
                        case when l.next_stop_at is null then (case when l.belt in ('dead', 'dnc', 'too_high_or_listed', 'cold_texts') or (l.belt = 'dormant' and l.dormant_round >= 3) then 'resting: no next stop' else 'NO NEXT STOP' end)
                             else 'next: ' || (case l.next_stop_who when 'auto_text' then 'a text goes on its own' when 'draft_text' then 'a draft for Colin''s tap'
                                                when 'thalia_call' then 'Thalia calls' when 'colin_call' then 'Colin calls' else 'Colin visits' end)
                                  || ' ' || to_char(l.next_stop_at at time zone 'America/Chicago', 'Dy Mon FMDD FMHH12:MI AM') end,
                        case when l.next_stop_say is not null then 'say: "' || l.next_stop_say || '"' end) end,
    'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'event', e.event, 'from_belt', e.from_belt, 'to_belt', e.to_belt, 'step', e.step,
                                                             'outcome', e.payload->>'outcome', 'by', e.by) order by e.at desc)
                          from (select * from public.belt_events x where x.lead_id = l.id order by x.at desc limit 3) e), '[]'::jsonb))
    from public.leads l where l.id = p_lead_id and public.card_not_yours(l.id) is null
$function$;

CREATE OR REPLACE FUNCTION public.card_interests(p_lead uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
      'interest_id', i.id, 'person_id', pe.id, 'name', pe.name, 'kind', pe.kind, 'role', i.role,
      'status', case when pe.status <> 'active' then pe.status else i.status end, 'status_reason', coalesce(i.status_reason, pe.status_reason),
      'mailing', jsonb_strip_nulls(jsonb_build_object('street', pe.mailing_street, 'city', pe.mailing_city, 'state', pe.mailing_state, 'zip', pe.mailing_zip)),
      'notes', i.notes,
      'phones', (select jsonb_agg(jsonb_build_object('phone', c.value_normalized, 'type', c.line_type,
                    'textable', c.status::text = 'ok' and not c.dnc_app and not c.suppressed and not c.dnc_vendor and c.dnc_scrub <> 'dnc'
                                and public.agent_phone_ok(c.value_normalized, c.line_type) and public.phone_person_block(c.value_normalized) is null,
                    'status', c.status, 'shared_with', (select jsonb_agg(distinct p2.name) from public.contacts c2 join public.people p2 on p2.id = c2.person_id
                                                          where c2.lead_id = i.lead_id and c2.value_normalized = c.value_normalized and c2.person_id <> pe.id))
                  order by c.created_at)
                   from public.contacts c where c.lead_id = i.lead_id and c.person_id = pe.id and c.kind = 'phone'),
      'other_cards', (select jsonb_agg(jsonb_build_object('lead_id', l2.id, 'address', l2.property_address, 'role', i2.role, 'stage', l2.stage))
                        from public.interests i2 join public.leads l2 on l2.id = i2.lead_id where i2.person_id = pe.id and i2.lead_id <> i.lead_id and public.card_not_yours(l2.id) is null))
    order by (i.status = 'active' and pe.status = 'active') desc,
             array_position(array['personal_representative', 'special_administrator', 'owner_of_record', 'co_owner', 'trustee', 'heir', 'spouse', 'occupant', 'other'], i.role)), '[]'::jsonb)
    from public.interests i join public.people pe on pe.id = i.person_id where i.lead_id = p_lead and public.card_not_yours(p_lead) is null
$function$;

CREATE OR REPLACE FUNCTION public.card_links(p_lead uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('lead_id', o.id, 'owner_name', o.owner_name, 'address', o.property_address, 'stage', o.stage,
           'kind', x.kind, 'note', x.note) order by x.created_at), '[]'::jsonb)
    from (select k.other_id as oid, k.kind, k.note, k.created_at from public.lead_links k where k.lead_id = p_lead
          union all
          select k.lead_id, k.kind, k.note, k.created_at from public.lead_links k where k.other_id = p_lead) x
    join public.leads o on o.id = x.oid
   where public.card_not_yours(p_lead) is null and public.card_not_yours(o.id) is null
$function$;

CREATE OR REPLACE FUNCTION public.call_facts_plain(p_lead_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_object_agg(e.key, x.line) filter (where x.line <> ''), '{}'::jsonb)
    from public.leads l, jsonb_each(coalesce(l.call_facts, '{}'::jsonb)) e,
         lateral (select btrim(concat_ws('; ',
                    nullif((select string_agg(replace(c, '_', ' '), ', ') from jsonb_array_elements_text(case when jsonb_typeof(e.value->'value'->'choices') = 'array' then e.value->'value'->'choices' else '[]'::jsonb end) c), ''),
                    nullif(btrim(coalesce(e.value->'value'->>'text', '')), ''),
                    nullif(btrim(coalesce(e.value->'value'->>'number', '')), ''))) as line) x
   where l.id = p_lead_id and public.card_not_yours(l.id) is null and e.key not in ('lane', 'next_step')
$function$;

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
        from public.text_offers o where o.status = 'open' and public.card_not_yours(o.lead_id) is null) x);
end $function$;

CREATE OR REPLACE FUNCTION public.voice_match_card(p_address text, p_municipality text DEFAULT NULL::text)
 RETURNS TABLE(lead_id uuid, owner_name text, property_address text, municipality text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with k as (
    select regexp_replace(public.voice_address_key(p_address), '^([a-z]?[0-9]+[a-z]?)\s+.*$', '\1') as num,
           split_part(regexp_replace(public.voice_address_key(p_address), '^[a-z]?[0-9]+[a-z]?\s+', ''), ' ', 1) as street,
           public.voice_address_key(p_municipality) as town)
  select l.id, l.owner_name, l.property_address, l.municipality
    from public.leads l, k
   where k.num <> '' and k.num ~ '[0-9]'
     and public.voice_address_key(l.property_address) like k.num || ' %'
     and (k.street = '' or public.voice_address_key(l.property_address) like '% ' || left(k.street, 4) || '%')
     and (k.town is null or k.town = '' or public.voice_address_key(l.municipality) like '%' || regexp_replace(k.town, '^(city|town|village) of ', '') || '%')
     and l.stage not in ('dnc')
     and public.card_not_yours(l.id) is null
   order by (l.locked_to is not null) desc, l.updated_at desc
   limit 5
$function$;

CREATE OR REPLACE FUNCTION public.new_caller(p_phone text, p_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare d text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10); lid uuid; nm text;
begin
  if not public.is_team() then raise exception 'team only'; end if;
  if d !~ '^[0-9]{10}$' then return jsonb_build_object('ok', false, 'reason', 'Type the full 10-digit number for a new caller.'); end if;
  select c.lead_id into lid from public.contacts c where c.kind = 'phone' and c.value_normalized = d
   order by (public.card_not_yours(c.lead_id) is null) desc, c.created_at limit 1;
  if lid is not null and public.card_not_yours(lid) is not null then
    return jsonb_build_object('ok', false, 'reason', 'That number is already on another caller''s card.');
  end if;
  if lid is not null then return jsonb_build_object('ok', true, 'lead_id', lid, 'existing', true); end if;
  nm := coalesce(nullif(btrim(coalesce(p_name, '')), ''),
                 format('New caller (%s) %s-%s', substr(d, 1, 3), substr(d, 4, 3), substr(d, 7)));
  insert into public.leads (owner_name, stage, next_action, notes)
  values (nm, 'colin_call', 'Find out which property and who they are', 'Created from an inbound call.')
  returning id into lid;
  insert into public.contacts (lead_id, kind, value, value_normalized, person_name, source, line_type)
  values (lid, 'phone', d, d, nullif(btrim(coalesce(p_name, '')), ''), 'inbound_call', 'unknown');
  return jsonb_build_object('ok', true, 'lead_id', lid, 'existing', false);
end $function$;

CREATE OR REPLACE FUNCTION public.card_from_text(p_draft uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare d public.reply_drafts; lid uuid; nm text; existing boolean := true;
begin
  if not public.is_team() then raise exception 'team only'; end if;
  select * into d from public.reply_drafts where id = p_draft;
  if not found then return jsonb_build_object('ok', false, 'reason', 'That text is gone.'); end if;
  if d.phone10 !~ '^[0-9]{10}$' then return jsonb_build_object('ok', false, 'reason', 'No usable phone number on that text.'); end if;
  lid := d.lead_id;
  if lid is not null and public.card_not_yours(lid) is not null then return jsonb_build_object('ok', false, 'reason', 'That text is gone.'); end if;
  if lid is null then
    select c.lead_id into lid from public.contacts c
     where c.kind = 'phone' and c.value_normalized = d.phone10
     order by (public.card_not_yours(c.lead_id) is null) desc, c.created_at limit 1;
  end if;
  if lid is not null and public.card_not_yours(lid) is not null then
    -- the number is on the other caller's card: the text goes on that card, and this login is told only that
    update public.reply_drafts set lead_id = lid, updated_at = now() where phone10 = d.phone10 and lead_id is null;
    update public.twilio_inbound set lead_id = lid where from10 = d.phone10 and lead_id is null;
    return jsonb_build_object('ok', false, 'reason', 'That number is on another caller''s card. The text is on that card now.');
  end if;
  if lid is null then
    existing := false;
    nm := format('New texter (%s) %s-%s', substr(d.phone10, 1, 3), substr(d.phone10, 4, 3), substr(d.phone10, 7));
    insert into public.leads (owner_name, stage, next_action, notes)
    values (nm, 'colin_call', 'Find out who they are and which property',
            'Created from a text: ' || left(coalesce(d.inbound_body, ''), 400))
    returning id into lid;
    insert into public.contacts (lead_id, kind, value, value_normalized, source, line_type)
    values (lid, 'phone', d.phone10, d.phone10, 'inbound_text', 'unknown');
  end if;
  update public.reply_drafts set lead_id = lid, updated_at = now() where phone10 = d.phone10 and lead_id is null;
  update public.twilio_inbound set lead_id = lid where from10 = d.phone10 and lead_id is null;
  return jsonb_build_object('ok', true, 'lead_id', lid, 'existing', existing);
end $function$;

CREATE OR REPLACE FUNCTION public.lock_card_to(p_lead_id uuid, p_person team_person, p_why text DEFAULT NULL::text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n integer;
begin
  if p_person is null or p_person not in ('thalia', 'adil') then return false; end if;
  if public.card_not_yours(p_lead_id) is not null then return false; end if;
  update public.leads set locked_to = p_person, locked_at = now(), assigned_to = coalesce(assigned_to, p_person),
         notes = concat_ws(' | ', notes, to_char(now() at time zone 'America/Chicago', 'YYYY-MM-DD') || ' card locked to ' || initcap(p_person::text) || coalesce(' (' || p_why || ')', ''))
   where id = p_lead_id and locked_to is null;
  get diagnostics n = row_count;
  return n > 0;
end $function$;


-- ---------------------------------------------------------------------------------------------------------------
-- The help line: a line knows which cards its addresses name.

create table if not exists public.room_line_cards (
  message_id bigint not null references public.room_messages(id) on delete cascade,
  addr text not null,
  lead_id uuid not null references public.leads(id) on delete cascade,
  primary key (message_id, addr, lead_id)
);
alter table public.room_line_cards enable row level security;
revoke all on public.room_line_cards from public, anon, authenticated;

-- "1719 S 2nd", "420 Hilton", "N2441 Timothy Ln": a house number, an optional direction, the first word of the street.
create or replace function public.room_line_tag(p_ids bigint[])
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare n integer;
begin
  delete from public.room_line_cards where message_id = any (p_ids);
  insert into public.room_line_cards (message_id, addr, lead_id)
  select distinct c.id, c.num || ' ' || c.word, l.id
    from (select m.id, lower(r.parts[1]) as num, lower(r.parts[2]) as word
            from public.room_messages m,
                 lateral regexp_matches(m.body, '\m([NSEWnsew]?[0-9]{2,6})\s+(?:[NSEWnsew]\.?\s+)?([A-Za-z0-9]{2,})', 'g') as r(parts)
           where m.id = any (p_ids)) c
    join public.leads l on split_part(public.voice_address_key(l.property_address), ' ', 1) = c.num
   where public.voice_address_key(l.property_address) ~ ('^' || c.num || ' ([nsew] )?' || c.word || '( |$)');
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public.room_line_tag(bigint[]) from public, anon, authenticated;

create or replace function public.room_line_tag_trg()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  perform public.room_line_tag(array[new.id]);
  return null;
end $function$;

drop trigger if exists room_line_tag on public.room_messages;
create trigger room_line_tag after insert or update of body on public.room_messages
  for each row execute function public.room_line_tag_trg();

-- Is this line about a house the caller p_who may not see? True when some address in it names cards and every one of
-- them is another person's (the other caller's, or Colin's by lock). An address that also names a card of theirs, or a
-- card with no caller, does not hide the line.
create or replace function public.room_line_hers(p_id bigint, p_who text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.room_is_caller(p_who) and exists (
    select 1 from public.room_line_cards rc
     where rc.message_id = p_id
     group by rc.addr
    having bool_and(coalesce(public.card_caller(rc.lead_id), public.card_owner_person(rc.lead_id)) is not null
                    and coalesce(public.card_caller(rc.lead_id), public.card_owner_person(rc.lead_id))::text <> p_who))
$function$;
revoke all on function public.room_line_hers(bigint, text) from public, anon;
grant execute on function public.room_line_hers(bigint, text) to authenticated, service_role;

create or replace function public.room_can_see(m public.room_messages, p_who text)
returns boolean
language sql
stable
as $function$
  select case when public.room_is_caller(p_who)
              then m.author = p_who or (p_who = any (m.to_whom) and not public.room_line_hers(m.id, p_who))
              else p_who is not null end
$function$;


CREATE OR REPLACE FUNCTION public.room_mine(p_limit integer DEFAULT 100)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me text := public.room_who(public.wpie_person()::text); lines jsonb; top bigint; last bigint; n_new integer;
begin
  if not public.room_is_caller(me) then raise exception 'this is the callers'' help line; Colin reads the room on the Room page'; end if;
  select s.last_id into last from public.room_seen s where s.who = me;
  select count(*) into n_new from public.room_messages m where m.id > coalesce(last, 0) and me = any (m.to_whom) and not public.room_line_hers(m.id, me);
  select coalesce(jsonb_agg(public.room_line(x, me) order by x.id), '[]'::jsonb), max(x.id) into lines, top
    from (select * from public.room_messages m where public.room_can_see(m, me) order by m.id desc limit least(greatest(coalesce(p_limit, 100), 1), 300)) x;
  if top is not null then
    insert into public.room_seen (who, last_id, at) values (me, top, now())
    on conflict (who) do update set last_id = greatest(public.room_seen.last_id, excluded.last_id), at = now();
  end if;
  return jsonb_build_object('you', public.room_name(me), 'lines', lines, 'new', n_new);
end $function$;

CREATE OR REPLACE FUNCTION public.room_mine_unread()
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case when public.room_is_caller(public.room_who(public.wpie_person()::text)) then (
    select count(*)::int from public.room_messages m
     where public.room_who(public.wpie_person()::text) = any (m.to_whom)
       and not public.room_line_hers(m.id, public.room_who(public.wpie_person()::text))
       and m.id > coalesce((select s.last_id from public.room_seen s where s.who = public.room_who(public.wpie_person()::text)), 0)) else 0 end
$function$;


-- every line written so far
select public.room_line_tag(array(select id from public.room_messages));
