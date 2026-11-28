-- Smith Bros Floors, Demo 1 database, Batch 0 (part 1)
-- Tables: app_users, contacts, projects
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3A, 6, 8)
--
-- Single-client database: there is deliberately no organization_id anywhere.
-- Browser roles (anon, authenticated) get read-only access at most; every business
-- mutation goes through the protected Next.js server API using service_role.

-- ---------------------------------------------------------------------------
-- Private schema for helper functions (not in the Data API's exposed schemas)
-- ---------------------------------------------------------------------------

create schema private;
revoke all on schema private from public;
grant usage on schema private to authenticated;
-- Shared trigger: DB-managed updated_at; created_at is immutable.
create function private.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.created_at := old.created_at;
  new.updated_at := now();
  return new;
end;
$$;
revoke all on function private.set_updated_at() from public;
-- ---------------------------------------------------------------------------
-- 01 app_users: dashboard identities (1:1 with Supabase Auth users)
-- ---------------------------------------------------------------------------

create table public.app_users (
  id uuid not null,
  display_name text not null,
  role text not null,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint app_users_pkey primary key (id),
  -- Restrict: deactivate a user (is_active = false) instead of deleting history-bearing identities.
  constraint app_users_id_auth_users_fkey
    foreign key (id) references auth.users (id) on delete restrict,
  constraint app_users_display_name_not_blank_check check (btrim(display_name) <> ''),
  constraint app_users_role_check check (role in ('admin', 'support'))
);
comment on table public.app_users is
  'Dashboard identities. Not a replacement for Supabase Auth. Written only by the server API.';
create trigger app_users_set_updated_at
  before update on public.app_users
  for each row execute function private.set_updated_at();
-- RLS helper: is the caller an active admin? SECURITY DEFINER so the lookup does not
-- recurse into app_users RLS. Lives in the private schema; not callable by anon.
create function private.is_active_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.app_users u
    where u.id = (select auth.uid())
      and u.is_active
      and u.role = 'admin'
  );
$$;
revoke all on function private.is_active_admin() from public;
grant execute on function private.is_active_admin() to authenticated;
-- ---------------------------------------------------------------------------
-- 02 contacts: one person, potentially many projects
-- ---------------------------------------------------------------------------

create table public.contacts (
  id uuid not null default gen_random_uuid(),
  first_name text not null,
  last_name text,
  email text,
  email_normalized text,
  phone text,
  phone_normalized text,
  source text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint contacts_pkey primary key (id),
  constraint contacts_first_name_not_blank_check check (btrim(first_name) <> ''),
  -- email_normalized is derived by trigger (below); this check makes it impossible to bypass.
  constraint contacts_email_normalized_consistent_check check (
    (email is null and email_normalized is null)
    or (email is not null and email <> '' and email_normalized = lower(btrim(email)))
  )
);
comment on table public.contacts is
  'One person, potentially many projects. Consent is NOT stored here (see consent_events, a later batch).';
comment on column public.contacts.email_normalized is
  'Derived by trigger: lower(btrim(email)). No provider-specific rewriting (e.g. gmail dots).';
comment on column public.contacts.phone_normalized is
  'Supplied by the server API. The normalization rule (e.g. E.164) is not yet defined, so the DB does not derive it.';
-- Normalize email at write time; caller-supplied email_normalized is always overwritten.
create function private.normalize_contact_email()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.email := nullif(btrim(new.email), '');
  new.email_normalized := lower(new.email);
  return new;
end;
$$;
revoke all on function private.normalize_contact_email() from public;
create trigger contacts_normalize_email
  before insert or update on public.contacts
  for each row execute function private.normalize_contact_email();
create trigger contacts_set_updated_at
  before update on public.contacts
  for each row execute function private.set_updated_at();
-- One contact per normalized email. Phone is deliberately NOT unique (ambiguous identity evidence).
create unique index contacts_email_normalized_key
  on public.contacts (email_normalized)
  where email_normalized is not null;
create index contacts_phone_normalized_idx
  on public.contacts (phone_normalized)
  where phone_normalized is not null;
-- ---------------------------------------------------------------------------
-- 03 projects: one flooring job/inquiry with exactly one primary contact
-- ---------------------------------------------------------------------------

create table public.projects (
  id uuid not null default gen_random_uuid(),
  contact_id uuid not null,
  project_type text,
  material_preference text,
  square_footage numeric(10, 2),
  timeline_preference text,
  site_address_line1 text,
  site_address_line2 text,
  site_city text,
  site_region text,
  site_postal_code text,
  additional_answers jsonb not null default '{}'::jsonb,
  stage text not null default 'new',
  lead_score smallint,
  lead_classification text,
  review_status text not null default 'none',
  review_reason text,
  source_submission_key text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint projects_pkey primary key (id),
  -- Restrict: contacts with projects (commercial history) cannot be removed.
  constraint projects_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  -- Required target for the later composite FK conversations(project_id, contact_id) -> projects(id, contact_id).
  constraint projects_id_contact_id_key unique (id, contact_id),
  -- Replay protection for logical form submissions.
  constraint projects_source_submission_key_key unique (source_submission_key),
  constraint projects_source_submission_key_not_blank_check
    check (source_submission_key is null or btrim(source_submission_key) <> ''),
  constraint projects_square_footage_check check (square_footage >= 0),
  constraint projects_additional_answers_object_check check (jsonb_typeof(additional_answers) = 'object'),
  constraint projects_stage_check check (stage in (
    'new', 'estimate_sent', 'consultation_booked', 'site_visit_completed',
    'final_quote_sent', 'customer_accepted', 'agreement_sent', 'won', 'lost'
  )),
  constraint projects_lead_score_check check (lead_score between 0 and 100),
  constraint projects_lead_classification_check check (lead_classification in ('hot', 'warm', 'cold')),
  constraint projects_review_status_check check (review_status in ('none', 'needs_review', 'reviewed'))
);
comment on table public.projects is
  'One flooring job/inquiry. Stage changes are business operations performed by the server API, not arbitrary edits.';
comment on column public.projects.lead_score is
  'Current rule-derived score. Written only together with a lead_assessments row; never client- or LLM-supplied.';
comment on column public.projects.stage is
  'Evidence-based guards (e.g. won only after a verified signed work contract) are enforced in later batches '
  'once agreements/final_quotes/appointments exist.';
create trigger projects_set_updated_at
  before update on public.projects
  for each row execute function private.set_updated_at();
create index projects_contact_id_created_at_idx
  on public.projects (contact_id, created_at desc);
create index projects_stage_review_status_created_at_idx
  on public.projects (stage, review_status, created_at desc);
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security
--
-- Access matrix (architecture section 6):
--   anon           : nothing
--   authenticated  : SELECT only, and only via RLS (active admin; users may read their own app_users row)
--   service_role   : server API only; SELECT/INSERT/UPDATE, no DELETE/TRUNCATE (no ordinary physical deletes)
-- Support users get no routine contact/project PII access.
-- ---------------------------------------------------------------------------

alter table public.app_users enable row level security;
alter table public.contacts enable row level security;
alter table public.projects enable row level security;
revoke all on table public.app_users, public.contacts, public.projects
  from public, anon, authenticated, service_role;
grant select on table public.app_users, public.contacts, public.projects to authenticated;
grant select, insert, update on table public.app_users, public.contacts, public.projects to service_role;
create policy app_users_select_own_active
  on public.app_users
  for select
  to authenticated
  using (id = (select auth.uid()) and is_active);
create policy app_users_select_admin
  on public.app_users
  for select
  to authenticated
  using ((select private.is_active_admin()));
create policy contacts_select_admin
  on public.contacts
  for select
  to authenticated
  using ((select private.is_active_admin()));
create policy projects_select_admin
  on public.projects
  for select
  to authenticated
  using ((select private.is_active_admin()));
