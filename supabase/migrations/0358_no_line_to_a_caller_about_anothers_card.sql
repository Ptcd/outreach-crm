-- 0358: an agent's line to a caller about a card that is not that caller's is not posted.
--
-- 0357 hides such a line from the caller. Hidden is silent: on 2026-12-05 at 9:19 AM Grok wrote Tyler "two callbacks
-- for you today, since Thalia is off weekends", naming two of Thalia's cards with what each seller had said. Tyler
-- cannot open either card, and a card has one owner (0249): only a seller's call, a reply's ding or Colin moves one.
-- So the line is refused when it is written, and the agent is told why, instead of going into a thread where nobody
-- reads it. Colin's own lines are his to write. A caller's own lines are never checked.

create or replace function public.room_line_tag_trg()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare c text; bad text; nm text;
begin
  perform public.room_line_tag(array[new.id]);
  if tg_op = 'INSERT' and not public.room_is_caller(new.author) and coalesce(new.author, '') <> 'colin' then
    foreach c in array coalesce(new.to_whom, '{}'::text[]) loop
      if public.room_is_caller(c) and public.room_line_hers(new.id, c) then
        select string_agg(x.addr, ', ') into bad from (
          select rc.addr from public.room_line_cards rc where rc.message_id = new.id group by rc.addr
          having bool_and(coalesce(public.card_caller(rc.lead_id), public.card_owner_person(rc.lead_id)) is not null
                          and coalesce(public.card_caller(rc.lead_id), public.card_owner_person(rc.lead_id))::text <> c)) x;
        nm := initcap(public.room_name(c));
        raise exception 'Not posted. This line is to % and names a house that is not %''s card (%). A caller is told nothing about a card that is not theirs, and a card does not change hands by a note: write to the card''s own caller, or to Colin.', nm, nm, bad;
      end if;
    end loop;
  end if;
  return null;
end $function$;
