-- 0354: a figure waiting on Grok's approval stays asked.
--
-- 407 N Stone Street, Augusta, 2026-12-03 to 12-04: the seller's own words about the house gave the rule's figure
-- ($84,800), the clock asked for it, and the next pass of the clock took the ask back, and the one after asked again:
-- 59 times in 29 hours. text_offer_refresh takes an ask back when the offer's step is no longer one that waits on a
-- yes ("something the ask stood on is gone"), and its list of waiting steps was written before 0345 gave Grok the
-- approval: 'approve' was not in it. So for half of every hour the step read "the number goes to Colin on the next
-- pass" (it never did) and Grok saw the approval only in the other half. Nobody was pinged; nothing was texted.
--
-- 'approve' now counts as waiting, in both places: the ask stands until it is approved, and a figure that changes
-- while it waits is asked again once.

CREATE OR REPLACE FUNCTION public.text_offer_refresh(p_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o public.text_offers; x jsonb; v jsonb; n numeric; kind text;
begin
  select * into o from public.text_offers where id = p_id for update;
  if not found or o.status <> 'open' then return; end if;
  x := public.text_offer_numbers(o.arv, o.sqft, o.repair_items, o.repair_level);
  if coalesce((x->>'ok')::boolean, false) then
    update public.text_offers set repairs = (x->>'repairs')::numeric, repairs_basis = x->>'repairs_basis', lao = (x->>'lao')::numeric,
           mao = (x->>'mao')::numeric, wholesale = (x->>'wholesale')::numeric where id = p_id;
  else
    update public.text_offers set repairs = nullif(x->>'repairs', '')::numeric, repairs_basis = x->>'repairs_basis', lao = null, mao = null, wholesale = null where id = p_id;
  end if;
  select * into o from public.text_offers where id = p_id;
  if o.ok_at is not null then return; end if;                       -- a number is out or OK'd: only a counter asks again
  v := public.text_offer_view(o, p_now);
  if v->>'step' = 'ask_colin' or (v->>'step' in ('colin', 'approve') and o.ask_kind in ('first', 'their_number')) then
    if o.their_number is not null and o.their_number <= o.lao then n := o.their_number; kind := 'their_number';
    else n := o.lao; kind := 'first'; end if;
    if o.asked_at is null or o.ask_number is distinct from n then
      update public.text_offers set ask_number = n, ask_kind = kind, asked_at = p_now, colin_pinged_at = null, colin_reminded_at = null,
             colin_said = null,
             rounds = rounds || jsonb_build_object('at', p_now, 'what', 'asked', 'kind', kind, 'number', n)
       where id = p_id;
    end if;
  elsif o.asked_at is not null and o.ask_kind in ('first', 'their_number') and v->>'step' not in ('colin', 'approve', 'passed', 'answer_colin') then
    -- something the ask stood on is gone (the comp set, the repair figure): take the ask back
    update public.text_offers set asked_at = null, ask_number = null, ask_kind = null, colin_pinged_at = null where id = p_id;
  end if;
end $function$;
