-- Smith Bros Floors, Demo 1 database, System 1 lead qualification and scoring
-- Function: public.record_lead_assessment; trigger: projects lead score guard (no table or column changes)
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 0(a), 3A #03-#04, 5.2)
-- Depends on: migrations 1-7
--
-- Section 5.2, "one current lead assessment": a new append-only lead_assessments row and the project's
-- current lead_score / lead_classification / review state are written in one transaction, or not at all.
-- The score is computed by the server's deterministic rules engine; Claude's observations are advisory and
-- stored beside it. Called only by the Next.js server as service_role.
--
-- Review state is independent of classification:
--   * requires_review = true sets the project to needs_review (from none or reviewed). If the project already
--     needs review for another reason (e.g. the intake contact mismatch), that reason is kept and the new one
--     appended, unless it is already present.
--   * requires_review = false never clears an existing needs_review flag; only staff resolve review.
--   * An unclassified assessment (no score) must require review.

create function public.record_lead_assessment(
  p_project_id uuid,
  p_score integer,
  p_classification text,
  p_scoring_rules_version text,
  p_scoring_factors jsonb,
  p_ai_model text,
  p_ai_prompt_version text,
  p_ai_observations jsonb,
  p_requires_review boolean,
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
  v_assessment_id uuid;
  v_requires_review boolean := coalesce(p_requires_review, false);
  v_reason text := nullif(btrim(p_review_reason), '');
  v_review_status text;
  v_review_reason text;
begin
  if p_project_id is null then
    raise exception 'record_lead_assessment: project id is required' using errcode = '22023';
  end if;
  if (p_score is null) <> (p_classification is null) then
    raise exception 'record_lead_assessment: score and classification are recorded together or not at all'
      using errcode = '22023';
  end if;
  if p_classification is null and not v_requires_review then
    raise exception 'record_lead_assessment: an unclassified assessment must require review' using errcode = '22023';
  end if;
  if v_requires_review <> (v_reason is not null) then
    raise exception 'record_lead_assessment: a review reason is required exactly when review is required'
      using errcode = '22023';
  end if;

  perform set_config('app.actor_kind', 'system', true);
  if nullif(btrim(p_request_id), '') is not null then
    perform set_config('app.request_id', btrim(p_request_id), true);
  end if;

  -- Serializes assessments of the same project, so the current values always match the newest row.
  select * into v_project from public.projects p where p.id = p_project_id for update;
  if not found then
    raise exception 'record_lead_assessment: project not found' using errcode = 'P0002';
  end if;

  -- Table constraints validate score range, classification, rules version, jsonb shapes and AI attribution.
  insert into public.lead_assessments (
    project_id, score, classification, scoring_rules_version, scoring_factors,
    ai_model, ai_prompt_version, ai_observations, requires_review, review_reason
  )
  values (
    p_project_id, p_score, p_classification, p_scoring_rules_version, coalesce(p_scoring_factors, '{}'::jsonb),
    p_ai_model, p_ai_prompt_version, p_ai_observations, v_requires_review, v_reason
  )
  returning id into v_assessment_id;

  v_review_status := v_project.review_status;
  v_review_reason := v_project.review_reason;
  if v_requires_review then
    if v_project.review_status = 'needs_review' and v_project.review_reason is not null then
      if position(v_reason in v_project.review_reason) = 0 then
        v_review_reason := v_project.review_reason || ' ' || v_reason;
      end if;
    else
      v_review_reason := v_reason;
    end if;
    v_review_status := 'needs_review';
  end if;

  update public.projects
  set lead_score = p_score,
      lead_classification = p_classification,
      review_status = v_review_status,
      review_reason = v_review_reason
  where id = p_project_id;

  insert into public.events (contact_id, project_id, event_type, summary, details, source)
  values (
    v_project.contact_id, p_project_id, 'project.lead_assessed',
    case when p_classification is null then 'Lead assessed: not classified'
         else 'Lead assessed: ' || p_classification end,
    jsonb_strip_nulls(jsonb_build_object(
      'assessment_id', v_assessment_id,
      'classification', p_classification,
      'score', p_score,
      'scoring_rules_version', p_scoring_rules_version,
      'requires_review', v_requires_review,
      'ai_observations', p_ai_observations is not null)),
    'lead_scoring'
  );

  return jsonb_build_object(
    'assessment_id', v_assessment_id,
    'lead_score', p_score,
    'lead_classification', p_classification,
    'review_status', v_review_status);
end;
$$;
comment on function public.record_lead_assessment(uuid, integer, text, text, jsonb, text, text, jsonb, boolean, text, text) is
  'System 1 lead scoring, called only by the server as service_role. Appends a lead_assessments row and updates '
  'projects.lead_score/lead_classification (and raises needs_review when required) in one transaction. '
  'Returns {assessment_id, lead_score, lead_classification, review_status}.';
revoke all on function public.record_lead_assessment(uuid, integer, text, text, jsonb, text, text, jsonb, boolean, text, text)
  from public, anon, authenticated;
grant execute on function public.record_lead_assessment(uuid, integer, text, text, jsonb, text, text, jsonb, boolean, text, text)
  to service_role;
-- ---------------------------------------------------------------------------
-- Guard: projects.lead_score / lead_classification are never written on their own
-- ---------------------------------------------------------------------------

-- New projects start unscored. Afterwards the current values may only change in a transaction that has
-- recorded a lead_assessments row with exactly those values (created_at defaults to the transaction's now()).
create function private.guard_project_lead_score()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.lead_score is not null or new.lead_classification is not null then
      raise exception 'projects: a new project starts without a lead score; record a lead assessment instead'
        using errcode = '23000';
    end if;
    return new;
  end if;

  if (new.lead_score is distinct from old.lead_score or new.lead_classification is distinct from old.lead_classification)
     and not exists (
       select 1 from public.lead_assessments a
       where a.project_id = new.id
         and a.created_at = now()
         and a.score is not distinct from new.lead_score
         and a.classification is not distinct from new.lead_classification) then
    raise exception 'projects: lead_score and lead_classification change only together with a lead assessment'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_project_lead_score() from public;
create trigger projects_guard_lead_score
  before insert or update on public.projects
  for each row execute function private.guard_project_lead_score();
