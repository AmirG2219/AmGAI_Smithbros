-- Decision 2026-11-28 (docs/decisions/2026-11-28-product-and-architecture.md, Q9):
-- drop tables no sold feature uses. All three were empty and unreferenced by app code.
-- - outbox_jobs / job_runs: built for an outbox dispatcher we decided not to build
--   (schedules move to Vercel Cron; repeat sends are blocked by message_deliveries.idempotency_key).
-- - inbound_webhook_events: duplicate webhooks are handled by unique external ids on the
--   business rows themselves (e.g. appointments (provider, external_event_id), Gmail message id).

drop table if exists public.job_runs;
drop table if exists public.outbox_jobs;
drop table if exists public.inbound_webhook_events;

drop function if exists private.guard_job_run_write();
drop function if exists private.guard_outbox_job_write();
drop function if exists private.guard_inbound_webhook_event_update();
