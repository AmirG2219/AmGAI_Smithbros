-- Decision 2026-11-28 (Q2, step 5): customers sign agreements online, built in.
-- The agreement email carries a private link per document. The customer reviews the PDF, types their name, agrees,
-- and signs. We record when, from where (IP, browser) and exactly which PDF (its SHA-256), stamp a signature page
-- onto the PDF, store it, and the agreement becomes "signed" with no upload or manual check. Paper copies keep the
-- old path (returned -> verified).

-- ---------------------------------------------------------------------------
-- 1. Signature requests: one per signing link sent. Only a hash of the link's secret is stored.
-- ---------------------------------------------------------------------------
create table public.signature_requests (
  id uuid primary key default gen_random_uuid(),
  agreement_id uuid not null references public.agreements (id) on delete restrict,
  document_id uuid not null references public.agreement_documents (id) on delete restrict,
  document_sha256 text not null check (document_sha256 ~ '^[0-9a-f]{64}$'),
  token_hash text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  recipient_email text not null check (recipient_email = lower(btrim(recipient_email)) and recipient_email <> ''),
  created_by uuid references public.app_users (id) on delete restrict,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  viewed_at timestamptz,
  signed_at timestamptz,
  signer_name text,
  signer_ip text,
  signer_user_agent text,
  consent_text text,
  signed_document_id uuid references public.agreement_documents (id) on delete restrict,
  constraint signature_requests_expiry_check check (expires_at > created_at),
  constraint signature_requests_signed_fields_check check (
    (signed_at is null) = (signer_name is null)
    and (signed_at is null) = (consent_text is null)
    and (signer_name is null or btrim(signer_name) <> '')
    and (signed_document_id is null or signed_at is not null))
);
comment on table public.signature_requests is
  'Online signing links for agreements. Only a hash of the link secret is stored. A completed request records who signed (typed name), when, from which IP and browser, the consent wording, and the hash of the exact PDF signed.';
create index signature_requests_agreement_idx on public.signature_requests (agreement_id);
create index signature_requests_document_idx on public.signature_requests (document_id);
create index signature_requests_signed_document_idx on public.signature_requests (signed_document_id);
create index signature_requests_created_by_idx on public.signature_requests (created_by);

alter table public.signature_requests enable row level security;
create policy signature_requests_select_admin on public.signature_requests
  for select to authenticated using ((select private.is_active_admin()));
revoke all on public.signature_requests from anon, authenticated;
grant select on public.signature_requests to authenticated;
grant select, insert, update on public.signature_requests to service_role;

-- Evidence is write-once: the link, the document and its hash never change; viewing and signing are recorded once.
create function private.guard_signature_request_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.agreement_id is distinct from old.agreement_id
     or new.document_id is distinct from old.document_id
     or new.document_sha256 is distinct from old.document_sha256
     or new.token_hash is distinct from old.token_hash
     or new.recipient_email is distinct from old.recipient_email
     or new.created_by is distinct from old.created_by
     or new.created_at is distinct from old.created_at
     or new.expires_at is distinct from old.expires_at
     or (old.viewed_at is not null and new.viewed_at is distinct from old.viewed_at)
     or (old.signed_at is not null and (
           new.signed_at is distinct from old.signed_at
           or new.signer_name is distinct from old.signer_name
           or new.signer_ip is distinct from old.signer_ip
           or new.signer_user_agent is distinct from old.signer_user_agent
           or new.consent_text is distinct from old.consent_text))
     or (old.signed_document_id is not null and new.signed_document_id is distinct from old.signed_document_id) then
    raise exception 'signature_requests: signing evidence is write-once' using errcode = '23000';
  end if;
  if old.signed_at is null and new.signed_at is not null and new.signed_at > old.expires_at then
    raise exception 'signature_requests: this signing link has expired' using errcode = '23000';
  end if;
  return new;
end;
$$;
create trigger signature_requests_guard_update before update on public.signature_requests
  for each row execute function private.guard_signature_request_update();
create trigger signature_requests_no_delete before delete on public.signature_requests
  for each row execute function private.prevent_row_modification();
create trigger signature_requests_no_truncate before truncate on public.signature_requests
  for each statement execute function private.prevent_row_modification();
create trigger signature_requests_audit after insert or update on public.signature_requests
  for each row execute function private.audit_row_change('agreement_id', 'expires_at', 'viewed_at', 'signed_at', 'signed_document_id');

-- ---------------------------------------------------------------------------
-- 2. A new kind of document (the PDF with its signature page) and a new agreement status.
-- ---------------------------------------------------------------------------
alter table public.agreement_documents drop constraint agreement_documents_document_kind_check;
alter table public.agreement_documents add constraint agreement_documents_document_kind_check
  check (document_kind in ('generated', 'signed_return', 'signed_online'));
alter table public.agreement_documents drop constraint agreement_documents_signed_return_only_check;
alter table public.agreement_documents add constraint agreement_documents_signed_return_only_check
  check (document_kind = 'signed_return' or (verified_by is null and verified_at is null and verification_note is null));
alter table public.agreement_documents add constraint agreement_documents_signed_at_check
  check (document_kind <> 'generated' or signed_at is null);

alter table public.agreements drop constraint agreements_status_check;
alter table public.agreements add constraint agreements_status_check
  check (status in ('draft', 'generated', 'sent', 'returned', 'verified', 'signed', 'superseded', 'cancelled'));

-- ---------------------------------------------------------------------------
-- 3. Guards: signed online is a valid end state, and it counts for "won".
-- ---------------------------------------------------------------------------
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

    -- Signed online: only through a completed signature request for this agreement (written just before this row).
    if new.document_kind = 'signed_online' then
      if a_status is null or a_status not in ('generated', 'sent', 'returned') then
        raise exception 'agreement_documents: only a generated, sent or returned agreement can be signed online'
          using errcode = '23000';
      end if;
      if new.uploaded_by is not null or new.signed_at is null then
        raise exception 'agreement_documents: an online-signed document has a signing time and no uploader'
          using errcode = '23000';
      end if;
      if not exists (
           select 1 from public.signature_requests r
           where r.agreement_id = new.agreement_id and r.signed_at is not null and r.signed_document_id is null) then
        raise exception 'agreement_documents: an online-signed document needs a completed online signature'
          using errcode = '23000';
      end if;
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
    -- signed: the customer signed online; like verified, it can only be superseded by a revision.
    if new.status is distinct from old.status and not (
         (old.status = 'draft' and new.status in ('generated', 'cancelled'))
         or (old.status = 'generated' and new.status in ('sent', 'returned', 'signed', 'superseded', 'cancelled'))
         or (old.status = 'sent' and new.status in ('returned', 'signed', 'superseded', 'cancelled'))
         or (old.status = 'returned' and new.status in ('sent', 'verified', 'signed', 'superseded', 'cancelled'))
         or (old.status = 'verified' and new.status = 'superseded')
         or (old.status = 'signed' and new.status = 'superseded')) then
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

    if new.status = 'signed' and not exists (
         select 1 from public.agreement_documents d
         where d.agreement_id = new.id and d.document_kind = 'signed_online') then
      raise exception 'agreements: cannot mark signed without an online-signed document' using errcode = '23000';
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

create or replace function private.guard_project_won()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.stage = 'won' and (tg_op = 'INSERT' or old.stage is distinct from 'won') and not exists (
       select 1 from public.agreements a
       where a.project_id = new.id and a.document_type = 'work_contract' and a.status in ('verified', 'signed')) then
    raise exception 'projects: stage won requires a signed work contract, verified or signed online (a policy alone never counts)'
      using errcode = '23000';
  end if;
  return new;
end;
$$;
