-- 0356: Power hour says how long the caller's list is.
--
-- Colin 2026-12-05 (Saturday, Tyler on all day, 937 cards ranked on his list): "Tyler needs a long list to call".
-- The list was long. The screen said "40 left": Power hour loads 40 cards at a time (power_dial_queue is not a cheap
-- query) and pulls more as the caller dials, and the only count on the screen was the 40 it had loaded. A caller
-- told to make 100 to 200 calls who reads "40 left" stops at 40.
--
-- power_list_left() is the count behind the loaded cards: the caller's own open list tasks (source power_hour) due by
-- now, on cards that can still come up today (not closed, not held to a later date, not parked, not dialed today).
-- It is a count for the header, not a second queue: what comes up, and in what order, is still power_dial_queue.

create or replace function public.power_list_left(p_now timestamptz default now())
returns integer
language sql
stable
security definer
set search_path to 'public'
as $function$
  select case when not public.is_team() then 0 else (
    select count(distinct t.lead_id)::integer
      from public.tasks t join public.leads l on l.id = t.lead_id
     where t.owner = public.wpie_person()
       and t.done_at is null and t.kind = 'call' and t.source = 'power_hour'
       and t.due_at <= p_now + interval '12 hours'
       and l.stage not in ('dnc', 'dead', 'closed_no_contact', 'closed_won', 'under_contract', 'walkthrough_booked', 'offer')
       and l.owner_name not ilike 'TEST %'
       and (l.named_date is null or l.named_date <= p_now)
       and (l.parked_at is null or (l.rest_until is not null and l.rest_until <= p_now))
       and not exists (select 1 from public.messages m where m.lead_id = l.id and m.channel = 'call'
                          and coalesce(m.status, '') not like 'inbound%'
                          and (m.sent_at at time zone 'America/Chicago')::date = (p_now at time zone 'America/Chicago')::date)) end
$function$;

revoke all on function public.power_list_left(timestamptz) from public, anon;
grant execute on function public.power_list_left(timestamptz) to authenticated, service_role;
