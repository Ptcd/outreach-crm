-- 0361: the day's text list gets ten minutes to build (2026-12-09).
--
-- text_day_build reads public.text_pool(now()), which judges every card (card_record_block, followup_send_block,
-- phone_is_shared, county_outside). On 2026-12-06 that took about 70 s; on 2026-12-09 it took 131 s. The server's
-- statement limit is 120 s (configuration file), so every quarter-hour run of wpie-the-day from 2026-12-08 on was
-- cancelled inside text_pool and no list was built: 4 texts went out on 12-08 and 4 on 12-09.
--
-- A SET inside the function does not move the timer of the statement already running, so the limit is set on the
-- cron command itself, ahead of the call. This buys room; it does not make text_pool faster.
-- Applied live at 4:20 PM on 12-09 (cron.alter_job), recorded here.

-- Guarded like 0349 so the test database (no pg_cron) still builds.
do $mig$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.alter_job(
      (select jobid from cron.job where jobname = 'wpie-the-day'),
      command := $$set statement_timeout = '600s'; select public.text_day_tick()$$
    );
  end if;
end $mig$;
