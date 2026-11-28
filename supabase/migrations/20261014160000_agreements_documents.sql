-- Smith Bros Floors, Demo 1 database, Batch 3 (System 3)
-- Tables: agreement_templates, agreement_template_versions, agreements, agreement_documents, message_attachments
-- Also: the evidence guard for projects.stage = 'won' deferred by migration 1
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3D, 4, 5, 6, 8)
-- Depends on: migrations 1-4 (20261013045627, 20261013050949, 20261014120000, 20261014140000)
--
-- Same conventions as migrations 1-4: UUID keys, RESTRICT foreign keys, text + CHECK statuses,
-- DB-managed timestamps, RLS enabled, writes only through the server API (service_role), no deletes.
--
-- Agreement model enforced here:
--   * Policy/liability and work-contract agreements are independent rows with independent status.
--   * Template versions are immutable once approved; agreements pin the exact version and its type.
--   * A work contract pins an accepted final quote of the same project (checked at creation and at generation);
--     a later quote supersession does not detach it (section 5.4).
--   * Generated PDFs are immutable. A returned PDF is only an upload; verification is a separate action by an
--     active admin, and only a signed_return document can be verified.
--   * projects.stage may become 'won' only while a verified work contract exists. A verified policy never counts.
-- NOT here: legal wording (Paul supplies documents), any e-signature service, PDF rendering, short-lived access
-- links, and the storage bucket/storage.objects policies (paths below are object keys in a private bucket).

-- ---------------------------------------------------------------------------
-- 16 agreement_templates: logical document template (not legal history)
-- ---------------------------------------------------------------------------

create table public.agreement_templates (
  id uuid not null default gen_random_uuid(),
  document_type text not null,
  name text not null,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint agreement_templates_pkey primary key (id),
  -- Target for agreement_template_versions' composite FK, so a version carries its template's type.
  constraint agreement_templates_id_document_type_key unique (id, document_type),
  constraint agreement_templates_document_type_check check (document_type in ('policy_liability', 'work_contract')),
  constraint agreement_templates_name_not_blank_check check (btrim(name) <> '')
);
comment on table public.agreement_templates is
  'Logical agreement template. Wording lives in immutable agreement_template_versions. No in-dashboard legal editor.';
create index agreement_templates_document_type_is_active_idx
  on public.agreement_templates (document_type, is_active);
create function private.guard_agreement_template_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.document_type is distinct from old.document_type then
    raise exception 'agreement_templates: document_type is immutable' using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_agreement_template_update() from public;
create trigger agreement_templates_guard_update
  before update on public.agreement_templates
  for each row execute function private.guard_agreement_template_update();
create trigger agreement_templates_set_updated_at
  before update on public.agreement_templates
  for each row execute function private.set_updated_at();
create trigger agreement_templates_no_delete
  before delete on public.agreement_templates
  for each row execute function private.prevent_row_modification();
create trigger agreement_templates_no_truncate
  before truncate on public.agreement_templates
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 17 agreement_template_versions: immutable approved wording / source file revisions
-- ---------------------------------------------------------------------------

create table public.agreement_template_versions (
  id uuid not null default gen_random_uuid(),
  template_id uuid not null,
  document_type text not null,
  version_number integer not null,
  status text not null default 'draft',
  template_storage_path text not null,
  template_sha256 text not null,
  variable_schema jsonb not null default '{}'::jsonb,
  approved_by uuid,
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint agreement_template_versions_pkey primary key (id),
  -- The version's type must be its template's type.
  constraint agreement_template_versions_template_fkey
    foreign key (template_id, document_type)
    references public.agreement_templates (id, document_type) on delete restrict,
  constraint agreement_template_versions_approved_by_fkey
    foreign key (approved_by) references public.app_users (id) on delete restrict,
  constraint agreement_template_versions_template_id_version_number_key unique (template_id, version_number),
  -- Target for agreements' composite FK (template_version_id, document_type): agreement type = template type.
  constraint agreement_template_versions_id_document_type_key unique (id, document_type),
  -- One source object per version, so approved bytes cannot be shared with (or overwritten via) another version.
  constraint agreement_template_versions_template_storage_path_key unique (template_storage_path),
  constraint agreement_template_versions_document_type_check
    check (document_type in ('policy_liability', 'work_contract')),
  constraint agreement_template_versions_version_number_check check (version_number > 0),
  constraint agreement_template_versions_status_check check (status in ('draft', 'approved', 'retired')),
  -- Private bucket object key: relative, trimmed, no traversal, never a (public) URL.
  constraint agreement_template_versions_storage_path_check check (
    template_storage_path <> '' and template_storage_path = btrim(template_storage_path)
    and template_storage_path !~ '^/' and template_storage_path !~ '(^|/)\.\.(/|$)'
    and template_storage_path !~ '^[A-Za-z][A-Za-z0-9+.-]*:'
  ),
  constraint agreement_template_versions_sha256_check check (template_sha256 ~ '^[0-9a-f]{64}$'),
  constraint agreement_template_versions_variable_schema_object_check check (jsonb_typeof(variable_schema) = 'object'),
  constraint agreement_template_versions_approval_check check (
    (approved_by is null) = (approved_at is null)
    and (status <> 'approved' or approved_by is not null)
    and (status <> 'draft' or approved_by is null)
  ),
  constraint agreement_template_versions_approved_after_created_check
    check (approved_at is null or approved_at >= created_at)
);
comment on table public.agreement_template_versions is
  'Immutable template revisions. Draft content is editable; approved/retired versions are frozen (path, hash, '
  'variable schema, approval). Paul supplies wording; professional/legal review is a client prerequisite.';
comment on column public.agreement_template_versions.document_type is
  'Denormalized from agreement_templates (composite FK) so agreements can enforce type = template type declaratively.';
comment on column public.agreement_template_versions.template_sha256 is
  'Lowercase hex SHA-256 of the stored source file bytes; integrity evidence for the approved wording.';
-- At most one approved (current) version per template; retire the old one before approving a new one.
create unique index agreement_template_versions_one_approved_per_template_key
  on public.agreement_template_versions (template_id) where status = 'approved';
create index agreement_template_versions_approved_by_idx
  on public.agreement_template_versions (approved_by) where approved_by is not null;
create function private.guard_agreement_template_version_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'agreement_template_versions: a version must start as draft' using errcode = '23000';
    end if;
    return new;
  end if;

  if new.template_id is distinct from old.template_id
     or new.document_type is distinct from old.document_type
     or new.version_number is distinct from old.version_number then
    raise exception 'agreement_template_versions: template_id, document_type and version_number are immutable'
      using errcode = '23000';
  end if;

  if old.status <> 'draft' and (
       new.template_storage_path is distinct from old.template_storage_path
       or new.template_sha256 is distinct from old.template_sha256
       or new.variable_schema is distinct from old.variable_schema
       or new.approved_by is distinct from old.approved_by
       or new.approved_at is distinct from old.approved_at) then
    raise exception 'agreement_template_versions: a % version is immutable; create a new version', old.status
      using errcode = '23000';
  end if;

  -- retired is terminal.
  if new.status is distinct from old.status and not (
       (old.status = 'draft' and new.status in ('approved', 'retired'))
       or (old.status = 'approved' and new.status = 'retired')) then
    raise exception 'agreement_template_versions: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  if old.status = 'draft' and new.status = 'approved' and not exists (
       select 1 from public.app_users u
       where u.id = new.approved_by and u.is_active and u.role = 'admin') then
    raise exception 'agreement_template_versions: approval requires an active admin' using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_agreement_template_version_write() from public;
create trigger agreement_template_versions_guard_write
  before insert or update on public.agreement_template_versions
  for each row execute function private.guard_agreement_template_version_write();
create trigger agreement_template_versions_set_updated_at
  before update on public.agreement_template_versions
  for each row execute function private.set_updated_at();
create trigger agreement_template_versions_no_delete
  before delete on public.agreement_template_versions
  for each row execute function private.prevent_row_modification();
create trigger agreement_template_versions_no_truncate
  before truncate on public.agreement_template_versions
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 18 agreements: one generated/issued agreement of a specific type
-- ---------------------------------------------------------------------------

create table public.agreements (
  id uuid not null default gen_random_uuid(),
  project_id uuid not null,
  document_type text not null,
  template_version_id uuid not null,
  final_quote_id uuid,
  status text not null default 'draft',
  rendered_data_snapshot jsonb not null,
  created_by uuid not null,
  sent_at timestamptz,
  verified_by uuid,
  verified_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint agreements_pkey primary key (id),
  constraint agreements_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  -- Agreement type must match the template version's type.
  constraint agreements_template_version_fkey
    foreign key (template_version_id, document_type)
    references public.agreement_template_versions (id, document_type) on delete restrict,
  -- The quote, when present, belongs to the same project (MATCH SIMPLE: skipped when final_quote_id is null).
  constraint agreements_final_quote_project_fkey
    foreign key (final_quote_id, project_id) references public.final_quotes (id, project_id) on delete restrict,
  constraint agreements_created_by_fkey
    foreign key (created_by) references public.app_users (id) on delete restrict,
  constraint agreements_verified_by_fkey
    foreign key (verified_by) references public.app_users (id) on delete restrict,
  constraint agreements_document_type_check check (document_type in ('policy_liability', 'work_contract')),
  constraint agreements_status_check check (status in (
    'draft', 'generated', 'sent', 'returned', 'verified', 'superseded', 'cancelled'
  )),
  constraint agreements_rendered_data_snapshot_object_check check (jsonb_typeof(rendered_data_snapshot) = 'object'),
  -- A work contract always pins a final quote; a policy may have none.
  constraint agreements_work_contract_quote_check
    check (document_type <> 'work_contract' or final_quote_id is not null),
  -- sent_at = an email carrying the PDF was accepted by the provider. A copied/texted link is not "sent".
  constraint agreements_sent_at_check check (
    (status <> 'sent' or sent_at is not null)
    and (status not in ('draft', 'generated') or sent_at is null)
  ),
  constraint agreements_verification_check check (
    (verified_by is null) = (verified_at is null)
    and (status <> 'verified' or verified_by is not null)
    and (status in ('verified', 'superseded') or verified_by is null)
  ),
  constraint agreements_chronology_check check (
    (sent_at is null or sent_at >= created_at)
    and (verified_at is null or verified_at >= created_at)
  )
);
comment on table public.agreements is
  'One agreement of one type for one project; policy and work contract keep independent status. Template version, '
  'quote and rendered snapshot are frozen once generated; corrections supersede and create a new agreement.';
comment on column public.agreements.status is
  'draft -> generated (generated PDF exists) -> sent (emailed as an attachment) -> returned (signed_return uploaded) '
  '-> verified (an admin verified a signed_return document). Verification of a work contract is the evidence that '
  'permits projects.stage = won; the server sets won in the same transaction. A verified policy never does.';
create index agreements_project_id_status_idx on public.agreements (project_id, status);
create index agreements_template_version_id_idx on public.agreements (template_version_id);
create index agreements_final_quote_id_idx on public.agreements (final_quote_id) where final_quote_id is not null;
create index agreements_created_by_idx on public.agreements (created_by);
create index agreements_verified_by_idx on public.agreements (verified_by) where verified_by is not null;
-- One current agreement per project and type; a replacement supersedes (or cancels) the previous one first.
create unique index agreements_one_current_per_project_type_key
  on public.agreements (project_id, document_type)
  where status not in ('superseded', 'cancelled');
create function private.guard_agreement_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  quote_status text;
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'agreements: an agreement must start as draft' using errcode = '23000';
    end if;
  else
    if new.project_id is distinct from old.project_id
       or new.document_type is distinct from old.document_type
       or new.created_by is distinct from old.created_by then
      raise exception 'agreements: project_id, document_type and created_by are immutable' using errcode = '23000';
    end if;

    if old.status <> 'draft' and (
         new.template_version_id is distinct from old.template_version_id
         or new.final_quote_id is distinct from old.final_quote_id
         or new.rendered_data_snapshot is distinct from old.rendered_data_snapshot) then
      raise exception 'agreements: a % agreement is frozen; supersede it with a new agreement', old.status
        using errcode = '23000';
    end if;

    if old.sent_at is not null and new.sent_at is distinct from old.sent_at then
      raise exception 'agreements: sent_at is write-once' using errcode = '23000';
    end if;

    if old.verified_by is not null and (
         new.verified_by is distinct from old.verified_by or new.verified_at is distinct from old.verified_at) then
      raise exception 'agreements: verification is write-once' using errcode = '23000';
    end if;

    -- superseded / cancelled are terminal. returned -> sent: a returned copy failed review and a new send went out.
    if new.status is distinct from old.status and not (
         (old.status = 'draft' and new.status in ('generated', 'cancelled'))
         or (old.status = 'generated' and new.status in ('sent', 'returned', 'superseded', 'cancelled'))
         or (old.status = 'sent' and new.status in ('returned', 'superseded', 'cancelled'))
         or (old.status = 'returned' and new.status in ('sent', 'verified', 'superseded', 'cancelled'))
         or (old.status = 'verified' and new.status = 'superseded')) then
      raise exception 'agreements: status change % -> % is not allowed', old.status, new.status
        using errcode = '23000';
    end if;
  end if;

  -- At creation and at generation: approved template version of an active template, and for a work contract
  -- a quote that is accepted right now. FOR SHARE serializes with concurrent quote/version status changes.
  if tg_op = 'INSERT' or (old.status = 'draft' and new.status = 'generated') then
    if not exists (
         select 1
         from public.agreement_template_versions v
         join public.agreement_templates t on t.id = v.template_id
         where v.id = new.template_version_id and v.status = 'approved' and t.is_active) then
      raise exception 'agreements: template version must be approved and its template active' using errcode = '23000';
    end if;

    if new.document_type = 'work_contract' then
      select q.status into quote_status
        from public.final_quotes q
        where q.id = new.final_quote_id and q.project_id = new.project_id
        for share;
      if quote_status is distinct from 'accepted' then
        raise exception 'agreements: a work contract requires an accepted final quote of the same project'
          using errcode = '23000';
      end if;
    end if;
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'generated' and not exists (
         select 1 from public.agreement_documents d
         where d.agreement_id = new.id and d.document_kind = 'generated') then
      raise exception 'agreements: cannot mark generated without a generated document' using errcode = '23000';
    end if;

    if new.status = 'sent' and not exists (
         select 1
         from public.agreement_documents d
         join public.message_attachments ma on ma.agreement_document_id = d.id
         where d.agreement_id = new.id and d.document_kind = 'generated') then
      raise exception 'agreements: cannot mark sent without an email attachment of the generated document'
        using errcode = '23000';
    end if;

    if new.status = 'returned' and not exists (
         select 1 from public.agreement_documents d
         where d.agreement_id = new.id and d.document_kind = 'signed_return') then
      raise exception 'agreements: cannot mark returned without an uploaded signed_return document'
        using errcode = '23000';
    end if;

    if new.status = 'verified' then
      if not exists (
           select 1 from public.app_users u
           where u.id = new.verified_by and u.is_active and u.role = 'admin') then
        raise exception 'agreements: verification requires an active admin' using errcode = '23000';
      end if;
      if not exists (
           select 1 from public.agreement_documents d
           where d.agreement_id = new.id and d.document_kind = 'signed_return' and d.verified_at is not null) then
        raise exception 'agreements: cannot mark verified without a verified signed_return document'
          using errcode = '23000';
      end if;
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_agreement_write() from public;
create trigger agreements_guard_write
  before insert or update on public.agreements
  for each row execute function private.guard_agreement_write();
create trigger agreements_set_updated_at
  before update on public.agreements
  for each row execute function private.set_updated_at();
create trigger agreements_no_delete
  before delete on public.agreements
  for each row execute function private.prevent_row_modification();
create trigger agreements_no_truncate
  before truncate on public.agreements
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 19 agreement_documents: private generated / signed-return PDFs and verification evidence
-- ---------------------------------------------------------------------------

create table public.agreement_documents (
  id uuid not null default gen_random_uuid(),
  agreement_id uuid not null,
  document_kind text not null,
  revision_number integer not null,
  storage_path text not null,
  sha256 text not null,
  mime_type text not null default 'application/pdf',
  size_bytes bigint not null,
  uploaded_by uuid,
  signed_at timestamptz,
  verified_by uuid,
  verified_at timestamptz,
  verification_note text,
  created_at timestamptz not null default now(),
  constraint agreement_documents_pkey primary key (id),
  constraint agreement_documents_agreement_id_fkey
    foreign key (agreement_id) references public.agreements (id) on delete restrict,
  constraint agreement_documents_uploaded_by_fkey
    foreign key (uploaded_by) references public.app_users (id) on delete restrict,
  constraint agreement_documents_verified_by_fkey
    foreign key (verified_by) references public.app_users (id) on delete restrict,
  constraint agreement_documents_agreement_kind_revision_key unique (agreement_id, document_kind, revision_number),
  constraint agreement_documents_storage_path_key unique (storage_path),
  constraint agreement_documents_document_kind_check check (document_kind in ('generated', 'signed_return')),
  constraint agreement_documents_revision_number_check check (revision_number > 0),
  constraint agreement_documents_storage_path_check check (
    storage_path <> '' and storage_path = btrim(storage_path)
    and storage_path !~ '^/' and storage_path !~ '(^|/)\.\.(/|$)'
    and storage_path !~ '^[A-Za-z][A-Za-z0-9+.-]*:'
  ),
  constraint agreement_documents_sha256_check check (sha256 ~ '^[0-9a-f]{64}$'),
  constraint agreement_documents_mime_type_check check (mime_type = 'application/pdf'),
  constraint agreement_documents_size_bytes_check check (size_bytes > 0),
  -- A returned copy is a staff upload; a generated PDF may come from the system.
  constraint agreement_documents_signed_return_uploader_check
    check (document_kind <> 'signed_return' or uploaded_by is not null),
  -- Only a returned copy can carry signing/verification evidence.
  constraint agreement_documents_signed_return_only_check check (
    document_kind = 'signed_return'
    or (signed_at is null and verified_by is null and verified_at is null and verification_note is null)
  ),
  constraint agreement_documents_verification_check check (
    (verified_by is null) = (verified_at is null)
    and (verified_by is null) = (verification_note is null)
    and (verification_note is null or btrim(verification_note) <> '')
  ),
  constraint agreement_documents_verified_after_created_check check (verified_at is null or verified_at >= created_at)
);
comment on table public.agreement_documents is
  'Private PDF objects and their evidence. Generated PDFs are immutable. Uploading a signed_return never verifies it: '
  'verification is a later, separate update by an active admin. Corrections are new revisions.';
comment on column public.agreement_documents.sha256 is
  'Lowercase hex SHA-256 of the stored bytes: integrity evidence, not proof of signer identity.';
comment on column public.agreement_documents.signed_at is
  'Only when the signing time is actually evidenced/known. Never derived from the upload time.';
comment on column public.agreement_documents.verification_note is
  'What the reviewer checked (e.g. all required signatures present). Required with verification.';
-- (agreement_id, document_kind) lookups are covered by the unique (agreement_id, document_kind, revision_number).
create index agreement_documents_uploaded_by_idx
  on public.agreement_documents (uploaded_by) where uploaded_by is not null;
create index agreement_documents_verified_by_idx
  on public.agreement_documents (verified_by) where verified_by is not null;
create function private.guard_agreement_document_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  a_status text;
begin
  -- FOR SHARE serializes with concurrent agreement status changes.
  select a.status into a_status from public.agreements a where a.id = new.agreement_id for share;

  if tg_op = 'INSERT' then
    if new.verified_by is not null or new.verified_at is not null or new.verification_note is not null then
      raise exception 'agreement_documents: an upload cannot be verified on insert; verification is a separate review'
        using errcode = '23000';
    end if;

    if new.document_kind = 'generated' and a_status is distinct from 'draft' then
      raise exception 'agreement_documents: generated documents can only be added to a draft agreement'
        using errcode = '23000';
    end if;

    if new.document_kind = 'signed_return' and (a_status is null or a_status not in ('generated', 'sent', 'returned')) then
      raise exception 'agreement_documents: a signed copy can only be returned for a generated, sent or returned agreement'
        using errcode = '23000';
    end if;

    return new;
  end if;

  -- File evidence is immutable; only one-time review fields (and an evidenced signed_at) may be filled in.
  if new.agreement_id is distinct from old.agreement_id
     or new.document_kind is distinct from old.document_kind
     or new.revision_number is distinct from old.revision_number
     or new.storage_path is distinct from old.storage_path
     or new.sha256 is distinct from old.sha256
     or new.mime_type is distinct from old.mime_type
     or new.size_bytes is distinct from old.size_bytes
     or new.uploaded_by is distinct from old.uploaded_by
     or new.created_at is distinct from old.created_at
     or (old.signed_at is not null and new.signed_at is distinct from old.signed_at)
     or (old.verified_by is not null and (
           new.verified_by is distinct from old.verified_by
           or new.verified_at is distinct from old.verified_at
           or new.verification_note is distinct from old.verification_note)) then
    raise exception 'agreement_documents: document evidence is immutable; only review fields may be set once'
      using errcode = '23000';
  end if;

  if old.verified_by is null and new.verified_by is not null then
    if a_status is distinct from 'returned' then
      raise exception 'agreement_documents: only documents of a returned agreement can be verified'
        using errcode = '23000';
    end if;
    if not exists (
         select 1 from public.app_users u
         where u.id = new.verified_by and u.is_active and u.role = 'admin') then
      raise exception 'agreement_documents: verification requires an active admin' using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_agreement_document_write() from public;
create trigger agreement_documents_guard_write
  before insert or update on public.agreement_documents
  for each row execute function private.guard_agreement_document_write();
create trigger agreement_documents_no_delete
  before delete on public.agreement_documents
  for each row execute function private.prevent_row_modification();
create trigger agreement_documents_no_truncate
  before truncate on public.agreement_documents
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 20 message_attachments: one email may carry one or both agreement PDFs (append-only)
-- ---------------------------------------------------------------------------

create table public.message_attachments (
  id uuid not null default gen_random_uuid(),
  message_id uuid not null,
  agreement_document_id uuid not null,
  created_at timestamptz not null default now(),
  constraint message_attachments_pkey primary key (id),
  constraint message_attachments_message_id_fkey
    foreign key (message_id) references public.messages (id) on delete restrict,
  constraint message_attachments_agreement_document_id_fkey
    foreign key (agreement_document_id) references public.agreement_documents (id) on delete restrict,
  constraint message_attachments_message_id_agreement_document_id_key unique (message_id, agreement_document_id)
);
comment on table public.message_attachments is
  'Agreement PDFs attached to an outbound email (replaces a single messages.agreement_id). Attaching does not change '
  'any agreement status; each agreement keeps its own. Manual SMS links are not recorded here.';
-- message_id lookups are covered by the unique (message_id, agreement_document_id).
create index message_attachments_agreement_document_id_idx
  on public.message_attachments (agreement_document_id);
create function private.guard_message_attachment_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  m_direction text;
  m_channel text;
  conv_contact_id uuid;
  conv_project_id uuid;
  d_kind text;
  a_status text;
  a_project_id uuid;
  a_contact_id uuid;
begin
  select m.direction, m.channel, c.contact_id, c.project_id
    into m_direction, m_channel, conv_contact_id, conv_project_id
    from public.messages m
    join public.conversations c on c.id = m.conversation_id
    where m.id = new.message_id;

  if m_direction is distinct from 'outbound' or m_channel is distinct from 'email' then
    raise exception 'message_attachments: attachments are only for outbound email messages' using errcode = '23000';
  end if;

  -- Attachments are part of the message content: fixed before any sending attempt exists.
  if exists (select 1 from public.message_deliveries md where md.message_id = new.message_id) then
    raise exception 'message_attachments: cannot attach to a message that already has delivery attempts'
      using errcode = '23000';
  end if;

  select d.document_kind, a.status, a.project_id, p.contact_id
    into d_kind, a_status, a_project_id, a_contact_id
    from public.agreement_documents d
    join public.agreements a on a.id = d.agreement_id
    join public.projects p on p.id = a.project_id
    where d.id = new.agreement_document_id;

  if d_kind is distinct from 'generated' then
    raise exception 'message_attachments: only generated agreement documents can be emailed' using errcode = '23000';
  end if;

  if a_status is null or a_status not in ('generated', 'sent', 'returned') then
    raise exception 'message_attachments: agreement in status % cannot be emailed', a_status using errcode = '23000';
  end if;

  -- Never attach one customer's agreement to another customer's thread.
  if a_contact_id is distinct from conv_contact_id
     or (conv_project_id is not null and conv_project_id is distinct from a_project_id) then
    raise exception 'message_attachments: agreement project/contact does not match the message conversation'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_message_attachment_insert() from public;
create trigger message_attachments_guard_insert
  before insert on public.message_attachments
  for each row execute function private.guard_message_attachment_insert();
create trigger message_attachments_append_only
  before update or delete on public.message_attachments
  for each row execute function private.prevent_row_modification();
create trigger message_attachments_no_truncate
  before truncate on public.message_attachments
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- projects.stage = 'won' evidence guard (deferred from migration 1; section 5.5)
-- ---------------------------------------------------------------------------

create function private.guard_project_won()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.stage = 'won' and (tg_op = 'INSERT' or old.stage is distinct from 'won') and not exists (
       select 1 from public.agreements a
       where a.project_id = new.id and a.document_type = 'work_contract' and a.status = 'verified') then
    raise exception 'projects: stage won requires a verified signed work contract (a policy alone never counts)'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_project_won() from public;
create trigger projects_guard_won
  before insert or update of stage on public.projects
  for each row execute function private.guard_project_won();
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security (same matrix as migrations 1-4)
--   anon          : nothing
--   authenticated : SELECT via RLS for active admins only (support gets no agreement/customer data)
--   service_role  : server API; message_attachments SELECT/INSERT only (append-only);
--                   others SELECT/INSERT/UPDATE; no DELETE/TRUNCATE anywhere
-- ---------------------------------------------------------------------------

alter table public.agreement_templates enable row level security;
alter table public.agreement_template_versions enable row level security;
alter table public.agreements enable row level security;
alter table public.agreement_documents enable row level security;
alter table public.message_attachments enable row level security;
revoke all on table public.agreement_templates, public.agreement_template_versions, public.agreements,
  public.agreement_documents, public.message_attachments
  from public, anon, authenticated, service_role;
grant select on table public.agreement_templates, public.agreement_template_versions, public.agreements,
  public.agreement_documents, public.message_attachments
  to authenticated;
grant select, insert, update on table public.agreement_templates, public.agreement_template_versions,
  public.agreements, public.agreement_documents
  to service_role;
grant select, insert on table public.message_attachments to service_role;
create policy agreement_templates_select_admin
  on public.agreement_templates for select to authenticated
  using ((select private.is_active_admin()));
create policy agreement_template_versions_select_admin
  on public.agreement_template_versions for select to authenticated
  using ((select private.is_active_admin()));
create policy agreements_select_admin
  on public.agreements for select to authenticated
  using ((select private.is_active_admin()));
create policy agreement_documents_select_admin
  on public.agreement_documents for select to authenticated
  using ((select private.is_active_admin()));
create policy message_attachments_select_admin
  on public.message_attachments for select to authenticated
  using ((select private.is_active_admin()));
