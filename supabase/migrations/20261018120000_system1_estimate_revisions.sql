-- Smith Bros Floors, Demo 1 database, System 1 ballpark estimate foundation
-- Function: public.record_estimate_revision; trigger: estimates pricing snapshot guard (no table or column changes)
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3B #05-#06, 5.3, 9 #5-#7)
-- Depends on: migrations 1-8
--
-- A ballpark estimate is recorded as a new revision, never by editing an earlier one. In the same transaction,
-- earlier unissued revisions of the project (draft / needs_review) are cancelled; approved and sent revisions are
-- left exactly as they are (superseding them belongs to the later approval step). The range is computed by the
-- server's deterministic engine; this function checks that what is recorded is internally consistent and that the
-- pricing snapshot is a true copy of the referenced rule version. Called only by the Next.js server as service_role.
--
-- This function never creates approved or sent estimates. A price range may only come from an approved rule
-- version, or from a test version while demo_mode is enabled (SAMPLE); draft and retired versions never price.

create function public.record_estimate_revision(
  p_project_id uuid,
  p_status text,
  p_price_min numeric,
  p_price_max numeric,
  p_currency_code text,
  p_tax_basis text,
  p_pricing_rule_id uuid,
  p_pricing_version text,
  p_input_snapshot jsonb,
  p_pricing_snapshot jsonb,
  p_calculation_details jsonb,
  p_review_reason text,
  p_request_id text default null
)
returns jsonb
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_project public.projects%rowtype;
  v_rule public.pricing_rules%rowtype;
  v_reason text := nullif(btrim(p_review_reason), '');
  v_priced boolean := p_price_min is not null or p_price_max is not null;
  v_revision integer;
  v_cancelled integer[];
  v_estimate_id uuid;
begin
  if p_project_id is null then
    raise exception 'record_estimate_revision: project id is required' using errcode = '22023';
  end if;
  if p_status is null or p_status not in ('draft', 'needs_review') then
    raise exception 'record_estimate_revision: only draft or needs_review revisions are recorded here'
      using errcode = '22023';
  end if;
  if (p_status = 'needs_review') <> (v_reason is not null) then
    raise exception 'record_estimate_revision: a review reason is required exactly when the estimate needs review'
      using errcode = '22023';
  end if;
  if p_status = 'draft' and not v_priced then
    raise exception 'record_estimate_revision: a draft estimate needs a calculated price range' using errcode = '22023';
  end if;
  -- numeric(12,2) would silently round extra places; a calculated range is already in whole cents.
  if p_price_min <> round(p_price_min, 2) or p_price_max <> round(p_price_max, 2) then
    raise exception 'record_estimate_revision: prices must be whole cents' using errcode = '22023';
  end if;
  if v_priced and (p_pricing_rule_id is null or p_calculation_details is null) then
    raise exception 'record_estimate_revision: a price range must come from a recorded pricing rule calculation'
      using errcode = '22023';
  end if;
  if (p_pricing_rule_id is null) <> (p_pricing_snapshot is null) then
    raise exception 'record_estimate_revision: a pricing rule and its snapshot are recorded together'
      using errcode = '22023';
  end if;
  if p_input_snapshot is null then
    raise exception 'record_estimate_revision: an input snapshot is required' using errcode = '22023';
  end if;

  perform set_config('app.actor_kind', 'system', true);
  if nullif(btrim(p_request_id), '') is not null then
    perform set_config('app.request_id', btrim(p_request_id), true);
  end if;

  if p_pricing_rule_id is not null then
    -- FOR SHARE: the rule version cannot change before this transaction commits, so the snapshot stays true.
    select * into v_rule from public.pricing_rules r where r.id = p_pricing_rule_id for share;
    if not found then
      raise exception 'record_estimate_revision: pricing rule not found' using errcode = '23503';
    end if;
    if v_rule.version is distinct from p_pricing_version
       or p_pricing_snapshot ->> 'pricing_rule_id' is distinct from v_rule.id::text
       or p_pricing_snapshot ->> 'version' is distinct from v_rule.version
       or p_pricing_snapshot ->> 'status' is distinct from v_rule.status
       or p_pricing_snapshot -> 'is_placeholder' is distinct from to_jsonb(v_rule.is_placeholder)
       or p_pricing_snapshot -> 'definition' is distinct from v_rule.definition then
      raise exception 'record_estimate_revision: the pricing snapshot does not match the pricing rule version'
        using errcode = '23000';
    end if;

    if v_priced then
      if v_rule.status = 'test' then
        if not exists (
             select 1 from public.settings s
             where s.key = 'demo_mode' and (s.value ->> 'enabled')::boolean) then
          raise exception 'record_estimate_revision: a test pricing rule can only price an estimate while demo_mode is enabled'
            using errcode = '23000';
        end if;
      elsif v_rule.status <> 'approved' then
        raise exception 'record_estimate_revision: a % pricing rule cannot price an estimate', v_rule.status
          using errcode = '23000';
      end if;
    end if;
  end if;

  -- Serializes revisions of the same project, so revision numbers are allocated without gaps or races.
  select * into v_project from public.projects p where p.id = p_project_id for update;
  if not found then
    raise exception 'record_estimate_revision: project not found' using errcode = 'P0002';
  end if;

  with cancelled as (
    update public.estimates e
    set status = 'cancelled'
    where e.project_id = p_project_id and e.status in ('draft', 'needs_review')
    returning e.revision_number
  )
  select coalesce(array_agg(c.revision_number order by c.revision_number), '{}') into v_cancelled from cancelled c;

  select coalesce(max(e.revision_number), 0) + 1 into v_revision
  from public.estimates e where e.project_id = p_project_id;

  -- Table constraints and existing triggers validate the range, currency and snapshot shapes.
  insert into public.estimates (
    project_id, revision_number, status, price_min, price_max, currency_code, tax_basis,
    pricing_rule_id, pricing_version, input_snapshot, pricing_snapshot, calculation_details, review_reason
  )
  values (
    p_project_id, v_revision, p_status, p_price_min, p_price_max, coalesce(p_currency_code, 'CAD'),
    nullif(btrim(p_tax_basis), ''), p_pricing_rule_id, p_pricing_version, p_input_snapshot, p_pricing_snapshot,
    p_calculation_details, v_reason
  )
  returning id into v_estimate_id;

  -- Timeline entry without amounts; the estimate row holds the financial detail.
  insert into public.events (contact_id, project_id, event_type, summary, details, source)
  values (
    v_project.contact_id, p_project_id, 'estimate.revision_recorded',
    'Ballpark estimate revision ' || v_revision
      || case when p_status = 'draft' then ' calculated' else ' needs review' end,
    jsonb_strip_nulls(jsonb_build_object(
      'estimate_id', v_estimate_id,
      'revision_number', v_revision,
      'status', p_status,
      'priced', v_priced,
      'pricing_version', p_pricing_version,
      'cancelled_revisions', to_jsonb(v_cancelled))),
    'ballpark_estimate'
  );

  return jsonb_build_object(
    'estimate_id', v_estimate_id,
    'revision_number', v_revision,
    'status', p_status,
    'cancelled_revisions', to_jsonb(v_cancelled));
end;
$$;
comment on function public.record_estimate_revision(uuid, text, numeric, numeric, text, text, uuid, text, jsonb, jsonb, jsonb, text, text) is
  'System 1 ballpark estimates, called only by the server as service_role. Records a new draft/needs_review '
  'revision with frozen snapshots and cancels earlier unissued revisions in one transaction; approved/sent '
  'revisions are never changed. Returns {estimate_id, revision_number, status, cancelled_revisions}.';
revoke all on function public.record_estimate_revision(uuid, text, numeric, numeric, text, text, uuid, text, jsonb, jsonb, jsonb, text, text)
  from public, anon, authenticated;
grant execute on function public.record_estimate_revision(uuid, text, numeric, numeric, text, text, uuid, text, jsonb, jsonb, jsonb, text, text)
  to service_role;
-- ---------------------------------------------------------------------------
-- Guard: an estimate is approved only against the rule version its snapshot describes
-- ---------------------------------------------------------------------------

-- A draft can outlive changes to its rule (a test version can be edited, or promoted to approved with new
-- content). Approving it then would issue rates that differ from the frozen snapshot, so on entering approved/sent
-- the snapshot must still match the rule exactly; otherwise the estimate is recalculated as a new revision.
create function private.guard_estimate_pricing_snapshot()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_rule public.pricing_rules%rowtype;
begin
  if new.status in ('approved', 'sent')
     and (tg_op = 'INSERT' or old.status in ('draft', 'needs_review')) then
    select * into v_rule from public.pricing_rules r where r.id = new.pricing_rule_id;
    if not found
       or new.pricing_snapshot ->> 'version' is distinct from v_rule.version
       or new.pricing_snapshot ->> 'status' is distinct from v_rule.status
       or new.pricing_snapshot -> 'is_placeholder' is distinct from to_jsonb(v_rule.is_placeholder)
       or new.pricing_snapshot -> 'definition' is distinct from v_rule.definition then
      raise exception 'estimates: the pricing snapshot no longer matches its pricing rule; record a new revision'
        using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_estimate_pricing_snapshot() from public;
create trigger estimates_guard_pricing_snapshot
  before insert or update on public.estimates
  for each row execute function private.guard_estimate_pricing_snapshot();
