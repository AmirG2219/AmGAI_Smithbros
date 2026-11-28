-- Decision 2026-11-28 (Q12, step 4): two roles, Owner and Staff.
-- Owner: everything, including the team, settings and approvals. Staff: the daily work (leads, inbox, agreements,
-- clients, consultations). The old roles map over: admin -> owner, support -> staff.
-- Reading data stays "any active team member"; owner-only actions are checked by the server and, where the database
-- already guards an approval, here too.

alter table public.app_users drop constraint app_users_role_check;
update public.app_users set role = case role when 'admin' then 'owner' else 'staff' end;
alter table public.app_users add constraint app_users_role_check check (role in ('owner', 'staff'));
alter table public.app_users alter column role set default 'staff';

-- Row security on every table calls this. The name is kept so the ~30 policies need no change; it now means
-- "an active team member" (owner or staff).
create or replace function private.is_active_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1
    from public.app_users u
    where u.id = (select auth.uid())
      and u.is_active
      and u.role in ('owner', 'staff')
  );
$$;
comment on function private.is_active_admin() is 'True for an active team member (owner or staff). Name kept from the single-admin design; used by row security on every table.';

-- Switching demo mode is an owner action.
create or replace function private.guard_setting_write()
returns trigger language plpgsql set search_path = '' as $$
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

    -- Switching demo mode (or its allowlist) is an attributable owner action.
    if not exists (
         select 1 from public.app_users u
         where u.id = new.updated_by and u.is_active and u.role = 'owner') then
      raise exception 'settings: demo_mode changes require updated_by = an active owner' using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;

-- Verifying a signed agreement is daily work (any active team member); approving contract wording or a campaign
-- is the owner's decision. Definitions below are the live ones with only the role check and message changed.

CREATE OR REPLACE FUNCTION private.guard_agreement_document_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
         where u.id = new.verified_by and u.is_active and u.role in ('owner', 'staff')) then
      raise exception 'agreement_documents: verification requires an active team member' using errcode = '23000';
    end if;
  end if;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.guard_agreement_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
           where u.id = new.verified_by and u.is_active and u.role in ('owner', 'staff')) then
        raise exception 'agreements: verification requires an active team member' using errcode = '23000';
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
$function$;

CREATE OR REPLACE FUNCTION private.guard_agreement_template_version_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
       where u.id = new.approved_by and u.is_active and u.role = 'owner') then
    raise exception 'agreement_template_versions: approval requires an active owner' using errcode = '23000';
  end if;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.guard_campaign_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
    -- Human approval by an active owner.
    if not exists (
         select 1 from public.app_users u
         where u.id = new.approved_by and u.is_active and u.role = 'owner') then
      raise exception 'campaigns: approval requires an active owner' using errcode = '23000';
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
$function$;
