-- 0336: a call back goes out from the number the seller called.
--
-- Colin 2026-11-29, with the Quiet button on the incoming-call screen: "after call is missed have a button visible to
-- call back from the number that missed the call". A card's calls already go out from one number (0325: the number
-- that texted that phone, else the card's kept number). That is nearly always the number the seller rang, but not
-- always: they may have rung a number we called them from. So card_call_line now looks first at the number this
-- phone last called us on in the last 14 days, and uses it when we still dial from it. A number retired from dialing
-- (call_lines.dial = false: 418-0202 and 429-9057 show as spam) is never used; the older rules pick instead.

CREATE OR REPLACE FUNCTION public.card_call_line(p_lead_id uuid, p_phone text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare cur text; pick text; n int; d text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
begin
  select l.call_line into cur from public.leads l where l.id = p_lead_id;
  if not found then return null; end if;
  -- 0336: the number this phone last called us on, when we still dial from it (Colin 2026-11-29: "call back from the
  -- number that missed the call"). A seller who rang one of our numbers sees that same number call them back.
  if d ~ '^[0-9]{10}$' then
    select c.number into pick from public.inbound_calls i join public.call_lines c on c.dial and c.number = i.to_number
     where i.from10 = d and i.created_at > now() - interval '14 days' order by i.created_at desc limit 1;
  end if;
  -- else the number that texted this phone, when we still dial from it
  if pick is null and d ~ '^[0-9]{10}$' then
    select c.number into pick from public.call_lines c where c.dial and c.number = public.sender_for_phone(d);
  end if;
  -- else the number the card was last texted from
  if pick is null then
    select m.from_number into pick from public.messages m join public.call_lines c on c.number = m.from_number and c.dial
     where m.lead_id = p_lead_id and m.channel = 'sms' and m.direction = 'out' and m.provider_sid is not null
     order by m.sent_at desc limit 1;
  end if;
  -- else the card's own kept number, else one from the pool, by the card
  if pick is null and cur is not null and exists (select 1 from public.call_lines c where c.dial and c.number = cur) then pick := cur; end if;
  if pick is null then
    select count(*) into n from public.call_lines c where c.dial;
    if n = 0 then return null; end if;
    select c.number into pick from public.call_lines c where c.dial order by c.number
     offset ((hashtext(p_lead_id::text)::bigint & 2147483647) % n) limit 1;
  end if;
  if pick is distinct from cur then
    -- kept on the card; a card another write is holding is left for the next call rather than making this one wait
    begin
      perform set_config('lock_timeout', '1200ms', true);
      update public.leads set call_line = pick where id = p_lead_id;
    exception when lock_not_available then null;
    end;
  end if;
  return pick;
end $function$;
