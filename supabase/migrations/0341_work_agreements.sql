-- 0341: a work agreement signs the way an offer does, and touches no card.
--
-- Colin 2026-11-30: "Write a contract for installing lvp and quarter round ... Sign for me company name welivewi llc
-- ... and send email to esign". The only signing system we have was built for the purchase offer (0010, 0217): a
-- contract belonged to a card, sending one opened a deal, and the last signature moved the card to Under contract and
-- opened the closing track. A flooring job is none of that.
--
-- So a contract may now have no card (lead_id null). Such a contract:
--   - makes no deal, no card note, no closing track, no alert to the callers and nothing on the scoreboard;
--   - is read only by an owner login (a caller has no business in a contractor's agreement);
--   - uses the same private link, consent, signature, sealed PDF and audit trail as an offer.
-- It is sent by the new Edge Function `agreement` (an owner login, or the desk through public.agreement_send with the
-- shared secret, the way ring_test works). The company's name, signer and kept signature come from offer_standards.

alter table public.contracts alter column lead_id drop not null;

alter policy contracts_read on public.contracts
  using (public.is_team() and ((lead_id is null and public.is_owner())
         or exists (select 1 from public.leads l where l.id = contracts.lead_id)));
alter policy contract_signers_read on public.contract_signers
  using (public.is_team() and (public.is_owner()
         or exists (select 1 from public.contracts c where c.id = contract_signers.contract_id and c.lead_id is not null)));
alter policy contract_events_read on public.contract_events
  using (public.is_team() and (public.is_owner()
         or exists (select 1 from public.contracts c where c.id = contract_events.contract_id and c.lead_id is not null)));

-- the company's side of an agreement: the same name, signer and kept signature every offer goes out under
create or replace function public.agreement_party()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('buyer_name', s.buyer_name, 'signer_name', s.signer_name, 'signer_title', s.signer_title,
    'buyer_email', s.buyer_email, 'buyer_address', s.buyer_address, 'signature_png', s.signature_png)
  from public.offer_standards s order by s.id limit 1
$$;
revoke all on function public.agreement_party() from public, anon, authenticated;
grant execute on function public.agreement_party() to service_role;

create or replace function public.contract_create(p_lead_id uuid, p_form text, p_terms jsonb, p_include_recr boolean, p_buyer_name text,
  p_buyer_signature_path text, p_offer_path text, p_offer_sha256 text, p_signers jsonb, p_actor text, p_actor_id uuid, p_ip text, p_ua text,
  p_expires timestamp with time zone, p_now timestamp with time zone default now(), p_id uuid default gen_random_uuid())
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare s jsonb; sid uuid; ids jsonb := '[]'::jsonb;
begin
  -- 0341: no card = a work agreement; a card that is named must exist
  if p_lead_id is not null and not exists (select 1 from public.leads where id = p_lead_id) then
    return jsonb_build_object('ok', false, 'reason', 'no such lead');
  end if;
  if jsonb_array_length(coalesce(p_signers, '[]'::jsonb)) not between 1 and 2 then
    return jsonb_build_object('ok', false, 'reason', 'one or two sellers');
  end if;
  insert into public.contracts (id, lead_id, form, terms, include_recr, buyer_name, buyer_signature_path, buyer_signed_at,
    offer_path, offer_sha256, created_by, created_at)
  values (p_id, p_lead_id, p_form, p_terms, p_include_recr, p_buyer_name, p_buyer_signature_path, p_now,
    p_offer_path, p_offer_sha256, p_actor_id, p_now);
  insert into public.contract_events (contract_id, at, actor, kind, ip, user_agent, detail)
  values (p_id, p_now, p_actor, 'buyer_signed', p_ip, p_ua,
          jsonb_build_object('offer_sha256', p_offer_sha256, 'price', p_terms->'price', 'include_recr', p_include_recr));
  for s in select * from jsonb_array_elements(p_signers) loop
    insert into public.contract_signers (contract_id, position, name, email, phone, token_hash, expires_at)
    values (p_id, (s->>'position')::smallint, s->>'name', nullif(s->>'email', ''), nullif(s->>'phone', ''), s->>'token_hash', p_expires)
    returning id into sid;
    ids := ids || jsonb_build_object('id', sid, 'position', (s->>'position')::int);
    insert into public.contract_events (contract_id, signer_id, at, actor, kind, detail)
    values (p_id, sid, p_now, p_actor, 'created', jsonb_build_object('for', s->>'name', 'expires_at', p_expires));
  end loop;
  if p_lead_id is not null then
    if not exists (select 1 from public.deals where lead_id = p_lead_id) then
      insert into public.deals (lead_id, status) values (p_lead_id, 'offer');
    end if;
    insert into public.messages (lead_id, direction, channel, body, sent_at, status)
    values (p_lead_id, 'out', 'note', format('Offer (%s) sent for signature by %s.', p_form, p_actor), p_now, 'contract');
  end if;
  return jsonb_build_object('ok', true, 'id', p_id, 'signers', ids);
end $function$;

create or replace function public.contract_open(p_token_hash text, p_ip text, p_ua text, p_now timestamp with time zone default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare sg public.contract_signers; c public.contracts; others jsonb;
begin
  select * into sg from public.contract_signers where token_hash = p_token_hash for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'This link is not valid. Ask us for a new one.'); end if;
  select * into c from public.contracts where id = sg.contract_id;
  if c.status = 'void' then
    return jsonb_build_object('ok', false, 'reason', case when c.lead_id is null then 'This agreement was withdrawn.' else 'This offer was withdrawn.' end);
  end if;
  if sg.signed_at is null and sg.expires_at < p_now then
    return jsonb_build_object('ok', false, 'reason', 'This link has expired. Ask us for a new one.');
  end if;
  update public.contract_signers set opened_at = coalesce(opened_at, p_now) where id = sg.id;
  insert into public.contract_events (contract_id, signer_id, at, actor, kind, ip, user_agent)
  values (c.id, sg.id, p_now, sg.name, 'opened', p_ip, p_ua);
  select coalesce(jsonb_agg(jsonb_build_object('name', o.name, 'signed', o.signed_at is not null) order by o.position), '[]'::jsonb)
    into others from public.contract_signers o where o.contract_id = c.id and o.id <> sg.id;
  return jsonb_build_object('ok', true, 'contract_id', c.id, 'signer_id', sg.id, 'status', c.status, 'form', c.form,
    'terms', c.terms, 'include_recr', c.include_recr, 'recr', c.recr, 'buyer_name', c.buyer_name,
    'signer', jsonb_build_object('name', sg.name, 'position', sg.position, 'signed_at', sg.signed_at),
    'others', others, 'offer_path', c.offer_path, 'final_path', c.final_path);
end $function$;

create or replace function public.contract_sign(p_token_hash text, p_signed_name text, p_signature_path text, p_recr jsonb, p_ip text, p_ua text,
  p_now timestamp with time zone default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare sg public.contract_signers; c public.contracts; left_ int;
begin
  select * into sg from public.contract_signers where token_hash = p_token_hash for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'This link is not valid.'); end if;
  select * into c from public.contracts where id = sg.contract_id for update;
  if c.status <> 'sent' then
    return jsonb_build_object('ok', false, 'reason', case when c.lead_id is null then 'This agreement is ' else 'This offer is ' end || c.status || '.');
  end if;
  if sg.signed_at is not null then return jsonb_build_object('ok', false, 'reason', 'You already signed.'); end if;
  if sg.expires_at < p_now then return jsonb_build_object('ok', false, 'reason', 'This link has expired.'); end if;
  if btrim(coalesce(p_signed_name, '')) = '' then return jsonb_build_object('ok', false, 'reason', 'Type your full name.'); end if;
  if c.include_recr and c.recr is null and p_recr is null then
    return jsonb_build_object('ok', false, 'reason', 'Fill in the condition report first.');
  end if;
  insert into public.contract_events (contract_id, signer_id, at, actor, kind, ip, user_agent, detail)
  values (c.id, sg.id, p_now, sg.name, 'consented', p_ip, p_ua, jsonb_build_object('esign_consent', true));
  if c.include_recr and c.recr is null then
    update public.contracts set recr = p_recr, recr_signer_id = sg.id where id = c.id;
    insert into public.contract_events (contract_id, signer_id, at, actor, kind, ip, user_agent)
    values (c.id, sg.id, p_now, sg.name, 'recr', p_ip, p_ua);
  end if;
  update public.contract_signers
     set consented_at = p_now, signed_at = p_now, signed_name = btrim(p_signed_name), signature_path = p_signature_path,
         signed_ip = p_ip, signed_ua = left(p_ua, 300)
   where id = sg.id;
  insert into public.contract_events (contract_id, signer_id, at, actor, kind, ip, user_agent, detail)
  values (c.id, sg.id, p_now, sg.name, 'signed', p_ip, p_ua, jsonb_build_object('typed_name', btrim(p_signed_name)));
  select count(*) into left_ from public.contract_signers where contract_id = c.id and signed_at is null;
  return jsonb_build_object('ok', true, 'contract_id', c.id, 'all_signed', left_ = 0);
end $function$;

create or replace function public.contract_sealed(p_id uuid, p_final_path text, p_final_sha256 text, p_now timestamp with time zone default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare c public.contracts; addr text; tid uuid; tr jsonb;
begin
  select * into c from public.contracts where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no such contract'); end if;
  if c.status = 'signed' then return jsonb_build_object('ok', true, 'already', true); end if;
  if c.status <> 'sent' or exists (select 1 from public.contract_signers where contract_id = p_id and signed_at is null) then
    return jsonb_build_object('ok', false, 'reason', 'not everyone has signed');
  end if;
  update public.contracts set status = 'signed', signed_at = p_now, final_path = p_final_path, final_sha256 = p_final_sha256 where id = p_id;
  insert into public.contract_events (contract_id, at, actor, kind, detail)
  values (p_id, p_now, 'system', 'sealed', jsonb_build_object('final_sha256', p_final_sha256));
  -- 0341: a work agreement has no card: no deal, no stage, no closing track
  if c.lead_id is null then return jsonb_build_object('ok', true); end if;
  if exists (select 1 from public.deals where lead_id = c.lead_id) then
    update public.deals set status = 'signed_to_title', contract_date = coalesce(contract_date, (p_now at time zone 'America/Chicago')::date)
     where id = (select id from public.deals where lead_id = c.lead_id order by created_at desc limit 1);
  else
    insert into public.deals (lead_id, status, contract_date) values (c.lead_id, 'signed_to_title', (p_now at time zone 'America/Chicago')::date);
  end if;
  update public.leads set stage = 'under_contract' where id = c.lead_id;
  select coalesce(property_address, owner_name) into addr from public.leads where id = c.lead_id;
  -- 0253: the closing track, dated from the contract's own terms; its first step is Colin's task
  tr := public.closing_track_open(p_id, p_now);
  tid := nullif(tr->>'task_id', '')::uuid;
  insert into public.messages (lead_id, direction, channel, body, sent_at, status)
  values (c.lead_id, 'out', 'note', format('Offer signed by every seller. Sealed PDF SHA-256 %s.', p_final_sha256), p_now, 'contract');
  return jsonb_build_object('ok', true, 'lead_id', c.lead_id, 'task_id', tid, 'address', addr);
end $function$;

create or replace function public.contract_bundle(p_id uuid)
returns jsonb language sql stable security definer set search_path to 'public' as $function$
  select jsonb_build_object(
    'contract', to_jsonb(c),
    'lead', jsonb_build_object('owner_name', l.owner_name, 'property_address', l.property_address),
    'signers', (select coalesce(jsonb_agg(to_jsonb(s) - 'token_hash' order by s.position), '[]'::jsonb)
                  from public.contract_signers s where s.contract_id = c.id),
    'events', (select coalesce(jsonb_agg(to_jsonb(e) order by e.at, e.id), '[]'::jsonb)
                 from public.contract_events e where e.contract_id = c.id))
  from public.contracts c left join public.leads l on l.id = c.lead_id where c.id = p_id
$function$;

create or replace function public.contract_mailed(p_id uuid, p_signer_id uuid, p_what text, p_to text, p_actor text, p_ok boolean default true,
  p_error text default null::text, p_now timestamp with time zone default now())
returns void language plpgsql security definer set search_path to 'public' as $function$
declare lid uuid;
begin
  select lead_id into lid from public.contracts where id = p_id;
  if not found then return; end if;
  insert into public.contract_events (contract_id, signer_id, at, actor, kind, detail)
  values (p_id, p_signer_id, p_now, p_actor, case when p_ok then 'emailed' else 'email_failed' end,
          jsonb_strip_nulls(jsonb_build_object('what', p_what, 'to', p_to, 'error', left(p_error, 200))));
  if p_ok and p_signer_id is not null and p_what = 'link' then
    update public.contract_signers set emailed_at = p_now, emailed_to = p_to where id = p_signer_id;
  end if;
  if lid is null then return; end if;   -- 0341: a work agreement has no card to write the note on
  insert into public.messages (lead_id, direction, channel, body, sent_at, status)
  values (lid, 'out', 'note',
    case when not p_ok then format('The offer email to %s did not go: %s', p_to, coalesce(left(p_error, 160), 'unknown'))
         when p_what = 'link' then format('Offer emailed to %s for signature (the signing link is not kept here).', p_to)
         else format('Signed offer emailed to %s.', p_to) end,
    p_now, 'contract');
end $function$;

create or replace function public.contract_void(p_id uuid, p_reason text, p_actor text, p_now timestamp with time zone default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare c public.contracts;
begin
  select * into c from public.contracts where id = p_id for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no such contract'); end if;
  if c.status <> 'sent' then return jsonb_build_object('ok', false, 'reason', 'contract is ' || c.status); end if;
  update public.contracts set status = 'void', voided_at = p_now, void_reason = nullif(btrim(coalesce(p_reason, '')), '') where id = p_id;
  insert into public.contract_events (contract_id, at, actor, kind, detail)
  values (p_id, p_now, p_actor, 'voided', jsonb_build_object('reason', p_reason));
  if c.lead_id is not null then
    insert into public.messages (lead_id, direction, channel, body, sent_at, status)
    values (c.lead_id, 'out', 'note', format('Offer withdrawn by %s%s.', p_actor, coalesce(': ' || nullif(btrim(p_reason), ''), '')), p_now, 'contract');
  end if;
  return jsonb_build_object('ok', true);
end $function$;

-- The desk's way in (the way ring_test works): post the request to the `agreement` function with the shared secret.
-- The answer lands in net._http_response under the returned request id.
create or replace function public.agreement_send(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare secret text; rid bigint;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_net') or to_regclass('vault.decrypted_secrets') is null then
    return jsonb_build_object('ok', false, 'error', 'this database cannot call the app''s functions');
  end if;
  execute $q$select decrypted_secret from vault.decrypted_secrets where name = 'send_openers_cron_secret'$q$ into secret;
  if secret is null then return jsonb_build_object('ok', false, 'error', 'no shared secret'); end if;
  execute $q$select net.http_post(
      url := 'https://jyfetargyaaxcqmxdgft.supabase.co/functions/v1/agreement',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-wpie-cron-secret', $1),
      body := $2, timeout_milliseconds := 60000)$q$ into rid using secret, coalesce(p, '{}'::jsonb);
  return jsonb_build_object('ok', true, 'request_id', rid);
end $$;
revoke all on function public.agreement_send(jsonb) from public, anon, authenticated;
grant execute on function public.agreement_send(jsonb) to service_role;
