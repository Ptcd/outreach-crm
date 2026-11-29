-- 0339: what happened to every incoming call, written down as it happens, so the calls can be coached.
--
-- Colin 2026-11-29, after the rule that one caller has the phone each day (0337): "how good is our call recording to
-- figure out the bottleneck were going to create with this and figure out how to coach this to success", then "Fix it
-- and make it perfect so you can tell exactly what's needed to change". The recordings and transcripts were good, but
-- three things were not kept anywhere: who a call rang, whether that person's app was even open, and who answered.
-- 62 of 83 incoming calls in five weeks were "missed" and nothing could say why.
--
--   * softphone_seen: one row per person, touched every minute by an app that is open and registered for calls
--     (softphone_beat). "Was the app open when it rang" is read from it at ring time.
--   * inbound_rings: one row per incoming call, written by inbound_call_ring: who it rang, whose card it was, the
--     day's caller, whether the card moved, the ring length it got (staffed), and app_open per person rung.
--   * inbound_call_actions: Answer, Quiet and Decline, as the person taps them (inbound_call_action).
-- Read by tools/call_coach.py on the laptop. Owner logins only; a caller writes only through the two functions.

create table if not exists public.softphone_seen (
  person  public.team_person primary key,
  last_at timestamptz not null default now(),
  first_at timestamptz not null default now()     -- the start of this sitting: reset when the app was gone 5 minutes
);
create table if not exists public.softphone_sittings (
  id bigserial primary key, person public.team_person not null, from_at timestamptz not null, to_at timestamptz not null
);
create index if not exists softphone_sittings_person on public.softphone_sittings (person, from_at);
create table if not exists public.inbound_rings (
  id bigserial primary key,
  at timestamptz not null default now(),
  from10 text not null,
  lead_id uuid,
  ring text[] not null default '{}',
  card_caller text,
  cover text,
  cover_for text,
  staffed boolean not null default false,
  return_call boolean not null default false,
  moved boolean not null default false,
  app_open jsonb not null default '{}'::jsonb
);
create index if not exists inbound_rings_at on public.inbound_rings (at);
create index if not exists inbound_rings_from on public.inbound_rings (from10, at);
create table if not exists public.inbound_call_actions (
  id bigserial primary key,
  at timestamptz not null default now(),
  from10 text not null,
  line text,
  person public.team_person,
  action text not null check (action in ('answered', 'quieted', 'declined'))
);
create index if not exists inbound_call_actions_from on public.inbound_call_actions (from10, at);

alter table public.softphone_seen enable row level security;
alter table public.softphone_sittings enable row level security;
alter table public.inbound_rings enable row level security;
alter table public.inbound_call_actions enable row level security;
drop policy if exists softphone_seen_owner on public.softphone_seen;
create policy softphone_seen_owner on public.softphone_seen for select using (public.is_owner());
drop policy if exists softphone_sittings_owner on public.softphone_sittings;
create policy softphone_sittings_owner on public.softphone_sittings for select using (public.is_owner());
drop policy if exists inbound_rings_owner on public.inbound_rings;
create policy inbound_rings_owner on public.inbound_rings for select using (public.is_owner());
drop policy if exists inbound_call_actions_owner on public.inbound_call_actions;
create policy inbound_call_actions_owner on public.inbound_call_actions for select using (public.is_owner());
grant select on public.softphone_seen, public.softphone_sittings, public.inbound_rings, public.inbound_call_actions to authenticated, service_role;

-- the app, open and registered for calls, says so once a minute. A gap of five minutes ends a sitting: the old one is
-- kept in softphone_sittings (when was each caller actually at the phone) and a new one starts.
create or replace function public.softphone_beat() returns void
language plpgsql security definer set search_path to 'public' as $$
declare me public.team_person := public.wpie_person(); s public.softphone_seen;
begin
  if me is null then return; end if;
  select * into s from public.softphone_seen where person = me for update;
  if not found then
    insert into public.softphone_seen (person) values (me) on conflict (person) do update set last_at = now();
  elsif s.last_at < now() - interval '5 minutes' then
    insert into public.softphone_sittings (person, from_at, to_at) values (me, s.first_at, s.last_at);
    update public.softphone_seen set first_at = now(), last_at = now() where person = me;
  else
    update public.softphone_seen set last_at = now() where person = me;
  end if;
end $$;
revoke all on function public.softphone_beat() from public, anon;
grant execute on function public.softphone_beat() to authenticated;

create or replace function public.inbound_call_action(p_from text, p_action text, p_line text default null) returns void
language plpgsql security definer set search_path to 'public' as $$
declare d text := right(regexp_replace(coalesce(p_from, ''), '\D', '', 'g'), 10);
begin
  if public.wpie_person() is null or d = '' or p_action not in ('answered', 'quieted', 'declined') then return; end if;
  insert into public.inbound_call_actions (from10, line, person, action) values (d, nullif(btrim(p_line), ''), public.wpie_person(), p_action);
end $$;
revoke all on function public.inbound_call_action(text, text, text) from public, anon;
grant execute on function public.inbound_call_action(text, text, text) to authenticated;

CREATE OR REPLACE FUNCTION public.inbound_call_ring(p_digits text, p_at timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r jsonb := public.inbound_call_ring_who(p_digits, p_at);
        v_lead uuid := nullif(r->'card'->>'lead_id', '')::uuid; moved jsonb;
        nm_was text; nm_now text;
        v_from text := right(regexp_replace(coalesce(p_digits, ''), '\D', '', 'g'), 10);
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
  -- 0339: every call that is happening now is written down: who it rang, whose card it was, and whether each of those
  -- people had the app open (softphone_seen in the last two minutes). The phone server asks once when the call starts
  -- and the assistant asks again when it picks up; the second ask inside three minutes is the same call.
  if abs(extract(epoch from (now() - p_at))) < 300 then
    begin
      if not exists (select 1 from public.inbound_rings g where g.from10 = v_from and g.at > now() - interval '3 minutes') then
        insert into public.inbound_rings (from10, lead_id, ring, card_caller, cover, cover_for, staffed, return_call, moved, app_open)
        values (v_from, v_lead, coalesce((select array_agg(x) from jsonb_array_elements_text(r->'ring') x), '{}'), r->>'locked_to', r->>'cover', r->>'cover_for',
                coalesce((r->>'staffed')::boolean, false), coalesce((r->>'return_call')::boolean, false), coalesce((r->>'moved')::boolean, false),
                (select coalesce(jsonb_object_agg(x, exists (select 1 from public.softphone_seen s where s.person::text = x and s.last_at > now() - interval '2 minutes')), '{}'::jsonb)
                   from jsonb_array_elements_text(r->'ring') x));
      end if;
    exception when others then null;     -- the log never costs a ring
    end;
  end if;
  return r;
end $function$;
