-- Smith Bros Floors, Demo 1 database, Batch 1 (part 1)
-- Tables: pricing_rules, lead_assessments, estimates, final_quotes
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3A, 3B, 5, 6, 8)
-- Depends on: 20261013045627_foundation_app_users_contacts_projects.sql
--
-- Same conventions as migration 1: UUID keys, RESTRICT foreign keys, text + CHECK statuses,
-- numeric(12,2) money, DB-managed timestamps, RLS enabled, writes only through the server API
-- (service_role). Financial history is preserved: issued/approved/accepted records are frozen
-- and corrections are made by new revisions.
--
-- Deliberately NOT here: Paul's pricing formula (pricing_rules.definition is free-form jsonb),
-- appointments/conversations/messages (later migrations), and the settings-based demo_mode check
-- (settings does not exist yet; see the note on estimates).

-- ---------------------------------------------------------------------------
-- Shared guard: append-only tables
-- ---------------------------------------------------------------------------

create function private.prevent_row_modification()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '% is append-only: % is not allowed', tg_table_name, tg_op
    using errcode = '23000';
end;
$$;
revoke all on function private.prevent_row_modification() from public;
-- ---------------------------------------------------------------------------
-- 05 pricing_rules: version registry only (Paul's methodology is TBD)
-- ---------------------------------------------------------------------------

create table public.pricing_rules (
  id uuid not null default gen_random_uuid(),
  version text not null,
  status text not null,
  definition jsonb not null default '{}'::jsonb,
  is_placeholder boolean not null default true,
  approved_by uuid,
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint pricing_rules_pkey primary key (id),
  constraint pricing_rules_version_key unique (version),
  -- Target for estimates' composite FK (pricing_rule_id, pricing_version) so a stored version label cannot drift.
  constraint pricing_rules_id_version_key unique (id, version),
  constraint pricing_rules_approved_by_fkey
    foreign key (approved_by) references public.app_users (id) on delete restrict,
  constraint pricing_rules_version_not_blank_check check (btrim(version) <> ''),
  constraint pricing_rules_status_check check (status in ('draft', 'test', 'approved', 'retired')),
  -- The definition schema is intentionally open until Paul's methodology is known; only "is a JSON object" is enforced.
  constraint pricing_rules_definition_object_check check (jsonb_typeof(definition) = 'object'),
  -- An approved (live) rule needs a recorded human approval, real content, and must not be a placeholder.
  constraint pricing_rules_approved_complete_check check (
    status <> 'approved'
    or (approved_by is not null and approved_at is not null
        and not is_placeholder and definition <> '{}'::jsonb)
  ),
  constraint pricing_rules_approval_pair_check check ((approved_by is null) = (approved_at is null))
);
comment on table public.pricing_rules is
  'Pricing rule version registry. No real rates exist yet; test rules (status=test, is_placeholder) may only be used for SAMPLE estimates to allowlisted test recipients.';
comment on column public.pricing_rules.definition is
  'Free-form JSON object until the pricing methodology is defined. Interpreted by server code only.';
comment on column public.pricing_rules.is_placeholder is
  'True for invented/test values. An approved rule can never be a placeholder, so test values cannot become live pricing by changing a mode.';
create index pricing_rules_approved_by_idx
  on public.pricing_rules (approved_by) where approved_by is not null;
-- Approved/retired rule versions are immutable; retired is terminal.
create function private.guard_pricing_rule_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.status in ('approved', 'retired') and (
       new.version is distinct from old.version
       or new.definition is distinct from old.definition
       or new.is_placeholder is distinct from old.is_placeholder
       or new.approved_by is distinct from old.approved_by
       or new.approved_at is distinct from old.approved_at) then
    raise exception 'pricing_rules: an % rule version is immutable; create a new version', old.status
      using errcode = '23000';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'draft' and new.status in ('test', 'approved', 'retired'))
       or (old.status = 'test' and new.status in ('draft', 'approved', 'retired'))
       or (old.status = 'approved' and new.status = 'retired')) then
    raise exception 'pricing_rules: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_pricing_rule_update() from public;
create trigger pricing_rules_guard_update
  before update on public.pricing_rules
  for each row execute function private.guard_pricing_rule_update();
create trigger pricing_rules_set_updated_at
  before update on public.pricing_rules
  for each row execute function private.set_updated_at();
-- ---------------------------------------------------------------------------
-- 04 lead_assessments: append-only rule score + AI observation history
-- ---------------------------------------------------------------------------

create table public.lead_assessments (
  id uuid not null default gen_random_uuid(),
  project_id uuid not null,
  score smallint,
  classification text,
  scoring_rules_version text not null,
  scoring_factors jsonb not null default '{}'::jsonb,
  ai_model text,
  ai_prompt_version text,
  ai_observations jsonb,
  requires_review boolean not null default false,
  review_reason text,
  created_at timestamptz not null default now(),
  constraint lead_assessments_pkey primary key (id),
  constraint lead_assessments_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  constraint lead_assessments_score_check check (score between 0 and 100),
  constraint lead_assessments_classification_check check (classification in ('hot', 'warm', 'cold')),
  constraint lead_assessments_scoring_rules_version_not_blank_check check (btrim(scoring_rules_version) <> ''),
  constraint lead_assessments_scoring_factors_object_check check (jsonb_typeof(scoring_factors) = 'object'),
  constraint lead_assessments_ai_observations_object_check
    check (ai_observations is null or jsonb_typeof(ai_observations) = 'object'),
  -- AI observations must be attributable to a recorded model; a failed AI call stores none (review path instead).
  constraint lead_assessments_ai_observations_model_check
    check (ai_observations is null or ai_model is not null)
);
comment on table public.lead_assessments is
  'Append-only history. Score/classification are rule-derived; Claude observations are advisory. '
  'Updating projects.lead_* from the newest row is a server-side transaction (section 5.2), not done by the DB.';
create index lead_assessments_project_id_created_at_idx
  on public.lead_assessments (project_id, created_at desc);
create trigger lead_assessments_append_only
  before update or delete on public.lead_assessments
  for each row execute function private.prevent_row_modification();
create trigger lead_assessments_no_truncate
  before truncate on public.lead_assessments
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 06 estimates: deterministic ballpark range with frozen input/pricing snapshots
-- ---------------------------------------------------------------------------

create table public.estimates (
  id uuid not null default gen_random_uuid(),
  project_id uuid not null,
  revision_number integer not null,
  status text not null,
  price_min numeric(12, 2),
  price_max numeric(12, 2),
  currency_code char(3) not null default 'CAD',
  tax_basis text,
  pricing_rule_id uuid,
  pricing_version text,
  input_snapshot jsonb not null,
  pricing_snapshot jsonb,
  calculation_details jsonb,
  review_reason text,
  approved_by uuid,
  approved_at timestamptz,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint estimates_pkey primary key (id),
  constraint estimates_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  constraint estimates_pricing_rule_fkey
    foreign key (pricing_rule_id, pricing_version)
    references public.pricing_rules (id, version) on delete restrict,
  constraint estimates_approved_by_fkey
    foreign key (approved_by) references public.app_users (id) on delete restrict,
  constraint estimates_revision_number_check check (revision_number > 0),
  constraint estimates_status_check check (status in ('draft', 'needs_review', 'approved', 'sent', 'superseded', 'cancelled')),
  constraint estimates_price_min_check check (price_min >= 0),
  constraint estimates_price_max_check check (price_max >= 0),
  -- A range is complete or absent (draft / needs_review may have none), and ordered.
  constraint estimates_price_range_check check (
    (price_min is null and price_max is null)
    or (price_min is not null and price_max is not null and price_min <= price_max)
  ),
  constraint estimates_currency_code_check check (currency_code ~ '^[A-Z]{3}$'),
  constraint estimates_pricing_version_pair_check check ((pricing_rule_id is null) = (pricing_version is null)),
  constraint estimates_input_snapshot_object_check check (jsonb_typeof(input_snapshot) = 'object'),
  constraint estimates_pricing_snapshot_object_check
    check (pricing_snapshot is null or jsonb_typeof(pricing_snapshot) = 'object'),
  constraint estimates_calculation_details_object_check
    check (calculation_details is null or jsonb_typeof(calculation_details) = 'object'),
  -- Approved/sent: a complete quoteable range from a recorded pricing version, with frozen rates.
  -- approved_by is optional: automatic (rule-based) approval has no human approver; human approval records one.
  constraint estimates_approved_complete_check check (
    status not in ('approved', 'sent')
    or (price_min is not null and pricing_rule_id is not null
        and pricing_snapshot is not null and approved_at is not null)
  ),
  constraint estimates_approval_unissued_check check (
    status not in ('draft', 'needs_review') or (approved_by is null and approved_at is null)
  ),
  constraint estimates_approved_by_needs_at_check check (approved_by is null or approved_at is not null),
  -- sent_at = accepted by the sending provider (not proof of inbox delivery).
  constraint estimates_sent_at_status_check check (
    (status <> 'sent' or sent_at is not null)
    and (status not in ('draft', 'needs_review', 'approved') or sent_at is null)
  ),
  constraint estimates_sent_after_approval_check check (sent_at is null or approved_at is null or sent_at >= approved_at)
);
comment on table public.estimates is
  'Ballpark estimate revisions. Once leaving draft/needs_review, inputs, range and pricing snapshots are frozen; corrections are new revisions.';
comment on column public.estimates.pricing_rule_id is
  'Approved/sent estimates must reference a pricing rule that is approved (live) or test (SAMPLE only). '
  'The demo-mode / test-recipient restriction for test rules is enforced at the send boundary; tighten with settings.demo_mode once that table exists.';
create unique index estimates_project_id_revision_number_key
  on public.estimates (project_id, revision_number desc);
create index estimates_pricing_rule_id_idx
  on public.estimates (pricing_rule_id) where pricing_rule_id is not null;
create index estimates_approved_by_idx
  on public.estimates (approved_by) where approved_by is not null;
-- Guarded writes: status transitions, frozen history, and pricing-rule gating at approval.
create function private.guard_estimate_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  rule_status text;
begin
  if tg_op = 'UPDATE' then
    if new.project_id is distinct from old.project_id
       or new.revision_number is distinct from old.revision_number then
      raise exception 'estimates: project_id and revision_number are immutable' using errcode = '23000';
    end if;

    if new.status is distinct from old.status and not (
         (old.status = 'draft' and new.status in ('needs_review', 'approved', 'cancelled'))
         or (old.status = 'needs_review' and new.status in ('draft', 'approved', 'cancelled'))
         or (old.status = 'approved' and new.status in ('sent', 'superseded', 'cancelled'))
         or (old.status = 'sent' and new.status = 'superseded')) then
      raise exception 'estimates: status change % -> % is not allowed', old.status, new.status
        using errcode = '23000';
    end if;

    if old.status not in ('draft', 'needs_review') and (
         new.price_min is distinct from old.price_min
         or new.price_max is distinct from old.price_max
         or new.currency_code is distinct from old.currency_code
         or new.tax_basis is distinct from old.tax_basis
         or new.pricing_rule_id is distinct from old.pricing_rule_id
         or new.pricing_version is distinct from old.pricing_version
         or new.input_snapshot is distinct from old.input_snapshot
         or new.pricing_snapshot is distinct from old.pricing_snapshot
         or new.calculation_details is distinct from old.calculation_details
         or new.approved_by is distinct from old.approved_by
         or new.approved_at is distinct from old.approved_at) then
      raise exception 'estimates: a % estimate is frozen; create a new revision', old.status
        using errcode = '23000';
    end if;

    if old.sent_at is not null and new.sent_at is distinct from old.sent_at then
      raise exception 'estimates: sent_at is write-once' using errcode = '23000';
    end if;
  end if;

  -- On entering approved/sent, the referenced pricing rule must be approved (live) or test (SAMPLE).
  if new.status in ('approved', 'sent')
     and (tg_op = 'INSERT' or old.status in ('draft', 'needs_review')) then
    select r.status into rule_status from public.pricing_rules r where r.id = new.pricing_rule_id;
    if rule_status is null or rule_status not in ('approved', 'test') then
      raise exception 'estimates: cannot approve an estimate against a pricing rule that is not approved or test'
        using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_estimate_write() from public;
create trigger estimates_guard_write
  before insert or update on public.estimates
  for each row execute function private.guard_estimate_write();
create trigger estimates_set_updated_at
  before update on public.estimates
  for each row execute function private.set_updated_at();
-- ---------------------------------------------------------------------------
-- 07 final_quotes: manually entered, human-approved quote revisions
-- ---------------------------------------------------------------------------

create table public.final_quotes (
  id uuid not null default gen_random_uuid(),
  project_id uuid not null,
  revision_number integer not null,
  status text not null,
  scope_of_work text,
  exclusions text,
  subtotal_amount numeric(12, 2),
  tax_amount numeric(12, 2),
  total_amount numeric(12, 2) generated always as (subtotal_amount + tax_amount) stored,
  currency_code char(3) not null default 'CAD',
  valid_until date,
  created_by uuid not null,
  approved_by uuid,
  approved_at timestamptz,
  sent_at timestamptz,
  accepted_at timestamptz,
  acceptance_recorded_by uuid,
  acceptance_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint final_quotes_pkey primary key (id),
  constraint final_quotes_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  constraint final_quotes_created_by_fkey
    foreign key (created_by) references public.app_users (id) on delete restrict,
  constraint final_quotes_approved_by_fkey
    foreign key (approved_by) references public.app_users (id) on delete restrict,
  constraint final_quotes_acceptance_recorded_by_fkey
    foreign key (acceptance_recorded_by) references public.app_users (id) on delete restrict,
  -- Target for the later agreements composite FK (final_quote_id, project_id) -> final_quotes (id, project_id).
  constraint final_quotes_id_project_id_key unique (id, project_id),
  constraint final_quotes_revision_number_check check (revision_number > 0),
  constraint final_quotes_status_check check (status in (
    'draft', 'approved', 'sent', 'accepted', 'declined', 'superseded', 'cancelled'
  )),
  constraint final_quotes_subtotal_amount_check check (subtotal_amount >= 0),
  constraint final_quotes_tax_amount_check check (tax_amount >= 0),
  constraint final_quotes_currency_code_check check (currency_code ~ '^[A-Z]{3}$'),
  -- Issued quotes need real content and amounts.
  constraint final_quotes_issued_content_check check (
    status not in ('approved', 'sent', 'accepted')
    or (scope_of_work is not null and btrim(scope_of_work) <> ''
        and subtotal_amount is not null and tax_amount is not null)
  ),
  -- Human approval is required before a quote is approved/sent/accepted.
  constraint final_quotes_approval_check check (
    (approved_by is null) = (approved_at is null)
    and (status not in ('approved', 'sent', 'accepted') or approved_by is not null)
  ),
  -- sent_at only when actually issued; an in-person acceptance legitimately has no sent_at.
  constraint final_quotes_sent_at_check check (
    (status <> 'sent' or sent_at is not null)
    and (status not in ('draft', 'approved') or sent_at is null)
  ),
  -- Acceptance evidence: recorded by a staff user; only on accepted (or later superseded) quotes.
  constraint final_quotes_acceptance_pair_check check ((accepted_at is null) = (acceptance_recorded_by is null)),
  constraint final_quotes_accepted_complete_check check (status <> 'accepted' or accepted_at is not null),
  constraint final_quotes_acceptance_status_check check (
    status not in ('draft', 'approved', 'sent', 'declined')
    or (accepted_at is null and acceptance_note is null)
  ),
  constraint final_quotes_chronology_check check (
    (sent_at is null or approved_at is null or sent_at >= approved_at)
    and (accepted_at is null or approved_at is null or accepted_at >= approved_at)
  )
);
comment on table public.final_quotes is
  'Manually entered, human-approved quote revisions. Frozen once approved; an accepted quote is NOT a signed work contract.';
comment on column public.final_quotes.total_amount is
  'Generated: subtotal_amount + tax_amount (null while either is null). Tax treatment still needs client confirmation.';
create unique index final_quotes_project_id_revision_number_key
  on public.final_quotes (project_id, revision_number desc);
-- At most one current accepted quote per project; replace by superseding the old one first.
create unique index final_quotes_one_accepted_per_project_key
  on public.final_quotes (project_id) where status = 'accepted';
create index final_quotes_created_by_idx on public.final_quotes (created_by);
create index final_quotes_approved_by_idx
  on public.final_quotes (approved_by) where approved_by is not null;
create index final_quotes_acceptance_recorded_by_idx
  on public.final_quotes (acceptance_recorded_by) where acceptance_recorded_by is not null;
create function private.guard_final_quote_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.project_id is distinct from old.project_id
     or new.revision_number is distinct from old.revision_number
     or new.created_by is distinct from old.created_by then
    raise exception 'final_quotes: project_id, revision_number and created_by are immutable'
      using errcode = '23000';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'draft' and new.status in ('approved', 'cancelled'))
       or (old.status = 'approved' and new.status in ('sent', 'accepted', 'declined', 'superseded', 'cancelled'))
       or (old.status = 'sent' and new.status in ('accepted', 'declined', 'superseded', 'cancelled'))
       or (old.status = 'accepted' and new.status = 'superseded')) then
    raise exception 'final_quotes: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  -- Content is bound to the approval: only drafts are editable. Corrections are new revisions.
  if old.status <> 'draft' and (
       new.scope_of_work is distinct from old.scope_of_work
       or new.exclusions is distinct from old.exclusions
       or new.subtotal_amount is distinct from old.subtotal_amount
       or new.tax_amount is distinct from old.tax_amount
       or new.currency_code is distinct from old.currency_code
       or new.valid_until is distinct from old.valid_until
       or new.approved_by is distinct from old.approved_by
       or new.approved_at is distinct from old.approved_at) then
    raise exception 'final_quotes: a % quote is frozen; create a new revision', old.status
      using errcode = '23000';
  end if;

  if old.sent_at is not null and new.sent_at is distinct from old.sent_at then
    raise exception 'final_quotes: sent_at is write-once' using errcode = '23000';
  end if;

  if old.accepted_at is not null and (
       new.accepted_at is distinct from old.accepted_at
       or new.acceptance_recorded_by is distinct from old.acceptance_recorded_by
       or new.acceptance_note is distinct from old.acceptance_note) then
    raise exception 'final_quotes: acceptance evidence is write-once' using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_final_quote_update() from public;
create trigger final_quotes_guard_update
  before update on public.final_quotes
  for each row execute function private.guard_final_quote_update();
create trigger final_quotes_set_updated_at
  before update on public.final_quotes
  for each row execute function private.set_updated_at();
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security (same matrix as migration 1)
--   anon          : nothing
--   authenticated : SELECT via RLS for active admins only (support gets no commercial data)
--   service_role  : server API; SELECT/INSERT/UPDATE (lead_assessments: SELECT/INSERT only; no deletes anywhere)
-- ---------------------------------------------------------------------------

alter table public.pricing_rules enable row level security;
alter table public.lead_assessments enable row level security;
alter table public.estimates enable row level security;
alter table public.final_quotes enable row level security;
revoke all on table public.pricing_rules, public.lead_assessments, public.estimates, public.final_quotes
  from public, anon, authenticated, service_role;
grant select on table public.pricing_rules, public.lead_assessments, public.estimates, public.final_quotes
  to authenticated;
grant select, insert, update on table public.pricing_rules, public.estimates, public.final_quotes
  to service_role;
grant select, insert on table public.lead_assessments to service_role;
create policy pricing_rules_select_admin
  on public.pricing_rules for select to authenticated
  using ((select private.is_active_admin()));
create policy lead_assessments_select_admin
  on public.lead_assessments for select to authenticated
  using ((select private.is_active_admin()));
create policy estimates_select_admin
  on public.estimates for select to authenticated
  using ((select private.is_active_admin()));
create policy final_quotes_select_admin
  on public.final_quotes for select to authenticated
  using ((select private.is_active_admin()));
