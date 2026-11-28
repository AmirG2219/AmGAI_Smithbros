-- Decision 2026-11-28 (AI-3): drafts are written when an email arrives and the owner is emailed about them,
-- bundled. notified_at marks a draft the owner has been told about, so each draft is announced once.
alter table public.email_drafts add column notified_at timestamptz;

create index email_drafts_awaiting_notice_idx on public.email_drafts (created_at)
  where notified_at is null and status = 'draft' and source = 'ai';
