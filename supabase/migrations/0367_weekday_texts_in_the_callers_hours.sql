-- 0367: weekday texts go out in the callers' hours, until the hire starts.
--
-- Colin 2026-12-11, "Yes, build it" to sending the weekday texts 3:00 to 5:30 PM until the full-time caller starts on
-- 2027-01-05. Why: of 175 interested replies in 60 days the median came 9 minutes after our text (105 within 15
-- minutes, 137 within the hour), so the hour we text is the hour a seller is ready to talk. Both callers work the
-- afternoon (Thalia 3:30 to 6 PM, Tyler 2 to 7 PM), and about half of first texts went 9 to 11 AM: those sellers
-- answered by noon and waited hours for a call. First texts sent 2 to 5 PM drew interest as often as 9 to 11 AM ones
-- (about 0.9% each over 30 days).
--
-- Only the server's drip moves (text_day_backstop): on a weekday from weekday_drip_first_day up to, not including,
-- weekday_drip_ends it spreads the day from weekday_drip_from to weekday_drip_to (the last start; at the floor of 20
-- seconds apart a full 500 runs to about 5:47 PM). Weekends, the sending window itself (window_start/window_end, the
-- send check, replies) and what the sender agent sends are unchanged. Set the four columns to null to switch it off.

alter table public.campaign_control add column if not exists weekday_drip_from time;
alter table public.campaign_control add column if not exists weekday_drip_to time;
alter table public.campaign_control add column if not exists weekday_drip_first_day date;
alter table public.campaign_control add column if not exists weekday_drip_ends date;

update public.campaign_control
   set weekday_drip_from = '15:00', weekday_drip_to = '17:30', weekday_drip_first_day = '2026-12-14', weekday_drip_ends = '2027-01-05'
 where id = 1;

CREATE OR REPLACE FUNCTION public.text_day_backstop(p_now timestamp with time zone DEFAULT now(), p_limit integer DEFAULT 150)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  estate   boolean := false;
  c        public.campaign_control;
  d        date := (p_now at time zone 'America/Chicago')::date;
  r        record;
  body     text;
  nm       text;
  variant  text;
  tmpl     text;
  res      jsonb;
  ok       integer := 0;
  no       jsonb := '{}'::jsonb;
  why      text;
  ws       timestamptz;
  stop_at  timestamptz;
  start_at timestamptz;
  last_at  timestamptz;
  left_n   integer;
  gap      integer;
  k        integer;
  st       text;
  city     text;
  arm      integer;
  tb       text;
begin
  select * into c from public.campaign_control where id = 1;
  if not coalesce(c.day_backstop, false) then return jsonb_build_object('ran', false, 'why', 'the backstop is off'); end if;
  if coalesce(c.paused, false) then return jsonb_build_object('ran', false, 'why', 'texting is paused'); end if;
  if (p_now at time zone 'America/Chicago')::time < c.day_backstop_after then return jsonb_build_object('ran', false, 'why', 'before the backstop hour'); end if;
  ws := (d + c.window_start) at time zone c.timezone;
  stop_at := (d + c.window_end) at time zone c.timezone - interval '50 minutes';
  -- 0367: on a weekday inside the dates set, the day drips inside the callers' hours (Colin 2026-12-11)
  if c.weekday_drip_from is not null and c.weekday_drip_to is not null and extract(isodow from d) <= 5
     and (c.weekday_drip_first_day is null or d >= c.weekday_drip_first_day)
     and (c.weekday_drip_ends is null or d < c.weekday_drip_ends) then
    ws := (d + c.weekday_drip_from) at time zone c.timezone;
    stop_at := (d + c.weekday_drip_to) at time zone c.timezone;
  end if;

  drop table if exists _day_rows;
  create temp table _day_rows on commit drop as
    select t.lead_id, t.step, t.kind, t.phone, t.voice, t.ord, btrim(l.property_address) as address, l.owner_name, coalesce(l.owner_type, '') as owner_type,
           (select ct.person_name from public.contacts ct where ct.lead_id = t.lead_id and ct.value_normalized = t.phone limit 1) as person_name
      from public.text_day t join public.leads l on l.id = t.lead_id
     -- text 5 has no settled wording, and a first text to someone we have texted before (another card, another
     -- number) takes no intro: those rows wait for a person or the sender agent
     where t.day = d and coalesce(btrim(l.property_address), '') <> ''
       and t.step <= 4 and t.server_note is null
       and not (t.step = 1 and t.kind <> 'next_number' and public.card_texted_before(t.lead_id))
       and not exists (select 1 from public.planned_openers po where po.lead_id = t.lead_id and po.step = t.step
                        and right(regexp_replace(po.phone, '\D', '', 'g'), 10) = t.phone
                        and po.send_status in ('planned', 'would_send', 'sending', 'sent', 'delivered', 'undelivered', 'failed', 'uncertain'));
  select count(*) into left_n from _day_rows;
  if left_n = 0 then return jsonb_build_object('ran', true, 'queued', 0, 'left', 0); end if;

  -- the drip: what is left, spread evenly over what is left of the window, after the last text the server itself has
  -- waiting (a text someone else queued for later in the day does not hold the drip up)
  select max(po.scheduled_at) into last_at from public.planned_openers po
   where po.plan_date = d and po.lane = 'agent' and po.send_status in ('planned', 'would_send') and po.decided_by_name = 'Muse (the day)';
  start_at := greatest(p_now + interval '30 seconds', ws, coalesce(last_at + interval '20 seconds', ws));
  if start_at >= stop_at then return jsonb_build_object('ran', false, 'why', 'the sending window is closing', 'left', left_n); end if;
  gap := least(180, greatest(20, floor(extract(epoch from (stop_at - start_at)) / left_n)))::int;
  k := case when start_at > p_now + interval '20 minutes' then 0
            else least(left_n, greatest(1, p_limit), floor(extract(epoch from (p_now + interval '20 minutes' - start_at)) / gap)::int + 1) end;

  for r in select * from _day_rows order by ord limit k loop
    nm := public.text_first_name(coalesce(r.person_name, r.owner_name));
    -- 0289: an estate card is never greeted by name. The name on the record is very often the person who died
    estate := public.card_is_estate(r.lead_id);
    if estate then nm := 'there'; end if;
    variant := case r.step when 1 then 'V4' when 2 then 'G' when 3 then 'F3' else 'F4' end;
    tmpl := 'day_backstop';
    body := case when r.step = 1 then public.sale_first_text(r.lead_id, r.voice, d) end;
    if body is not null then
      variant := 'S'; tmpl := 'sale_date';
    else
      body := case
        when r.step = 1 and (nm = 'there' or nm <> public.text_first_name(r.owner_name) or r.owner_type in ('llc', 'trust', 'estate', 'corporation', 'entity'))
          then 'Hi ' || nm || ', this is ' || r.voice || '. Are you the right person to ask about ' || r.address || '? Reply STOP to opt out.'
        when r.step = 1 then 'Hi ' || nm || ', this is ' || r.voice || '. Are you the current owner of ' || r.address || '? Reply STOP to opt out.'
        when r.step = 2 and estate then 'Hi there, ' || r.voice || ' again about ' || r.address || '. Just checking I have the right person for it.'
        when r.step = 2 then 'Hi ' || nm || ', ' || r.voice || ' again about ' || r.address || '. Still the owner there? Just checking I have the right place.'
        when r.step = 3 then 'Hi ' || nm || ', ' || r.voice || ' again, following up on ' || r.address || '. Is this still the best number to reach you at?'
        else 'Hi ' || nm || ', ' || r.voice || ' again. Just checking in about ' || r.address || '. Is this still a good number for you?' end;
    end if;
    -- 0300: the opener test (Colin 2026-11-22). Only a first text to a living owner by name, at a plain house address in
    -- a named town; an estate, a company, a sale date, a unit and a next number keep the wording they had. The arm is
    -- fixed by the card, so a card written twice gets the same text.
    if coalesce(c.opener_test, false) and r.step = 1 and r.kind <> 'next_number' and variant = 'V4' and not estate and nm <> 'there'
       and nm = public.text_first_name(r.owner_name) and r.owner_type not in ('llc', 'trust', 'estate', 'corporation', 'entity') then
      st := public.text_street_name(r.address);
      select public.text_city(l.municipality) into city from public.leads l where l.id = r.lead_id;
      if st is not null and city is not null then
        arm := abs(hashtext(r.lead_id::text)) % 3;
        tb := case arm
          when 0 then 'Hi ' || nm || ', this is ' || r.voice || '. Do you still own the house on ' || st || ' in ' || city || '? Reply STOP to opt out.'
          when 1 then 'Hi ' || nm || ', ' || r.voice || ' here. I''m a local buyer looking around ' || city || '. Would you ever consider selling the house on ' || st || '? Reply STOP to opt out.'
          else 'Hi ' || nm || ', this is ' || r.voice || '. Are you the right person to talk to about the house on ' || st || ' in ' || city || '? No rush at all. Reply STOP to opt out.' end;
        if length(tb) <= 160 then
          body := tb; variant := case arm when 0 then 'OA' when 1 then 'OB' else 'OC' end; tmpl := 'opener_test_1';
        end if;
      end if;
    end if;
    res := public.agent_queue_text(r.lead_id, r.phone, body, r.step, start_at + make_interval(secs => gap * ok), 'the day', p_now, variant, tmpl, null, null);
    if res ->> 'status' = 'queued' then ok := ok + 1;
    else
      why := left(coalesce(res ->> 'reason', 'refused'), 200);
      update public.text_day set server_note = why where day = d and lead_id = r.lead_id and step = r.step;
      why := left(why, 60);
      no := no || jsonb_build_object(why, coalesce((no ->> why)::int, 0) + 1);
    end if;
  end loop;
  if ok > 0 or no <> '{}'::jsonb then
    insert into public.text_day_runs (day, at, kind, summary)
    values (d, p_now, 'backstop', jsonb_build_object('queued', ok, 'refused', no, 'left', left_n - ok, 'seconds_apart', gap));
  end if;
  return jsonb_build_object('ran', true, 'queued', ok, 'refused', no, 'left', left_n - ok, 'seconds_apart', gap);
end $function$;
