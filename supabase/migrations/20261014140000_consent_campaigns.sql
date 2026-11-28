-- Smith Bros Floors, Demo 1 database, Batch 2 (part 2)
-- Tables: consent_events, suppressions, campaigns, campaign_recipients
-- Also: the deferred FK messages.campaign_recipient_id -> campaign_recipients.id
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3C, 4, 5, 6, 8)
-- Depends on: migrations 1-3 (20261013045627, 20261013050949, 20261014120000)
--
-- Same conventions as migrations 1-3: UUID keys, RESTRICT foreign keys, text + CHECK statuses,
-- DB-managed timestamps, RLS enabled, writes only through the server API (service_role), no deletes.
--
-- Campaign approval model enforced here:
--   * Content (campaign instructions/filter and each recipient's exact email) is editable only while the
--     campaign is 'draft'. Review happens on frozen content ('ready_for_review').
--   * Approval is recorded by an active admin and bound to content_revision. Reopening an approved
--     campaign for edits returns it to 'draft', clears the approval and bumps content_revision.
--   * A recipient can be queued only while the campaign is 'sending' and only with the approved revision.
-- Consent/suppression eligibility, demo-mode allowlisting and the actual send are server-side checks at
-- dispatch time (section 5.6); they are not automated here.

-- ---------------------------------------------------------------------------
-- 12 consent_events: append-only consent evidence, tied to the address at the time
-- ---------------------------------------------------------------------------

create table public.consent_events (
  id uuid not null default gen_random_uuid(),
  contact_id uuid not null,
  channel text not null,
  purpose text not null,
  event_type text not null,
  legal_basis text,
  source text not null,
  address_normalized text not null,
  evidence jsonb,
  occurred_at timestamptz not null,
  valid_until timestamptz,
  recorded_by uuid,
  created_at timestamptz not null default now(),
  constraint consent_events_pkey primary key (id),
  constraint consent_events_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  constraint consent_events_recorded_by_fkey
    foreign key (recorded_by) references public.app_users (id) on delete restrict,
  constraint consent_events_channel_check check (channel in ('email', 'sms')),
  constraint consent_events_purpose_not_blank_check check (btrim(purpose) <> ''),
  constraint consent_events_event_type_check check (event_type in ('granted', 'withdrawn', 'evidence_updated')),
  constraint consent_events_legal_basis_check check (legal_basis in ('express', 'implied', 'other_verified')),
  constraint consent_events_source_not_blank_check check (btrim(source) <> ''),
  constraint consent_events_address_not_blank_check check (btrim(address_normalized) <> ''),
  -- Same email normalization rule as contacts.email_normalized; phone normalization is server-defined.
  constraint consent_events_email_normalized_check
    check (channel <> 'email' or address_normalized = lower(btrim(address_normalized))),
  constraint consent_events_evidence_object_check check (evidence is null or jsonb_typeof(evidence) = 'object'),
  constraint consent_events_valid_until_check check (valid_until is null or valid_until > occurred_at)
);
comment on table public.consent_events is
  'Append-only consent history (not a current-consent flag). Eligibility is derived per message at send time '
  'from evidence, expiry, legal scope and suppressions. Corrections are new evidence_updated/withdrawn events.';
comment on column public.consent_events.legal_basis is
  'express / implied / other_verified. Never assigned automatically on imports.';
comment on column public.consent_events.address_normalized is
  'The destination address at the time of consent; consent does not follow a contact to a new address.';
create index consent_events_contact_channel_address_occurred_at_idx
  on public.consent_events (contact_id, channel, address_normalized, occurred_at desc);
-- Send-time eligibility lookup by destination address.
create index consent_events_channel_address_occurred_at_idx
  on public.consent_events (channel, address_normalized, occurred_at desc);
create index consent_events_recorded_by_idx
  on public.consent_events (recorded_by) where recorded_by is not null;
create trigger consent_events_append_only
  before update or delete on public.consent_events
  for each row execute function private.prevent_row_modification();
create trigger consent_events_no_truncate
  before truncate on public.consent_events
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 13 suppressions: destination-address-level blocklist
-- ---------------------------------------------------------------------------

create table public.suppressions (
  id uuid not null default gen_random_uuid(),
  contact_id uuid,
  channel text not null,
  address_normalized text not null,
  scope text not null,
  reason text not null,
  source text not null,
  suppressed_at timestamptz not null default now(),
  cleared_at timestamptz,
  cleared_by uuid,
  clear_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint suppressions_pkey primary key (id),
  constraint suppressions_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  constraint suppressions_cleared_by_fkey
    foreign key (cleared_by) references public.app_users (id) on delete restrict,
  constraint suppressions_channel_check check (channel in ('email', 'sms')),
  constraint suppressions_address_not_blank_check check (btrim(address_normalized) <> ''),
  constraint suppressions_email_normalized_check
    check (channel <> 'email' or address_normalized = lower(btrim(address_normalized))),
  constraint suppressions_scope_check check (scope in ('marketing', 'all_outbound')),
  constraint suppressions_reason_check check (reason in ('unsubscribe', 'bounce', 'complaint', 'manual')),
  constraint suppressions_source_not_blank_check check (btrim(source) <> ''),
  -- Clearing is an authorized, documented staff action: who, when and why are all required.
  constraint suppressions_cleared_complete_check check (
    (cleared_at is null and cleared_by is null and clear_reason is null)
    or (cleared_at is not null and cleared_by is not null and clear_reason is not null and btrim(clear_reason) <> '')
  ),
  constraint suppressions_cleared_after_check check (cleared_at is null or cleared_at >= suppressed_at)
);
comment on table public.suppressions is
  'Address-level blocklist; applies regardless of contact re-imports. A marketing unsubscribe is not automatically '
  'an all_outbound suppression; bounces/complaints may warrant all_outbound. Rows are never deleted, only cleared.';
comment on column public.suppressions.cleared_by is
  'Added beyond the logical contract so that clearing is attributable (section 3C: authorized, documented reason).';
-- One active suppression per (channel, address, scope); also the send-time lookup.
create unique index suppressions_active_key
  on public.suppressions (channel, address_normalized, scope)
  where cleared_at is null;
create index suppressions_contact_id_idx
  on public.suppressions (contact_id) where contact_id is not null;
create index suppressions_cleared_by_idx
  on public.suppressions (cleared_by) where cleared_by is not null;
-- The only allowed change is clearing an active suppression, once.
create function private.guard_suppression_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.cleared_at is not null
     or new.contact_id is distinct from old.contact_id
     or new.channel is distinct from old.channel
     or new.address_normalized is distinct from old.address_normalized
     or new.scope is distinct from old.scope
     or new.reason is distinct from old.reason
     or new.source is distinct from old.source
     or new.suppressed_at is distinct from old.suppressed_at then
    raise exception 'suppressions: only clearing an active suppression is allowed; record a new row instead'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_suppression_update() from public;
create trigger suppressions_guard_update
  before update on public.suppressions
  for each row execute function private.guard_suppression_update();
create trigger suppressions_set_updated_at
  before update on public.suppressions
  for each row execute function private.set_updated_at();
create trigger suppressions_no_delete
  before delete on public.suppressions
  for each row execute function private.prevent_row_modification();
create trigger suppressions_no_truncate
  before truncate on public.suppressions
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 14 campaigns: AI-assisted audience, human-approved batch
-- ---------------------------------------------------------------------------

create table public.campaigns (
  id uuid not null default gen_random_uuid(),
  name text not null,
  instruction_text text not null,
  audience_filter jsonb not null,
  filter_schema_version text not null,
  status text not null default 'draft',
  content_revision integer not null default 1,
  approved_revision integer,
  created_by uuid not null,
  approved_by uuid,
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint campaigns_pkey primary key (id),
  constraint campaigns_created_by_fkey
    foreign key (created_by) references public.app_users (id) on delete restrict,
  constraint campaigns_approved_by_fkey
    foreign key (approved_by) references public.app_users (id) on delete restrict,
  constraint campaigns_name_not_blank_check check (btrim(name) <> ''),
  constraint campaigns_instruction_text_not_blank_check check (btrim(instruction_text) <> ''),
  -- Structured filter only (validated against filter_schema_version in the server); never SQL.
  constraint campaigns_audience_filter_object_check check (jsonb_typeof(audience_filter) = 'object'),
  constraint campaigns_filter_schema_version_not_blank_check check (btrim(filter_schema_version) <> ''),
  constraint campaigns_status_check check (status in (
    'draft', 'ready_for_review', 'approved', 'sending', 'paused', 'completed', 'cancelled', 'failed'
  )),
  constraint campaigns_content_revision_check check (content_revision > 0),
  constraint campaigns_approval_fields_check check (
    (approved_by is null) = (approved_at is null) and (approved_by is null) = (approved_revision is null)
  ),
  -- Unapproved states carry no approval; sending states carry an approval of the current revision.
  constraint campaigns_unapproved_states_check check (
    status not in ('draft', 'ready_for_review') or approved_by is null
  ),
  constraint campaigns_approved_states_check check (
    status not in ('approved', 'sending', 'paused', 'completed')
    or (approved_by is not null and approved_revision = content_revision)
  ),
  constraint campaigns_approved_after_created_check check (approved_at is null or approved_at >= created_at)
);
comment on table public.campaigns is
  'Human-approved email campaigns. Approval is bound to content_revision; recipients hold the frozen per-contact '
  'content. No real customer campaign sends in Demo 1.';
comment on column public.campaigns.audience_filter is
  'Structured filter returned by Claude and validated by the server; mapped to parameterized queries. Never SQL.';
create index campaigns_status_created_at_idx on public.campaigns (status, created_at desc);
create index campaigns_created_by_idx on public.campaigns (created_by);
create index campaigns_approved_by_idx on public.campaigns (approved_by) where approved_by is not null;
create function private.guard_campaign_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'campaigns: a campaign must start as draft' using errcode = '23000';
    end if;
    return new;
  end if;

  if new.created_by is distinct from old.created_by then
    raise exception 'campaigns: created_by is immutable' using errcode = '23000';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'draft' and new.status in ('ready_for_review', 'cancelled'))
       or (old.status = 'ready_for_review' and new.status in ('draft', 'approved', 'cancelled'))
       or (old.status = 'approved' and new.status in ('draft', 'sending', 'cancelled'))
       or (old.status = 'sending' and new.status in ('paused', 'completed', 'failed', 'cancelled'))
       or (old.status = 'paused' and new.status in ('sending', 'failed', 'cancelled'))) then
    raise exception 'campaigns: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  -- Content is editable only in draft. Reopening an approved campaign must bump the revision,
  -- which (with the approval checks) invalidates the old approval.
  if old.status <> 'draft' and (
       new.name is distinct from old.name
       or new.instruction_text is distinct from old.instruction_text
       or new.audience_filter is distinct from old.audience_filter
       or new.filter_schema_version is distinct from old.filter_schema_version) then
    raise exception 'campaigns: content of a % campaign is frozen; return it to draft first', old.status
      using errcode = '23000';
  end if;

  if new.content_revision < old.content_revision
     or (new.content_revision <> old.content_revision
         and not (old.status = 'draft' or (old.status = 'approved' and new.status = 'draft'))) then
    raise exception 'campaigns: content_revision only increases, and only while editing' using errcode = '23000';
  end if;

  if old.status = 'approved' and new.status = 'draft' and new.content_revision <= old.content_revision then
    raise exception 'campaigns: reopening an approved campaign requires a new content_revision'
      using errcode = '23000';
  end if;

  -- Approval: once recorded it is immutable except by reopening to draft.
  if old.approved_by is not null and new.approved_by is not null and (
       new.approved_by is distinct from old.approved_by
       or new.approved_at is distinct from old.approved_at
       or new.approved_revision is distinct from old.approved_revision) then
    raise exception 'campaigns: approval is write-once' using errcode = '23000';
  end if;

  if old.status = 'ready_for_review' and new.status = 'approved' then
    -- Human approval by an active admin.
    if not exists (
         select 1 from public.app_users u
         where u.id = new.approved_by and u.is_active and u.role = 'admin') then
      raise exception 'campaigns: approval requires an active admin' using errcode = '23000';
    end if;

    -- The exact recipient list for this revision must exist and be complete.
    if not exists (
         select 1 from public.campaign_recipients r
         where r.campaign_id = new.id and r.status = 'draft') then
      raise exception 'campaigns: cannot approve a campaign with no draft recipients' using errcode = '23000';
    end if;

    if exists (
         select 1 from public.campaign_recipients r
         where r.campaign_id = new.id and r.status <> 'skipped'
           and r.content_revision <> new.content_revision) then
      raise exception 'campaigns: every non-skipped recipient must carry content_revision %', new.content_revision
        using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_campaign_write() from public;
create trigger campaigns_guard_write
  before insert or update on public.campaigns
  for each row execute function private.guard_campaign_write();
create trigger campaigns_set_updated_at
  before update on public.campaigns
  for each row execute function private.set_updated_at();
create trigger campaigns_no_delete
  before delete on public.campaigns
  for each row execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 15 campaign_recipients: the frozen, approved personalized email per contact
-- ---------------------------------------------------------------------------

create table public.campaign_recipients (
  id uuid not null default gen_random_uuid(),
  campaign_id uuid not null,
  contact_id uuid not null,
  email_snapshot text not null,
  subject text not null,
  body_text text not null,
  body_html text,
  content_revision integer not null,
  status text not null default 'draft',
  skip_reason text,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint campaign_recipients_pkey primary key (id),
  constraint campaign_recipients_campaign_id_fkey
    foreign key (campaign_id) references public.campaigns (id) on delete restrict,
  constraint campaign_recipients_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  constraint campaign_recipients_campaign_id_contact_id_key unique (campaign_id, contact_id),
  constraint campaign_recipients_email_snapshot_check
    check (btrim(email_snapshot) <> '' and email_snapshot = lower(btrim(email_snapshot))),
  constraint campaign_recipients_subject_not_blank_check check (btrim(subject) <> ''),
  constraint campaign_recipients_body_text_not_blank_check check (btrim(body_text) <> ''),
  constraint campaign_recipients_content_revision_check check (content_revision > 0),
  constraint campaign_recipients_status_check check (status in ('draft', 'queued', 'sent', 'skipped', 'failed')),
  constraint campaign_recipients_skip_reason_check check (
    (status = 'skipped') = (skip_reason is not null) and (skip_reason is null or btrim(skip_reason) <> '')
  ),
  -- sent_at = accepted by the sending provider, not opened/read.
  constraint campaign_recipients_sent_at_check check ((status = 'sent') = (sent_at is not null))
);
comment on table public.campaign_recipients is
  'Exact approved email per contact. A changed address or lost consent between approval and dispatch is a '
  'skip/hold, never a silent reassignment. Excluded rows are skipped, not deleted.';
comment on column public.campaign_recipients.email_snapshot is
  'Normalized (lower/trimmed) destination captured at generation time; dispatch must recheck it against contacts.';
create index campaign_recipients_campaign_id_status_idx
  on public.campaign_recipients (campaign_id, status);
create index campaign_recipients_contact_id_idx
  on public.campaign_recipients (contact_id);
create function private.guard_campaign_recipient_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  c_status text;
  c_revision integer;
  c_approved_revision integer;
begin
  -- FOR SHARE serializes with concurrent campaign status changes (e.g. approval).
  select c.status, c.content_revision, c.approved_revision
    into c_status, c_revision, c_approved_revision
    from public.campaigns c
    where c.id = new.campaign_id
    for share;

  if tg_op = 'INSERT' then
    if c_status is distinct from 'draft' or new.status <> 'draft' then
      raise exception 'campaign_recipients: recipients can only be added as draft to a draft campaign'
        using errcode = '23000';
    end if;
    if new.content_revision <> c_revision then
      raise exception 'campaign_recipients: content_revision must equal the campaign''s (%)', c_revision
        using errcode = '23000';
    end if;
    return new;
  end if;

  if new.campaign_id is distinct from old.campaign_id or new.contact_id is distinct from old.contact_id then
    raise exception 'campaign_recipients: campaign_id and contact_id are immutable' using errcode = '23000';
  end if;

  -- Personalized content is frozen outside draft campaigns (approval binds it).
  if new.email_snapshot is distinct from old.email_snapshot
     or new.subject is distinct from old.subject
     or new.body_text is distinct from old.body_text
     or new.body_html is distinct from old.body_html
     or new.content_revision is distinct from old.content_revision then
    if c_status <> 'draft' or old.status not in ('draft', 'skipped') then
      raise exception 'campaign_recipients: content is frozen unless the campaign is draft' using errcode = '23000';
    end if;
    if new.content_revision <> c_revision then
      raise exception 'campaign_recipients: content_revision must equal the campaign''s (%)', c_revision
        using errcode = '23000';
    end if;
  end if;

  if new.status is distinct from old.status then
    if not (
         (old.status = 'draft' and new.status in ('queued', 'skipped'))
         or (old.status = 'skipped' and new.status = 'draft')
         or (old.status = 'queued' and new.status in ('sent', 'failed', 'skipped'))
         or (old.status = 'failed' and new.status in ('queued', 'skipped'))) then
      raise exception 'campaign_recipients: status change % -> % is not allowed', old.status, new.status
        using errcode = '23000';
    end if;

    -- Un-skipping is a content edit; only while the campaign is draft.
    if old.status = 'skipped' and c_status <> 'draft' then
      raise exception 'campaign_recipients: a recipient can be restored only while the campaign is draft'
        using errcode = '23000';
    end if;

    -- No send without approval of this exact revision.
    if new.status = 'queued' and (
         c_status <> 'sending' or c_approved_revision is null or new.content_revision <> c_approved_revision) then
      raise exception 'campaign_recipients: can only queue approved content of a sending campaign'
        using errcode = '23000';
    end if;
  end if;

  if old.sent_at is not null and new.sent_at is distinct from old.sent_at then
    raise exception 'campaign_recipients: sent_at is write-once' using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_campaign_recipient_write() from public;
create trigger campaign_recipients_guard_write
  before insert or update on public.campaign_recipients
  for each row execute function private.guard_campaign_recipient_write();
create trigger campaign_recipients_set_updated_at
  before update on public.campaign_recipients
  for each row execute function private.set_updated_at();
create trigger campaign_recipients_no_delete
  before delete on public.campaign_recipients
  for each row execute function private.prevent_row_modification();
create trigger campaign_recipients_no_truncate
  before truncate on public.campaign_recipients
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- Deferred FK from migration 3 (no reciprocal campaign_recipients.message_id; section 4)
-- ---------------------------------------------------------------------------

alter table public.messages
  add constraint messages_campaign_recipient_id_fkey
  foreign key (campaign_recipient_id) references public.campaign_recipients (id) on delete restrict;
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security (same matrix as migrations 1-3)
--   anon          : nothing
--   authenticated : SELECT via RLS for active admins only (support gets no consent/campaign PII)
--   service_role  : server API; consent_events SELECT/INSERT only (append-only);
--                   others SELECT/INSERT/UPDATE; no DELETE/TRUNCATE anywhere
-- ---------------------------------------------------------------------------

alter table public.consent_events enable row level security;
alter table public.suppressions enable row level security;
alter table public.campaigns enable row level security;
alter table public.campaign_recipients enable row level security;
revoke all on table public.consent_events, public.suppressions, public.campaigns, public.campaign_recipients
  from public, anon, authenticated, service_role;
grant select on table public.consent_events, public.suppressions, public.campaigns, public.campaign_recipients
  to authenticated;
grant select, insert on table public.consent_events to service_role;
grant select, insert, update on table public.suppressions, public.campaigns, public.campaign_recipients
  to service_role;
create policy consent_events_select_admin
  on public.consent_events for select to authenticated
  using ((select private.is_active_admin()));
create policy suppressions_select_admin
  on public.suppressions for select to authenticated
  using ((select private.is_active_admin()));
create policy campaigns_select_admin
  on public.campaigns for select to authenticated
  using ((select private.is_active_admin()));
create policy campaign_recipients_select_admin
  on public.campaign_recipients for select to authenticated
  using ((select private.is_active_admin()));
