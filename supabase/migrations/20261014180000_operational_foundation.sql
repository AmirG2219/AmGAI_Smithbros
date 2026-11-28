-- Smith Bros Floors, Demo 1 database, operational foundation (final planned schema migration)
-- Tables: settings, events, audit_logs, outbox_jobs, job_runs, inbound_webhook_events
-- Also (deferred by earlier migrations / required by the architecture):
--   * demo_mode guards: test-pricing estimates and outbound delivery attempts (sections 5.3, 7)
--   * automatic, minimized audit rows for audit-required changes (sections 3E #23, 5, 9 #21)
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3E, 5, 6, 7, 8)
-- Depends on: migrations 1-5
--
-- Same conventions as migrations 1-5: UUID keys, RESTRICT foreign keys, text + CHECK statuses,
-- DB-managed timestamps, RLS enabled, writes only through the server API (service_role), no deletes.
-- n8n never gets database credentials: it calls protected backend endpoints, which write here as service_role.
-- No business configuration values are seeded. Until an admin records settings.demo_mode, every outbound
-- delivery attempt is refused (fail-safe).
--
-- Audit actor: the server sets transaction-local settings before audited writes:
--   select set_config('app.actor_user_id', '<app_users.id>', true);   -- omit for integration/system writes
--   select set_config('app.actor_kind', 'user' | 'integration' | 'system', true);
--   select set_config('app.request_id', '<request id>', true);
-- Without them the audit row is attributed to actor_kind 'system'.

-- ---------------------------------------------------------------------------
-- 21 settings: client configuration (non-secret)
-- ---------------------------------------------------------------------------

create table public.settings (
  id uuid not null default gen_random_uuid(),
  key text not null,
  value jsonb not null,
  schema_version integer not null default 1,
  updated_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint settings_pkey primary key (id),
  constraint settings_key_key unique (key),
  constraint settings_updated_by_fkey
    foreign key (updated_by) references public.app_users (id) on delete restrict,
  constraint settings_key_format_check check (key ~ '^[a-z][a-z0-9_]*$'),
  -- Secrets belong in environment/secret management, never here.
  constraint settings_key_not_secret_check
    check (key !~ '(secret|token|password|passwd|api_?key|private_?key|credential)'),
  constraint settings_value_not_null_check check (jsonb_typeof(value) <> 'null'),
  constraint settings_schema_version_check check (schema_version > 0)
);
comment on table public.settings is
  'Client-specific, non-secret configuration. Each key''s payload is validated by server code against its '
  'schema_version; demo_mode is also validated here. Changes are audited automatically.';
comment on column public.settings.value is
  'demo_mode: {"enabled": boolean, "recipient_allowlist": [lowercase trimmed addresses]}. While enabled, outbound '
  'delivery attempts are only allowed to allowlisted recipients. No row = no outbound delivery at all.';
create index settings_updated_by_idx on public.settings (updated_by) where updated_by is not null;
create function private.guard_setting_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  allowlist jsonb;
begin
  if tg_op = 'UPDATE' and new.key is distinct from old.key then
    raise exception 'settings: key is immutable' using errcode = '23000';
  end if;

  if new.key = 'demo_mode' then
    allowlist := coalesce(new.value -> 'recipient_allowlist', '[]'::jsonb);
    if jsonb_typeof(new.value) <> 'object'
       or jsonb_typeof(new.value -> 'enabled') is distinct from 'boolean'
       or jsonb_typeof(allowlist) <> 'array'
       or (new.value - 'enabled' - 'recipient_allowlist') <> '{}'::jsonb then
      raise exception 'settings: demo_mode must be {"enabled": boolean, "recipient_allowlist": [addresses]}'
        using errcode = '23514';
    end if;

    if exists (
         select 1 from pg_catalog.jsonb_array_elements(allowlist) e
         where jsonb_typeof(e) <> 'string'
            or (e #>> '{}') = ''
            or (e #>> '{}') <> lower(btrim(e #>> '{}'))) then
      raise exception 'settings: demo_mode.recipient_allowlist entries must be non-empty lowercase trimmed strings'
        using errcode = '23514';
    end if;

    -- Switching demo mode (or its allowlist) is an attributable admin action.
    if not exists (
         select 1 from public.app_users u
         where u.id = new.updated_by and u.is_active and u.role = 'admin') then
      raise exception 'settings: demo_mode changes require updated_by = an active admin' using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_setting_write() from public;
create trigger settings_guard_write
  before insert or update on public.settings
  for each row execute function private.guard_setting_write();
create trigger settings_set_updated_at
  before update on public.settings
  for each row execute function private.set_updated_at();
create trigger settings_no_delete
  before delete on public.settings
  for each row execute function private.prevent_row_modification();
create trigger settings_no_truncate
  before truncate on public.settings
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 22 events: readable customer/project activity timeline (append-only)
-- ---------------------------------------------------------------------------

create table public.events (
  id uuid not null default gen_random_uuid(),
  contact_id uuid,
  project_id uuid,
  event_type text not null,
  summary text not null,
  details jsonb not null default '{}'::jsonb,
  actor_user_id uuid,
  source text not null,
  created_at timestamptz not null default now(),
  constraint events_pkey primary key (id),
  constraint events_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  constraint events_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  -- When both are present, the project must belong to that contact (MATCH SIMPLE: skipped if either is null).
  constraint events_project_contact_fkey
    foreign key (project_id, contact_id) references public.projects (id, contact_id) on delete restrict,
  constraint events_actor_user_id_fkey
    foreign key (actor_user_id) references public.app_users (id) on delete restrict,
  constraint events_subject_check check (contact_id is not null or project_id is not null),
  constraint events_event_type_format_check check (event_type ~ '^[a-z][a-z0-9_.]*$'),
  constraint events_summary_check check (btrim(summary) <> '' and char_length(summary) <= 500),
  constraint events_details_check check (jsonb_typeof(details) = 'object' and pg_column_size(details) <= 8192),
  constraint events_source_not_blank_check check (btrim(source) <> '')
);
comment on table public.events is
  'Append-only customer/project timeline with readable, minimal detail. Records only what actually happened.';
create index events_project_id_created_at_idx
  on public.events (project_id, created_at desc) where project_id is not null;
create index events_contact_id_created_at_idx
  on public.events (contact_id, created_at desc) where contact_id is not null;
create index events_actor_user_id_idx on public.events (actor_user_id) where actor_user_id is not null;
create trigger events_append_only
  before update or delete on public.events
  for each row execute function private.prevent_row_modification();
create trigger events_no_truncate
  before truncate on public.events
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 23 audit_logs: append-only privileged/business change history
-- ---------------------------------------------------------------------------

create table public.audit_logs (
  id uuid not null default gen_random_uuid(),
  actor_user_id uuid,
  actor_kind text not null,
  entity_table text not null,
  entity_id uuid not null,
  operation text not null,
  changes jsonb not null default '{}'::jsonb,
  request_id text,
  created_at timestamptz not null default now(),
  constraint audit_logs_pkey primary key (id),
  constraint audit_logs_actor_user_id_fkey
    foreign key (actor_user_id) references public.app_users (id) on delete restrict,
  constraint audit_logs_actor_kind_check check (actor_kind in ('user', 'integration', 'system')),
  constraint audit_logs_actor_check check ((actor_kind = 'user') = (actor_user_id is not null)),
  constraint audit_logs_entity_table_format_check check (entity_table ~ '^[a-z][a-z0-9_]*$'),
  constraint audit_logs_operation_not_blank_check check (btrim(operation) <> ''),
  constraint audit_logs_changes_object_check check (jsonb_typeof(changes) = 'object'),
  constraint audit_logs_request_id_not_blank_check check (request_id is null or btrim(request_id) <> '')
);
comment on table public.audit_logs is
  'Append-only. Minimized/redacted change summaries (no message bodies, addresses or free-text PII). '
  'Core audit-required changes are recorded automatically by triggers; the server adds operation-level rows '
  '(e.g. reasons) itself. Not a substitute for a retention policy.';
create index audit_logs_entity_table_entity_id_created_at_idx
  on public.audit_logs (entity_table, entity_id, created_at desc);
create index audit_logs_actor_user_id_created_at_idx
  on public.audit_logs (actor_user_id, created_at desc) where actor_user_id is not null;
create index audit_logs_created_at_idx on public.audit_logs (created_at desc);
create trigger audit_logs_append_only
  before update or delete on public.audit_logs
  for each row execute function private.prevent_row_modification();
create trigger audit_logs_no_truncate
  before truncate on public.audit_logs
  for each statement execute function private.prevent_row_modification();
-- Generic audit trigger. TG_ARGV = the (non-PII) columns to record. INSERT records their values;
-- UPDATE records old/new only for those that changed, and writes nothing if none did.
create function private.audit_row_change()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  new_row jsonb := to_jsonb(new);
  old_row jsonb;
  diff jsonb := '{}'::jsonb;
  col text;
  actor uuid := nullif(current_setting('app.actor_user_id', true), '')::uuid;
  kind text := nullif(current_setting('app.actor_kind', true), '');
begin
  if tg_op = 'UPDATE' then
    old_row := to_jsonb(old);
  end if;

  foreach col in array tg_argv loop
    if tg_op = 'INSERT' then
      diff := diff || jsonb_build_object(col, new_row -> col);
    elsif (old_row -> col) is distinct from (new_row -> col) then
      diff := diff || jsonb_build_object(col, jsonb_build_object('old', old_row -> col, 'new', new_row -> col));
    end if;
  end loop;

  if tg_op = 'UPDATE' and diff = '{}'::jsonb then
    return null;
  end if;

  insert into public.audit_logs (actor_user_id, actor_kind, entity_table, entity_id, operation, changes, request_id)
  values (actor, coalesce(kind, case when actor is null then 'system' else 'user' end),
          tg_table_name, (new_row ->> 'id')::uuid, lower(tg_op), diff,
          nullif(current_setting('app.request_id', true), ''));

  return null;
end;
$$;
revoke all on function private.audit_row_change() from public;
create trigger app_users_audit after insert or update on public.app_users
  for each row execute function private.audit_row_change('role', 'is_active');
create trigger projects_audit after insert or update on public.projects
  for each row execute function private.audit_row_change('stage', 'review_status');
create trigger pricing_rules_audit after insert or update on public.pricing_rules
  for each row execute function private.audit_row_change('version', 'status', 'is_placeholder', 'approved_by', 'approved_at');
create trigger estimates_audit after insert or update on public.estimates
  for each row execute function private.audit_row_change(
    'status', 'price_min', 'price_max', 'currency_code', 'pricing_rule_id', 'approved_by', 'approved_at', 'sent_at');
create trigger final_quotes_audit after insert or update on public.final_quotes
  for each row execute function private.audit_row_change(
    'status', 'subtotal_amount', 'tax_amount', 'currency_code', 'approved_by', 'approved_at', 'sent_at',
    'accepted_at', 'acceptance_recorded_by');
create trigger appointments_audit after insert or update on public.appointments
  for each row execute function private.audit_row_change('status', 'start_at', 'end_at', 'timezone', 'cancelled_at');
create trigger consent_events_audit after insert on public.consent_events
  for each row execute function private.audit_row_change(
    'contact_id', 'channel', 'purpose', 'event_type', 'legal_basis', 'source', 'recorded_by');
create trigger suppressions_audit after insert or update on public.suppressions
  for each row execute function private.audit_row_change(
    'contact_id', 'channel', 'scope', 'reason', 'source', 'cleared_at', 'cleared_by');
create trigger campaigns_audit after insert or update on public.campaigns
  for each row execute function private.audit_row_change(
    'status', 'content_revision', 'approved_revision', 'approved_by', 'approved_at');
create trigger agreement_template_versions_audit after insert or update on public.agreement_template_versions
  for each row execute function private.audit_row_change('status', 'template_sha256', 'approved_by', 'approved_at');
create trigger agreements_audit after insert or update on public.agreements
  for each row execute function private.audit_row_change(
    'status', 'document_type', 'template_version_id', 'final_quote_id', 'sent_at', 'verified_by', 'verified_at');
create trigger agreement_documents_audit after insert or update on public.agreement_documents
  for each row execute function private.audit_row_change(
    'agreement_id', 'document_kind', 'revision_number', 'sha256', 'uploaded_by', 'signed_at', 'verified_by', 'verified_at');
-- The setting value is not copied (it may hold addresses); key/version/actor and the change itself are recorded.
create trigger settings_audit after insert or update on public.settings
  for each row execute function private.audit_row_change('key', 'schema_version', 'updated_by');
-- ---------------------------------------------------------------------------
-- 24 outbox_jobs: durable automation queue / transactional outbox
-- ---------------------------------------------------------------------------

create table public.outbox_jobs (
  id uuid not null default gen_random_uuid(),
  job_type text not null,
  aggregate_type text not null,
  aggregate_id uuid not null,
  idempotency_key text not null,
  payload jsonb not null default '{}'::jsonb,
  status text not null default 'pending',
  attempt_count integer not null default 0,
  max_attempts integer not null,
  available_at timestamptz not null default now(),
  lease_until timestamptz,
  last_error_code text,
  last_error_summary text,
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint outbox_jobs_pkey primary key (id),
  constraint outbox_jobs_idempotency_key_key unique (idempotency_key),
  constraint outbox_jobs_job_type_format_check check (job_type ~ '^[a-z][a-z0-9_.]*$'),
  constraint outbox_jobs_aggregate_type_format_check check (aggregate_type ~ '^[a-z][a-z0-9_]*$'),
  constraint outbox_jobs_idempotency_key_not_blank_check check (btrim(idempotency_key) <> ''),
  -- IDs and minimal non-sensitive instructions only.
  constraint outbox_jobs_payload_check check (jsonb_typeof(payload) = 'object' and pg_column_size(payload) <= 4096),
  constraint outbox_jobs_status_check check (status in (
    'pending', 'leased', 'dispatched', 'completed', 'retry_wait', 'dead', 'cancelled'
  )),
  constraint outbox_jobs_attempts_check check (
    attempt_count >= 0 and max_attempts > 0 and attempt_count <= max_attempts
  ),
  -- leased = claimed by the dispatcher; dispatched = handed to n8n, awaiting the protected callback. Both expire.
  constraint outbox_jobs_lease_check check ((status in ('leased', 'dispatched')) = (lease_until is not null)),
  constraint outbox_jobs_completed_check check ((status = 'completed') = (completed_at is not null)),
  constraint outbox_jobs_error_check check (
    (status not in ('retry_wait', 'dead') or last_error_code is not null)
    and (last_error_code is null or btrim(last_error_code) <> '')
    and (last_error_summary is null or char_length(last_error_summary) <= 1000)
  )
);
comment on table public.outbox_jobs is
  'Transactional outbox: created in the same transaction as the business row. A dispatcher leases due jobs '
  '(FOR UPDATE SKIP LOCKED), sends to n8n, and n8n confirms via a protected callback. Job completion is not proof '
  'of external delivery. Errors must not contain secrets or message bodies.';
comment on column public.outbox_jobs.attempt_count is
  'Incremented exactly when a job is leased; job_runs.attempt_number refers to it.';
-- Dispatcher work queue: due jobs.
create index outbox_jobs_due_idx
  on public.outbox_jobs (available_at) where status in ('pending', 'retry_wait');
-- Expired lease / overdue callback sweep.
create index outbox_jobs_lease_until_idx
  on public.outbox_jobs (lease_until) where status in ('leased', 'dispatched');
create index outbox_jobs_status_available_at_idx on public.outbox_jobs (status, available_at);
create index outbox_jobs_aggregate_idx on public.outbox_jobs (aggregate_type, aggregate_id, created_at desc);
create function private.guard_outbox_job_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'pending' or new.attempt_count <> 0 then
      raise exception 'outbox_jobs: a job must start as pending with attempt_count 0' using errcode = '23000';
    end if;
    return new;
  end if;

  if new.job_type is distinct from old.job_type
     or new.aggregate_type is distinct from old.aggregate_type
     or new.aggregate_id is distinct from old.aggregate_id
     or new.idempotency_key is distinct from old.idempotency_key
     or new.payload is distinct from old.payload then
    raise exception 'outbox_jobs: job identity and payload are immutable' using errcode = '23000';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'pending' and new.status in ('leased', 'cancelled'))
       or (old.status = 'leased' and new.status in ('dispatched', 'completed', 'retry_wait', 'dead'))
       or (old.status = 'dispatched' and new.status in ('completed', 'retry_wait', 'dead'))
       or (old.status = 'retry_wait' and new.status in ('leased', 'dead', 'cancelled'))
       -- Manual requeue after an outage: only with a raised max_attempts.
       or (old.status = 'dead' and new.status = 'pending' and new.max_attempts > old.attempt_count)) then
    raise exception 'outbox_jobs: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  if new.status = 'leased' and old.status is distinct from 'leased' then
    if new.attempt_count <> old.attempt_count + 1 then
      raise exception 'outbox_jobs: leasing must increment attempt_count by one' using errcode = '23000';
    end if;
  elsif new.attempt_count <> old.attempt_count then
    raise exception 'outbox_jobs: attempt_count changes only when a job is leased' using errcode = '23000';
  end if;

  if new.max_attempts < old.max_attempts then
    raise exception 'outbox_jobs: max_attempts cannot decrease' using errcode = '23000';
  end if;

  if old.status in ('completed', 'cancelled') then
    raise exception 'outbox_jobs: a % job is final', old.status using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_outbox_job_write() from public;
create trigger outbox_jobs_guard_write
  before insert or update on public.outbox_jobs
  for each row execute function private.guard_outbox_job_write();
create trigger outbox_jobs_set_updated_at
  before update on public.outbox_jobs
  for each row execute function private.set_updated_at();
create trigger outbox_jobs_no_delete
  before delete on public.outbox_jobs
  for each row execute function private.prevent_row_modification();
create trigger outbox_jobs_no_truncate
  before truncate on public.outbox_jobs
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 25 job_runs: attempt-level execution history
-- ---------------------------------------------------------------------------

create table public.job_runs (
  id uuid not null default gen_random_uuid(),
  outbox_job_id uuid not null,
  attempt_number integer not null,
  workflow_name text not null,
  external_execution_id text,
  status text not null default 'started',
  error_code text,
  error_summary text,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint job_runs_pkey primary key (id),
  constraint job_runs_outbox_job_id_fkey
    foreign key (outbox_job_id) references public.outbox_jobs (id) on delete restrict,
  constraint job_runs_outbox_job_id_attempt_number_key unique (outbox_job_id, attempt_number),
  constraint job_runs_attempt_number_check check (attempt_number > 0),
  constraint job_runs_workflow_name_not_blank_check check (btrim(workflow_name) <> ''),
  constraint job_runs_external_execution_id_not_blank_check
    check (external_execution_id is null or btrim(external_execution_id) <> ''),
  constraint job_runs_status_check check (status in ('started', 'succeeded', 'failed', 'timed_out')),
  constraint job_runs_finished_check check (
    (status = 'started') = (finished_at is null) and (finished_at is null or finished_at >= started_at)
  ),
  -- Never secrets or customer message bodies in failure summaries.
  constraint job_runs_error_check check (
    (status <> 'failed' or error_code is not null)
    and (status in ('failed', 'timed_out') or (error_code is null and error_summary is null))
    and (error_code is null or btrim(error_code) <> '')
    and (error_summary is null or char_length(error_summary) <= 1000)
  )
);
comment on table public.job_runs is
  'One row per execution attempt of an outbox job. Terminal rows are immutable.';
-- (outbox_job_id, attempt_number) is covered by its unique constraint.
create index job_runs_status_started_at_idx on public.job_runs (status, started_at desc);
-- Callback dedup: one run per external (n8n) execution.
create unique index job_runs_workflow_external_execution_id_key
  on public.job_runs (workflow_name, external_execution_id) where external_execution_id is not null;
create function private.guard_job_run_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not exists (
         select 1 from public.outbox_jobs j
         where j.id = new.outbox_job_id and new.attempt_number <= j.attempt_count) then
      raise exception 'job_runs: attempt_number must refer to a leased attempt of the job' using errcode = '23000';
    end if;
    return new;
  end if;

  if new.outbox_job_id is distinct from old.outbox_job_id
     or new.attempt_number is distinct from old.attempt_number
     or new.workflow_name is distinct from old.workflow_name
     or new.started_at is distinct from old.started_at
     or (old.external_execution_id is not null and new.external_execution_id is distinct from old.external_execution_id) then
    raise exception 'job_runs: run identity is immutable' using errcode = '23000';
  end if;

  if old.status <> 'started' then
    raise exception 'job_runs: a % run is final', old.status using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_job_run_write() from public;
create trigger job_runs_guard_write
  before insert or update on public.job_runs
  for each row execute function private.guard_job_run_write();
create trigger job_runs_set_updated_at
  before update on public.job_runs
  for each row execute function private.set_updated_at();
create trigger job_runs_no_delete
  before delete on public.job_runs
  for each row execute function private.prevent_row_modification();
create trigger job_runs_no_truncate
  before truncate on public.job_runs
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 26 inbound_webhook_events: verified provider event dedup (minimal reference, no raw payload)
-- ---------------------------------------------------------------------------

create table public.inbound_webhook_events (
  id uuid not null default gen_random_uuid(),
  provider text not null,
  provider_event_id text not null,
  event_type text not null,
  status text not null default 'received',
  resource_id text,
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  error_summary text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint inbound_webhook_events_pkey primary key (id),
  -- Replays of the same provider event are rejected.
  constraint inbound_webhook_events_provider_event_key unique (provider, provider_event_id),
  constraint inbound_webhook_events_provider_not_blank_check check (btrim(provider) <> ''),
  constraint inbound_webhook_events_provider_event_id_not_blank_check check (btrim(provider_event_id) <> ''),
  constraint inbound_webhook_events_event_type_not_blank_check check (btrim(event_type) <> ''),
  constraint inbound_webhook_events_resource_id_not_blank_check check (resource_id is null or btrim(resource_id) <> ''),
  constraint inbound_webhook_events_status_check check (status in ('received', 'processed', 'ignored', 'failed')),
  constraint inbound_webhook_events_processed_check check (
    (status = 'received') = (processed_at is null) and (processed_at is null or processed_at >= received_at)
  ),
  constraint inbound_webhook_events_error_check check (
    (status <> 'failed' or error_summary is not null)
    and (error_summary is null or (btrim(error_summary) <> '' and char_length(error_summary) <= 1000))
  )
);
comment on table public.inbound_webhook_events is
  'Rows are inserted only after the provider signature/authentication has been verified by the server. '
  'Stores a minimal event reference, not the raw payload. Handlers must be idempotent and order-tolerant.';
create index inbound_webhook_events_status_received_at_idx
  on public.inbound_webhook_events (status, received_at) where status in ('received', 'failed');
create index inbound_webhook_events_resource_idx
  on public.inbound_webhook_events (provider, resource_id) where resource_id is not null;
create function private.guard_inbound_webhook_event_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.provider is distinct from old.provider
     or new.provider_event_id is distinct from old.provider_event_id
     or new.event_type is distinct from old.event_type
     or new.resource_id is distinct from old.resource_id
     or new.received_at is distinct from old.received_at then
    raise exception 'inbound_webhook_events: event reference is immutable' using errcode = '23000';
  end if;

  -- processed / ignored are terminal; a failed event may be retried to a final outcome.
  if new.status is distinct from old.status and not (
       (old.status = 'received' and new.status in ('processed', 'ignored', 'failed'))
       or (old.status = 'failed' and new.status in ('processed', 'ignored'))) then
    raise exception 'inbound_webhook_events: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  if old.status in ('processed', 'ignored') then
    raise exception 'inbound_webhook_events: a % event is final', old.status using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_inbound_webhook_event_update() from public;
create trigger inbound_webhook_events_guard_update
  before update on public.inbound_webhook_events
  for each row execute function private.guard_inbound_webhook_event_update();
create trigger inbound_webhook_events_set_updated_at
  before update on public.inbound_webhook_events
  for each row execute function private.set_updated_at();
create trigger inbound_webhook_events_no_delete
  before delete on public.inbound_webhook_events
  for each row execute function private.prevent_row_modification();
create trigger inbound_webhook_events_no_truncate
  before truncate on public.inbound_webhook_events
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- Demo-mode guards (deferred by migration 2; sections 5.3 and 7)
-- ---------------------------------------------------------------------------

-- A test (placeholder) pricing rule may back an approved/sent estimate only while demo mode is enabled.
create function private.guard_estimate_demo_mode()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status in ('approved', 'sent')
     and (tg_op = 'INSERT' or old.status is distinct from new.status)
     and exists (select 1 from public.pricing_rules r where r.id = new.pricing_rule_id and r.status = 'test')
     and not exists (
       select 1 from public.settings s
       where s.key = 'demo_mode' and (s.value ->> 'enabled')::boolean) then
    raise exception 'estimates: a test pricing rule can only be used while demo_mode is enabled'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_estimate_demo_mode() from public;
create trigger estimates_guard_demo_mode
  before insert or update on public.estimates
  for each row execute function private.guard_estimate_demo_mode();
-- Every outbound delivery attempt (the send boundary) is checked: demo_mode must be configured, and while it is
-- enabled the recipient must be on the allowlist. The server still rechecks consent/suppression itself.
create function private.guard_message_delivery_demo_mode()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  demo jsonb;
  recipient text;
begin
  select s.value into demo from public.settings s where s.key = 'demo_mode';
  if demo is null then
    raise exception 'message_deliveries: demo_mode is not configured; outbound delivery is blocked'
      using errcode = '23000';
  end if;

  if (demo ->> 'enabled')::boolean then
    select lower(btrim(m.recipient_address)) into recipient from public.messages m where m.id = new.message_id;
    if recipient is null or not (coalesce(demo -> 'recipient_allowlist', '[]'::jsonb) ? recipient) then
      raise exception 'message_deliveries: demo_mode is enabled and the recipient is not allowlisted'
        using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_message_delivery_demo_mode() from public;
create trigger message_deliveries_guard_demo_mode
  before insert on public.message_deliveries
  for each row execute function private.guard_message_delivery_demo_mode();
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security (same matrix as migrations 1-5)
--   anon          : nothing
--   authenticated : SELECT via RLS for active admins only (support: no routine access; redacted diagnostics
--                   for support are a later, explicit decision)
--   service_role  : server API; events/audit_logs SELECT/INSERT only (append-only);
--                   others SELECT/INSERT/UPDATE; no DELETE/TRUNCATE anywhere
-- ---------------------------------------------------------------------------

alter table public.settings enable row level security;
alter table public.events enable row level security;
alter table public.audit_logs enable row level security;
alter table public.outbox_jobs enable row level security;
alter table public.job_runs enable row level security;
alter table public.inbound_webhook_events enable row level security;
revoke all on table public.settings, public.events, public.audit_logs, public.outbox_jobs, public.job_runs,
  public.inbound_webhook_events
  from public, anon, authenticated, service_role;
grant select on table public.settings, public.events, public.audit_logs, public.outbox_jobs, public.job_runs,
  public.inbound_webhook_events
  to authenticated;
grant select, insert on table public.events, public.audit_logs to service_role;
grant select, insert, update on table public.settings, public.outbox_jobs, public.job_runs,
  public.inbound_webhook_events
  to service_role;
create policy settings_select_admin
  on public.settings for select to authenticated
  using ((select private.is_active_admin()));
create policy events_select_admin
  on public.events for select to authenticated
  using ((select private.is_active_admin()));
create policy audit_logs_select_admin
  on public.audit_logs for select to authenticated
  using ((select private.is_active_admin()));
create policy outbox_jobs_select_admin
  on public.outbox_jobs for select to authenticated
  using ((select private.is_active_admin()));
create policy job_runs_select_admin
  on public.job_runs for select to authenticated
  using ((select private.is_active_admin()));
create policy inbound_webhook_events_select_admin
  on public.inbound_webhook_events for select to authenticated
  using ((select private.is_active_admin()));
