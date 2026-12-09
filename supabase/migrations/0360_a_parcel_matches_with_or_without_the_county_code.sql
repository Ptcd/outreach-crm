-- 0360: a parcel matches with or without the state's 3-digit county code in front.
--
-- Cards an agent made carry the statewide layer's id, which starts with the county's code (039 Fond du Lac, 025 Dane,
-- 101 Racine, 029 Door: '039FDL1517104354900'); the laptop's tie writes the county's own number ('FDL1517104354900').
-- court_row_to_card compared them as written and refused the same house (desk 828, 850: Door 908 Oregon St; a sample
-- on 2026-12-09 found 40 matched rows blocked this way in Fond du Lac, Dane and Racine). Equal after taking off a
-- 3-digit code is the same parcel when what is left is at least 9 characters; the county test is unchanged.

create or replace function public.parcel_same(a text, b text)
 returns boolean
 language sql
 immutable
as $$
  with n as (select regexp_replace(upper(coalesce(a, '')), '[^0-9A-Z]', '', 'g') as x,
                    regexp_replace(upper(coalesce(b, '')), '[^0-9A-Z]', '', 'g') as y)
  select x <> '' and y <> '' and (
           x = y
        or (length(x) = length(y) + 3 and length(y) >= 9 and left(x, 3) ~ '^[0-9]{3}$' and substr(x, 4) = y)
        or (length(y) = length(x) + 3 and length(x) >= 9 and left(y, 3) ~ '^[0-9]{3}$' and substr(y, 4) = x))
    from n
$$;

CREATE OR REPLACE FUNCTION public.agent_court_row_to_card(p jsonb, p_agent text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  who   text := coalesce(nullif(btrim(p_agent), ''), 'agent');
  kind_ text := lower(btrim(coalesce(p->>'kind', '')));
  cn    text := upper(regexp_replace(coalesce(p->>'case_number', ''), '[^0-9A-Za-z]', '', 'g'));
  co    text := replace(initcap(btrim(regexp_replace(coalesce(p->>'county', ''), '\s+county$', '', 'i'))), ' Du ', ' du ');
  r     public.court_rows;
  l     public.leads;
  why   text;
  line  text;
  same  boolean;
begin
  if coalesce(p->>'lead_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return jsonb_build_object('ok', false, 'reason', 'lead_id is a card id (find_prospects gives it)');
  end if;
  why := case kind_ when 'foreclosure' then 'pre-foreclosure' when 'probate' then 'probate filed' when 'will' then 'probate filed'
                    when 'tax_warrant' then 'court debt (tax warrant / judgment)' when 'money_judgment' then 'court debt (tax warrant / judgment)'
                    when 'eviction' then 'landlord filed an eviction' when 'divorce' then 'divorce filed (never bring it up)' end;
  if why is null then
    return jsonb_build_object('ok', false, 'reason', 'kind is foreclosure, probate, will, tax_warrant, money_judgment, eviction or divorce (the banked-only kinds have no rule yet)');
  end if;
  select * into r from public.court_rows where kind = kind_ and county = co and case_number = cn;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no such row: deposit it first with court_rows_deposit'); end if;
  if r.state <> 'matched' or (r.wpie_property_id is null and coalesce(r.parcel_id, '') = '') then
    return jsonb_build_object('ok', false, 'reason', 'the laptop has not tied that case to a house (state ' || r.state || '): a case goes on a card only once it is tied');
  end if;
  select * into l from public.leads where id = (p->>'lead_id')::uuid for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'no such card'); end if;
  if l.locked_to::text = 'colin' then return jsonb_build_object('ok', false, 'reason', 'this card is Colin''s: post it on the desk'); end if;
  -- the same house: the laptop's property id, else the parcel inside the county (never the address)
  same := (l.wpie_property_id is not null and l.wpie_property_id = r.wpie_property_id)
       or (coalesce(l.parcel_id, '') <> '' and coalesce(r.parcel_id, '') <> ''
           and public.parcel_same(l.parcel_id, r.parcel_id)
           and (coalesce(l.county, '') = '' or lower(btrim(l.county)) = lower(r.county)));
  if not same then
    return jsonb_build_object('ok', false, 'reason', 'that card is not the house this case is tied to (the case: parcel ' || coalesce(r.parcel_id, '?')
      || ', ' || r.county || '; the card: parcel ' || coalesce(nullif(l.parcel_id, ''), 'none on it') || '). A card with no parcel gets one from a "Parcel: ..." line in its notes.');
  end if;
  line := 'Court: ' || r.county || ' ' || r.case_number || ', ' || replace(kind_, '_', ' ') || coalesce(' filed ' || to_char(r.filed, 'YYYY-MM-DD'), '')
          || coalesce(', ' || nullif(btrim(r.status_text), ''), '') || ' (tied by the laptop: ' || coalesce(r.result_note, 'parcel ' || r.parcel_id) || ')';
  if position(r.case_number in coalesce(l.notes, '')) > 0 and why = any(coalesce(l.reasons_to_sell, '{}')) then
    return jsonb_build_object('ok', true, 'lead_id', l.id, 'already', true, 'note', 'that case and its reason are on the card already');
  end if;
  update public.leads
     set reasons_to_sell = coalesce((select array_agg(distinct x) from unnest(coalesce(reasons_to_sell, '{}') || array[why]) x), '{}'::text[]),
         stacked_at = case when why = any(coalesce(reasons_to_sell, '{}')) then stacked_at else now() end,
         notes = case when position(r.case_number in coalesce(notes, '')) > 0 then notes else concat_ws(' | ', notes, who || ': ' || line) end,
         updated_at = now()
   where id = l.id;
  return jsonb_build_object('ok', true, 'lead_id', l.id, 'reason_added', why, 'note', line);
end $function$;
