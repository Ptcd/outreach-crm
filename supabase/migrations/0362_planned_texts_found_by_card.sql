-- 0362: a card's planned texts are found by the card, not by reading every delivered text.
--
-- 2026-12-09. The day's list stopped building on 2026-12-08 (statement timeout, 120 s) and the
-- callers' morning lists failed the same way on 12-08 and 12-09. The build had slowed every day
-- since 11-18: 14 s, 45 s on 11-24, 70 s on 11-30, 99 s on 12-07, 124 s on 12-09.
--
-- Cause: followup_send_block asks, for every follow-up that is due, whether that card's first
-- text (and for step 3, its second) was delivered to that phone. planned_openers had no index
-- on lead_id, so each question read every delivered text there has ever been (13,643 rows on
-- 12-09, about 480 more each day) through planned_openers_send_idx. About 95 ms a call, 1,300
-- calls a build.
--
-- 0361 gave the job ten minutes. This removes the reason it needed them.
--
-- Built live CONCURRENTLY on 2026-12-09, outside a transaction; the file says a plain build so the test database,
-- which runs every migration in one go, can build it too. On the live database the index is already there.

create index if not exists planned_openers_lead_step_idx
  on public.planned_openers (lead_id, step);
