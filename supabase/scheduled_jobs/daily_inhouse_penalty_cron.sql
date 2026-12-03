-- Run after migration 0016_daily_inhouse_penalty_assessment.sql.
-- Supabase databases use UTC by default, so this runs at 12:05 AM Manila time.
create extension if not exists pg_cron with schema pg_catalog;

select cron.unschedule(jobid)
from cron.job
where jobname = 'daily-inhouse-loan-penalties';

select cron.schedule(
  'daily-inhouse-loan-penalties',
  '5 16 * * *',
  $$select public.run_daily_inhouse_penalty_assessment();$$
);
