-- 0365: every website form is texted to Colin with all its fields (2026-12-10).
--
-- Colin, the same evening the seller site went live (0364): "make it so the form texts me all the fields". The text
-- goes through ops_alerts, the queue the reply agent sends to Colin's cell each minute (hotLeads.ts, ops_claim):
-- the same path as the belt-health and research-behind texts, so no new sender and no new number.
-- The trigger fires once per form, when web_lead_take has put it on a card (lead_id set). A TEST form texts nobody.
-- Our own words never say the site's name or "cash" (carriers filter it); what the seller typed is sent as typed.

set lock_timeout = '3s';

create or replace function public.web_lead_text(w public.web_leads)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  who public.team_person := public.card_caller(w.lead_id);
  nm  text := coalesce((select m.display_name from public.team_members m
                         where m.person = who and m.display_name is not null
                         order by (m.role = 'caller') desc limit 1), initcap(who::text), 'nobody');
  card text := case w.match when 'new_card' then 'New card' else 'Already a card' end;
  ding boolean := coalesce((select c.web_lead_dings from public.campaign_control c where c.id = 1), true)
                  and public.is_caller_person(who);
  tail text;
begin
  tail := case
    when w.match = 'dnc_card' then 'A do-not-contact card: nobody is dinged. It is on your task list.'
    when ding then card || ', ' || nm || '''s. Dinging ' || nm || ' now.'
    else card || ', ' || nm || '''s. Nobody is dinged.' end;
  return concat_ws(E'\n',
    'Website form, ' || to_char(w.at at time zone 'America/Chicago', 'FMMon FMDD FMHH12:MI AM') || ':',
    'Name: ' || coalesce(nullif(w.name, ''), '-'),
    'Phone: ' || case when w.phone10 ~ '^\d{10}$'
                      then '(' || substr(w.phone10, 1, 3) || ') ' || substr(w.phone10, 4, 3) || '-' || substr(w.phone10, 7)
                      else coalesce(w.phone10, '-') end,
    case when nullif(w.email, '') is not null then 'Email: ' || w.email end,
    'Address: ' || concat_ws(', ', nullif(w.address, ''), nullif(w.city, ''), nullif(w.zip, '')),
    'Situation: ' || coalesce(nullif(w.situation, ''), '-'),
    case when nullif(w.message, '') is not null
         then 'They wrote: ' || left(w.message, 500) || case when length(w.message) > 500 then '...' else '' end end,
    'Page: ' || coalesce(nullif(w.page, ''), '/')
      || case when coalesce(w.utm->>'utm_source', w.utm->>'ref', '') <> ''
              then ' (from ' || coalesce(w.utm->>'utm_source', w.utm->>'ref') || ')' else '' end,
    tail,
    'https://deals.junkcarsmequon.com/lead/' || w.lead_id::text);
end $$;
revoke all on function public.web_lead_text(public.web_leads) from public, anon, authenticated;

create or replace function public.web_lead_tell_colin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.test or new.lead_id is null or old.lead_id is not null then return new; end if;
  insert into public.ops_alerts (text) values (public.web_lead_text(new));
  return new;
end $$;

drop trigger if exists web_leads_tell_colin on public.web_leads;
create trigger web_leads_tell_colin after update of lead_id on public.web_leads
  for each row execute function public.web_lead_tell_colin();
