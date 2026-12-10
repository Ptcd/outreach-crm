-- 0363: the callers' morning lists get ten minutes, like the day's texts (0361).
--
-- 2026-12-09. power_lists_morning calls the same follow-up check the day's list does, and its
-- 5:35 AM and 6:35 AM tries were both cancelled at the server's 120 s limit on 12-07, 12-08 and
-- 12-09: no ranked call list for either caller on those three mornings, and nobody was told.
-- With the index from 0362 a run takes about 90 s; this keeps it from being cut off again.
-- A SET inside the function does not re-arm the timer, so it goes in the job's command.

-- Guarded like 0349 so the test database (no pg_cron) still builds.
do $mig$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.alter_job(
      (select jobid from cron.job where jobname = 'wpie-power-lists'),
      command := (select case when command like 'set statement_timeout%' then command
                              else 'set statement_timeout = ''600s''; ' || command end
                  from cron.job where jobname = 'wpie-power-lists')
    );
  end if;
end $mig$;
