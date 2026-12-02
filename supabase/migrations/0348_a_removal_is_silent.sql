-- 0348: a removal is silent.
--
-- Colin 2026-12-02: "Never reply to the dnc ones just go silent". Until now a seller who asked to stop (in plain
-- words, or by swearing at us) was blocked and a line was drafted for them: "Done - you won't hear from me again.
-- Sorry to have bothered you." With an agent running the texting that draft was never sent (919 of 938 in 45 days);
-- 4 were sent, and one on a thread a caller held could wait in the Inbox for a tap (two were waiting today). The
-- desk read such a draft as sent and told Colin a seller had been told goodbye when nothing had gone.
--
-- Now the reply reader writes no line for a removal (replyBrain.decide), and the database holds it: a reply_drafts
-- row of kind 'removal' never carries a reply and never reaches a status that sends or asks for approval, whoever
-- writes it. The block itself (suppressed_phones, do-not-contact) is unchanged. The one thing a stop can still get
-- is the phone company's own automatic confirmation on a carrier keyword (STOP); that is theirs, not ours.

create or replace function public.reply_removal_is_silent()
returns trigger language plpgsql as $$
begin
  if new.kind = 'removal' and new.sent_at is null and coalesce(new.status, '') not in ('no_reply', 'skipped', 'superseded', 'sent') then
    new.status := 'no_reply';
  end if;
  if new.kind = 'removal' and new.sent_at is null and coalesce(new.status, '') = 'no_reply' and tg_op = 'INSERT' then
    new.body := null;
  end if;
  return new;
end $$;

drop trigger if exists reply_removal_is_silent on public.reply_drafts;
create trigger reply_removal_is_silent before insert or update on public.reply_drafts
  for each row execute function public.reply_removal_is_silent();

-- the removal replies waiting for a tap: they go nowhere
update public.reply_drafts set status = 'no_reply', body = null, decided_by = coalesce(decided_by, 'Desk'), decided_at = coalesce(decided_at, now()),
       note = btrim(coalesce(note, '') || ' | a removal is silent (0348): not sent')
 where kind = 'removal' and sent_at is null and status in ('awaiting_approval', 'would_send', 'queued');

-- the one place a reply is released to the phone company
create or replace function public.reply_claim_send(p_id uuid, p_mode text, p_body text, p_actor text, p_dry boolean, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $$
declare
  d public.reply_drafts;
  c public.campaign_control;
  b text;
begin
  select * into d from public.reply_drafts where id = p_id for update;
  if not found then return jsonb_build_object('outcome', 'refused', 'reason', 'no such draft'); end if;
  select * into c from public.campaign_control where id = 1;
  if p_mode = 'auto' then
    if d.status <> 'queued' then return jsonb_build_object('outcome', 'refused', 'reason', 'not queued'); end if;
    if not c.routine_enabled then return jsonb_build_object('outcome', 'refused', 'reason', 'routine replies are off'); end if;
    if d.send_after is not null and d.send_after > p_now then return jsonb_build_object('outcome', 'queued', 'reason', 'quiet hours'); end if;
  elsif p_mode = 'team' then
    -- a caller's own text from the card (Colin 2026-11-07: once Adil or Thalia text, no guards apply). Only the law
    -- stays: a phone that opted out is never texted (checked below). No wording rule, no staleness, no quiet hours.
    if d.status not in ('awaiting_approval', 'would_send', 'no_reply', 'dry_sent') then
      return jsonb_build_object('outcome', 'refused', 'reason', 'already ' || d.status);
    end if;
  elsif p_mode = 'approve' then
    if d.status not in ('awaiting_approval', 'would_send', 'no_reply', 'dry_sent') then
      return jsonb_build_object('outcome', 'refused', 'reason', 'already ' || d.status);
    end if;
  else
    raise exception 'unknown mode %', p_mode;
  end if;
  b := btrim(coalesce(case when p_mode in ('approve', 'team') then p_body end, d.body, ''));
  if b = '' then return jsonb_build_object('outcome', 'refused', 'reason', 'empty reply'); end if;
  if length(b) > 480 and p_mode <> 'team' then return jsonb_build_object('outcome', 'refused', 'reason', 'over 480 characters'); end if;
  if length(b) > 1500 then return jsonb_build_object('outcome', 'refused', 'reason', 'over 1500 characters'); end if;
  -- a newer text from them makes this reply stale
  if p_mode <> 'team' and exists (select 1 from public.twilio_inbound i where i.from10 = d.phone10 and i.received_at > d.inbound_at) then
    update public.reply_drafts set status = 'superseded', updated_at = p_now where id = d.id;
    return jsonb_build_object('outcome', 'refused', 'reason', 'they texted again after this draft - see the newer one');
  end if;
  -- 0348 (Colin 2026-12-02: "Never reply to the dnc ones just go silent"): nothing goes to a phone that opted out
  -- or to a card marked do not contact, in any mode, and a removal is never confirmed by text
  if d.kind = 'removal' then
    update public.reply_drafts set status = 'no_reply', note = btrim(coalesce(note, '') || ' | a removal is silent'), updated_at = p_now where id = d.id;
    return jsonb_build_object('outcome', 'refused', 'reason', 'a removal gets no reply');
  end if;
  if exists (select 1 from public.suppressed_phones s where s.phone10 = d.phone10) then
    update public.reply_drafts set status = 'skipped', note = coalesce(note, '') || ' | phone opted out', updated_at = p_now where id = d.id;
    return jsonb_build_object('outcome', 'refused', 'reason', 'this phone opted out');
  end if;
  if d.lead_id is not null and public.lead_is_dnc(d.lead_id) then
    update public.reply_drafts set status = 'skipped', note = coalesce(note, '') || ' | lead marked do not contact', updated_at = p_now where id = d.id;
    return jsonb_build_object('outcome', 'refused', 'reason', 'this lead is marked do not contact');
  end if;
  if p_mode <> 'team' and public.in_quiet_hours(p_now) then
    update public.reply_drafts set status = 'queued', body = b, send_after = public.quiet_hours_end(p_now),
           decided_by = coalesce(p_actor, decided_by), decided_at = coalesce(decided_at, p_now), updated_at = p_now
     where id = d.id;
    return jsonb_build_object('outcome', 'queued', 'reason', 'quiet hours - goes at ' || to_char(public.quiet_hours_end(p_now) at time zone c.timezone, 'HH24:MI'));
  end if;
  if p_dry then
    update public.reply_drafts set status = 'dry_sent', sent_body = b, decided_by = coalesce(p_actor, decided_by),
           decided_at = p_now, updated_at = p_now, note = coalesce(note, '') || ' | would send (live sending is off)'
     where id = d.id;
    return jsonb_build_object('outcome', 'dry_sent', 'body', b);
  end if;
  update public.reply_drafts set status = 'sending', sent_body = b, decided_by = coalesce(p_actor, decided_by),
         decided_at = coalesce(decided_at, p_now), updated_at = p_now where id = d.id;
  return jsonb_build_object('outcome', 'send', 'id', d.id, 'to', '+1' || d.phone10, 'from', d.our_number, 'body', b);
end $$;
