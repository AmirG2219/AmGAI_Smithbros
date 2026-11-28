-- Smith Bros Floors, Demo 1 database, System 1 lead intake
-- Function: public.submit_website_inquiry (no table changes)
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 3A, 5, 6, 9 #1-#4)
-- Depends on: migrations 1-6
--
-- One public website inquiry = one transaction: match-or-create the contact, create the project and record
-- the timeline event together, or none of them. Called only by the Next.js intake endpoint as service_role
-- (after validation, rate limiting and the bot check); anon and authenticated cannot execute it.
--
-- Identity rules (section 3A, contacts):
--   * The contact is matched only by normalized email (the existing partial unique index).
--   * A public submission never changes an existing contact. If the submitted name or phone differs from
--     the matched contact, the project is flagged needs_review and the submitted values are kept on the
--     project (additional_answers.submitted_contact) for staff to resolve.
--   * Phone is not identity evidence and phone_normalized is not written (its rule is still undefined).
-- Replay protection: source_submission_key is unique; a repeated key returns the original project and
-- writes nothing. Marketing consent is never recorded here (consent_events is untouched).

create function public.submit_website_inquiry(
  p_submission_key text,
  p_first_name text,
  p_last_name text,
  p_email text,
  p_phone text,
  p_site_city text,
  p_site_postal_code text,
  p_additional_answers jsonb,
  p_request_id text default null
)
returns jsonb
language plpgsql
volatile
security invoker
set search_path = ''
as $$
declare
  v_key text := btrim(p_submission_key);
  v_first_name text := btrim(p_first_name);
  v_last_name text := nullif(btrim(p_last_name), '');
  v_email text := nullif(btrim(p_email), '');
  v_phone text := nullif(btrim(p_phone), '');
  v_phone_digits text := nullif(regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g'), '');
  v_answers jsonb := coalesce(p_additional_answers, '{}'::jsonb);
  v_contact public.contacts%rowtype;
  v_contact_match text := 'new';
  v_project_id uuid;
  v_review_status text := 'none';
  v_review_reason text;
begin
  if v_key is null or v_key = '' then
    raise exception 'submit_website_inquiry: submission key is required' using errcode = '22023';
  end if;
  if v_first_name is null or v_first_name = '' then
    raise exception 'submit_website_inquiry: first name is required' using errcode = '22023';
  end if;
  if v_email is null then
    raise exception 'submit_website_inquiry: email is required' using errcode = '22023';
  end if;
  if jsonb_typeof(v_answers) <> 'object' then
    raise exception 'submit_website_inquiry: additional answers must be an object' using errcode = '22023';
  end if;

  -- Audit rows written by triggers in this transaction are attributed to the system, with the request id.
  perform set_config('app.actor_kind', 'system', true);
  if nullif(btrim(p_request_id), '') is not null then
    perform set_config('app.request_id', btrim(p_request_id), true);
  end if;

  -- Serialize concurrent requests carrying the same key, then treat a known key as a replay.
  perform pg_advisory_xact_lock(hashtextextended('submit_website_inquiry:' || v_key, 0));

  select p.id into v_project_id from public.projects p where p.source_submission_key = v_key;
  if v_project_id is not null then
    return jsonb_build_object('outcome', 'duplicate', 'project_id', v_project_id);
  end if;

  -- Match by normalized email, or create. ON CONFLICT also covers a concurrent first inquiry for the same
  -- email: it waits for that transaction and then matches its contact instead of failing.
  insert into public.contacts (first_name, last_name, email, phone, source)
  values (v_first_name, v_last_name, v_email, v_phone, 'website_intake')
  on conflict (email_normalized) where email_normalized is not null do nothing
  returning * into v_contact;

  if v_contact.id is null then
    select * into v_contact from public.contacts c where c.email_normalized = lower(v_email);
    if v_contact.id is null then
      raise exception 'submit_website_inquiry: contact match failed' using errcode = '40001';
    end if;
    v_contact_match := 'existing';

    if lower(v_first_name) is distinct from lower(btrim(v_contact.first_name))
       or (v_last_name is not null and lower(v_last_name) is distinct from lower(btrim(v_contact.last_name)))
       or (v_phone_digits is not null
           and v_phone_digits is distinct from regexp_replace(coalesce(v_contact.phone, ''), '[^0-9]', '', 'g')) then
      v_review_status := 'needs_review';
      v_review_reason := 'Submitted name or phone differs from the existing contact with this email. '
        'The contact was not changed; the submitted details are on this project.';
      v_answers := v_answers || jsonb_build_object('submitted_contact', jsonb_strip_nulls(jsonb_build_object(
        'first_name', v_first_name, 'last_name', v_last_name, 'phone', v_phone)));
    end if;
  end if;

  insert into public.projects (
    contact_id, site_city, site_postal_code, additional_answers, review_status, review_reason, source_submission_key
  )
  values (
    v_contact.id, nullif(btrim(p_site_city), ''), nullif(btrim(p_site_postal_code), ''), v_answers,
    v_review_status, v_review_reason, v_key
  )
  returning id into v_project_id;

  insert into public.events (contact_id, project_id, event_type, summary, details, source)
  values (
    v_contact.id, v_project_id, 'project.intake_received', 'Website inquiry received',
    jsonb_strip_nulls(jsonb_build_object(
      'contact_match', v_contact_match,
      'needs_review', v_review_status = 'needs_review',
      'form_version', v_answers ->> 'intake_form_version')),
    'website_intake'
  );

  return jsonb_build_object('outcome', 'created', 'project_id', v_project_id, 'contact_match', v_contact_match);
end;
$$;
comment on function public.submit_website_inquiry(text, text, text, text, text, text, text, jsonb, text) is
  'System 1 public intake, called only by the server intake endpoint as service_role. Atomically matches or '
  'creates the contact (by normalized email, never modifying an existing one), creates the project and its '
  'timeline event. Idempotent per submission key. Returns {outcome: created|duplicate, project_id, contact_match}.';
-- Execute is limited to the server. Revoking from anon/authenticated also covers Supabase's default
-- function privileges in the public schema.
revoke all on function public.submit_website_inquiry(text, text, text, text, text, text, text, jsonb, text)
  from public, anon, authenticated;
grant execute on function public.submit_website_inquiry(text, text, text, text, text, text, text, jsonb, text)
  to service_role;
