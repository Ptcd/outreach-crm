-- 0340: the agents can hear the calls. A door to every recording.
--
-- Colin 2026-11-29, on coaching the callers from the recordings: "can muse or grok hear them if we made it so they
-- could play them in the program", then "just give them a door to all the recordings". An agent using the app sees a
-- screen, not a speaker, so a play button gives it nothing: it has to be handed the audio file. The door tool
-- `call_recordings` lists the recorded calls (who dialed or answered, the card, how long, the automatic notes, and
-- the words when asked) and puts a 10-minute link to the audio on each one. The storage path never leaves the
-- server: this function returns it to the door, the door turns it into a link and drops it.
--
-- Read only. Test cards are left out. Whether an agent can actually hear a file depends on the model it runs on.

create or replace function public.agent_call_recordings(p jsonb, p_agent text) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare
  v_days   integer := least(greatest(coalesce(nullif(p->>'days', '')::integer, 7), 1), 90);
  v_limit  integer := least(greatest(coalesce(nullif(p->>'limit', '')::integer, 10), 1), 25);
  v_min    integer := greatest(coalesce(nullif(p->>'min_seconds', '')::integer, 20), 0);
  v_sid    text := nullif(btrim(p->>'call_sid'), '');
  v_lead   uuid := case when coalesce(p->>'lead_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then (p->>'lead_id')::uuid end;
  v_caller text := lower(nullif(btrim(p->>'caller'), ''));
  v_words  boolean := coalesce((p->>'words')::boolean, false) or v_sid is not null;
  v_before timestamptz := nullif(p->>'before', '')::timestamptz;
  rows jsonb; n_all integer;
begin
  if v_caller in ('tyler') then v_caller := 'adil'; end if;
  with base as (
    select r.call_sid, r.direction, r.phone10, r.duration_s, r.started_at, r.lead_id, r.audio_path, r.audio_bytes,
           -- who was on our side: the caller who dialed, or for a call that came in, whoever tapped Answer (0339)
           coalesce(case lower(r.caller) when 'tyler' then 'adil' else lower(r.caller) end,
                    (select a.person::text from public.inbound_call_actions a
                      where a.action = 'answered' and a.from10 = r.phone10 and a.at between r.started_at - interval '3 minutes' and r.started_at + interval '3 minutes'
                      order by a.at limit 1)) as who,
           l.owner_name, l.property_address, l.municipality, l.county,
           n.summary, n.outcome, n.pillars, n.next_step, t.words
      from public.call_recordings r
      left join public.leads l on l.id = r.lead_id
      left join public.call_notes n on n.call_sid = r.call_sid
      left join public.call_transcripts t on t.call_sid = r.call_sid
     where coalesce(l.owner_name, '') not ilike 'TEST%'
       and (v_sid is not null and r.call_sid = v_sid
            or v_sid is null and r.started_at > now() - make_interval(days => v_days) and coalesce(r.duration_s, 0) >= v_min
               and (v_lead is null or r.lead_id = v_lead) and (v_before is null or r.started_at < v_before))),
  pick as (select * from base b where v_caller is null or b.who = v_caller)
  select (select count(*) from pick),
         coalesce(jsonb_agg(x.j order by x.started_at desc), '[]'::jsonb)
    into n_all, rows
    from (select p2.started_at, jsonb_strip_nulls(jsonb_build_object(
            'call_sid', p2.call_sid,
            'at', to_char(p2.started_at at time zone 'America/Chicago', 'YYYY-MM-DD HH24:MI') || ' Central',
            'started_at', p2.started_at,
            'direction', case when p2.direction ilike 'in%' then 'the seller called us' else 'we called' end,
            'caller', case p2.who when 'adil' then 'Tyler' when 'thalia' then 'Thalia' when 'colin' then 'Colin' end,
            'seconds', p2.duration_s,
            'lead_id', p2.lead_id, 'owner', p2.owner_name, 'address', p2.property_address, 'municipality', p2.municipality, 'county', p2.county,
            'notes', case when p2.summary is not null or p2.outcome is not null then jsonb_strip_nulls(jsonb_build_object(
                       'summary', p2.summary, 'outcome', p2.outcome, 'next_step', p2.next_step, 'what_the_seller_said', p2.pillars)) end,
            'words', case when v_words then p2.words end,
            'has_words', p2.words is not null,
            'audio_path', p2.audio_path, 'audio_mb', round(coalesce(p2.audio_bytes, 0) / 1e6, 1))) as j
            from pick p2 order by p2.started_at desc limit v_limit) x;
  return jsonb_build_object('ok', true, 'calls', rows, 'found', n_all, 'shown', jsonb_array_length(rows),
    'more', case when n_all > jsonb_array_length(rows) then 'pass before = the started_at of the last call shown to get the next ones' end,
    'how_to_read', 'Each call has audio_url, a link to the recording that works for 10 minutes: fetch it and listen. `words` is the call speaker by speaker '
      || '("Us:" is our caller, "Seller:" the other side); pass words=true or one call_sid to get it. `notes` are automatic and have not been checked by a person. '
      || 'A recording stops when our caller hangs up. Test cards are left out.');
end $$;
revoke all on function public.agent_call_recordings(jsonb, text) from public, anon, authenticated;
grant execute on function public.agent_call_recordings(jsonb, text) to service_role;
