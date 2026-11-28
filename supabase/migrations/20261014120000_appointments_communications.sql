-- Smith Bros Floors, Demo 1 database, Batch 2 (part 1)
-- Tables: appointments, conversations, messages, message_deliveries
-- Reference: docs/architecture/Smith_Bros_Demo1_Database_Architecture_v1.md (sections 2, 3B, 3C, 4, 5, 6, 8)
-- Depends on: 20261013045627_foundation_app_users_contacts_projects.sql,
--             20261013050949_system1_pricing_estimates_quotes.sql
--
-- Same conventions as migrations 1 and 2: UUID keys, RESTRICT foreign keys, text + CHECK statuses,
-- DB-managed timestamps, RLS enabled, writes only through the server API (service_role), no deletes.
-- Communication history is preserved: messages are immutable apart from write-once provider IDs,
-- and delivery attempts keep their provider results.
--
-- Deliberately NOT here: the messages.campaign_recipient_id FK (campaign_recipients is a later
-- migration; the column exists now and the FK is added then), webhook receipt dedup
-- (inbound_webhook_events, later), and appointment reschedule audit rows (audit_logs, later).

-- ---------------------------------------------------------------------------
-- 08 appointments: provider-confirmed bookings
-- ---------------------------------------------------------------------------

create table public.appointments (
  id uuid not null default gen_random_uuid(),
  project_id uuid not null,
  provider text not null,
  external_event_id text,
  start_at timestamptz not null,
  end_at timestamptz not null,
  timezone text not null default 'America/Edmonton',
  status text not null default 'scheduled',
  booked_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint appointments_pkey primary key (id),
  constraint appointments_project_id_fkey
    foreign key (project_id) references public.projects (id) on delete restrict,
  constraint appointments_provider_not_blank_check check (btrim(provider) <> ''),
  constraint appointments_external_event_id_not_blank_check
    check (external_event_id is null or btrim(external_event_id) <> ''),
  constraint appointments_time_range_check check (end_at > start_at),
  constraint appointments_timezone_not_blank_check check (btrim(timezone) <> ''),
  constraint appointments_status_check check (status in ('scheduled', 'completed', 'cancelled', 'no_show')),
  -- cancelled_at is the evidence for (and only for) a cancellation.
  constraint appointments_cancelled_at_check check ((status = 'cancelled') = (cancelled_at is not null))
);
comment on table public.appointments is
  'Provider-confirmed bookings. The provider is authoritative for availability; callbacks are deduplicated by '
  '(provider, external_event_id). Current booking state is always read from here, never inferred from projects.stage.';
comment on column public.appointments.timezone is
  'IANA time zone identifier (validated against pg_timezone_names), not a fixed UTC offset.';
comment on column public.appointments.start_at is
  'Reschedules update start_at/end_at while scheduled; the before/after values must be written to audit_logs '
  'by the server API in the same transaction (audit_logs arrives in a later migration).';
create index appointments_project_id_start_at_idx
  on public.appointments (project_id, start_at desc);
-- Callback/webhook dedup: one row per provider event.
create unique index appointments_provider_external_event_id_key
  on public.appointments (provider, external_event_id)
  where external_event_id is not null;
create function private.guard_appointment_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if not exists (select 1 from pg_catalog.pg_timezone_names z where z.name = new.timezone) then
    raise exception 'appointments: % is not a valid IANA time zone', new.timezone
      using errcode = '23514';
  end if;

  if tg_op = 'UPDATE' then
    if new.project_id is distinct from old.project_id
       or new.provider is distinct from old.provider then
      raise exception 'appointments: project_id and provider are immutable' using errcode = '23000';
    end if;

    if old.external_event_id is not null and new.external_event_id is distinct from old.external_event_id then
      raise exception 'appointments: external_event_id is write-once' using errcode = '23000';
    end if;

    if old.booked_at is not null and new.booked_at is distinct from old.booked_at then
      raise exception 'appointments: booked_at is write-once' using errcode = '23000';
    end if;

    -- completed / cancelled / no_show are terminal; a new booking is a new row.
    if new.status is distinct from old.status
       and not (old.status = 'scheduled' and new.status in ('completed', 'cancelled', 'no_show')) then
      raise exception 'appointments: status change % -> % is not allowed', old.status, new.status
        using errcode = '23000';
    end if;

    -- Times may change only by reschedule of a still-scheduled appointment.
    if old.status <> 'scheduled' and (
         new.start_at is distinct from old.start_at
         or new.end_at is distinct from old.end_at
         or new.timezone is distinct from old.timezone
         or new.cancelled_at is distinct from old.cancelled_at) then
      raise exception 'appointments: a % appointment is frozen', old.status using errcode = '23000';
    end if;
  end if;

  return new;
end;
$$;
revoke all on function private.guard_appointment_write() from public;
create trigger appointments_guard_write
  before insert or update on public.appointments
  for each row execute function private.guard_appointment_write();
create trigger appointments_set_updated_at
  before update on public.appointments
  for each row execute function private.set_updated_at();
-- ---------------------------------------------------------------------------
-- 09 conversations: email/SMS thread context for one contact (optionally one project)
-- ---------------------------------------------------------------------------

create table public.conversations (
  id uuid not null default gen_random_uuid(),
  contact_id uuid not null,
  project_id uuid,
  channel text not null,
  type text not null,
  subject text,
  status text not null default 'open',
  assigned_user_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint conversations_pkey primary key (id),
  constraint conversations_contact_id_fkey
    foreign key (contact_id) references public.contacts (id) on delete restrict,
  -- The project, when present, must belong to the same contact (MATCH SIMPLE: skipped when project_id is null).
  constraint conversations_project_contact_fkey
    foreign key (project_id, contact_id) references public.projects (id, contact_id) on delete restrict,
  constraint conversations_assigned_user_id_fkey
    foreign key (assigned_user_id) references public.app_users (id) on delete restrict,
  -- Target for messages' composite FK (conversation_id, channel), so message channel matches its thread.
  constraint conversations_id_channel_key unique (id, channel),
  constraint conversations_channel_check check (channel in ('email', 'sms')),
  constraint conversations_type_check check (type in ('service', 'marketing')),
  constraint conversations_status_check check (status in ('open', 'closed')),
  constraint conversations_subject_not_blank_check check (subject is null or btrim(subject) <> '')
);
comment on table public.conversations is
  'Email/SMS thread context. Service/marketing is an operational classification, not a legal consent exemption.';
create index conversations_contact_id_updated_at_idx
  on public.conversations (contact_id, updated_at desc);
create index conversations_project_id_updated_at_idx
  on public.conversations (project_id, updated_at desc) where project_id is not null;
create index conversations_assigned_user_id_idx
  on public.conversations (assigned_user_id) where assigned_user_id is not null;
create function private.guard_conversation_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.contact_id is distinct from old.contact_id
     or new.channel is distinct from old.channel
     or new.type is distinct from old.type then
    raise exception 'conversations: contact_id, channel and type are immutable' using errcode = '23000';
  end if;

  -- A thread may be linked to a project later, but not moved to another one.
  if old.project_id is not null and new.project_id is distinct from old.project_id then
    raise exception 'conversations: project_id is write-once' using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_conversation_update() from public;
create trigger conversations_guard_update
  before update on public.conversations
  for each row execute function private.guard_conversation_update();
create trigger conversations_set_updated_at
  before update on public.conversations
  for each row execute function private.set_updated_at();
-- ---------------------------------------------------------------------------
-- 10 messages: one individual communication, inbound or outbound (immutable history)
-- ---------------------------------------------------------------------------

create table public.messages (
  id uuid not null default gen_random_uuid(),
  conversation_id uuid not null,
  direction text not null,
  channel text not null,
  sender_address text not null,
  recipient_address text not null,
  subject text,
  body_text text,
  body_html text,
  provider text,
  provider_message_id text,
  external_in_reply_to text,
  campaign_recipient_id uuid,
  created_by_user_id uuid,
  created_at timestamptz not null default now(),
  constraint messages_pkey primary key (id),
  -- Message channel must match the conversation channel.
  constraint messages_conversation_channel_fkey
    foreign key (conversation_id, channel) references public.conversations (id, channel) on delete restrict,
  constraint messages_created_by_user_id_fkey
    foreign key (created_by_user_id) references public.app_users (id) on delete restrict,
  constraint messages_direction_check check (direction in ('inbound', 'outbound')),
  constraint messages_channel_check check (channel in ('email', 'sms')),
  constraint messages_sender_address_not_blank_check check (btrim(sender_address) <> ''),
  constraint messages_recipient_address_not_blank_check check (btrim(recipient_address) <> ''),
  constraint messages_subject_email_only_check check (subject is null or channel = 'email'),
  constraint messages_body_present_check check (body_text is not null or body_html is not null),
  constraint messages_body_html_email_only_check check (body_html is null or channel = 'email'),
  constraint messages_provider_not_blank_check check (provider is null or btrim(provider) <> ''),
  constraint messages_provider_message_id_check
    check (provider_message_id is null or (provider is not null and btrim(provider_message_id) <> '')),
  -- Inbound messages arrive from a provider; staff authorship and campaign linkage are outbound-only.
  constraint messages_inbound_provider_check check (direction = 'outbound' or provider is not null),
  constraint messages_outbound_only_fields_check check (
    direction = 'outbound' or (created_by_user_id is null and campaign_recipient_id is null)
  )
);
comment on table public.messages is
  'Immutable communication history. Only provider/provider_message_id may be filled in once after sending. '
  'Customer replies are not assumed captured until an inbound provider is integrated.';
comment on column public.messages.campaign_recipient_id is
  'FK to campaign_recipients(id) is added in the campaigns migration. No reciprocal campaign_recipients.message_id.';
create index messages_conversation_id_created_at_idx
  on public.messages (conversation_id, created_at desc);
-- Duplicate provider messages (e.g. replayed inbound webhooks) are rejected.
create unique index messages_provider_provider_message_id_key
  on public.messages (provider, provider_message_id)
  where provider_message_id is not null;
create index messages_campaign_recipient_id_idx
  on public.messages (campaign_recipient_id) where campaign_recipient_id is not null;
create index messages_created_by_user_id_idx
  on public.messages (created_by_user_id) where created_by_user_id is not null;
create function private.guard_message_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if (old.provider is not null and new.provider is distinct from old.provider)
     or (old.provider_message_id is not null and new.provider_message_id is distinct from old.provider_message_id)
     or new.conversation_id is distinct from old.conversation_id
     or new.direction is distinct from old.direction
     or new.channel is distinct from old.channel
     or new.sender_address is distinct from old.sender_address
     or new.recipient_address is distinct from old.recipient_address
     or new.subject is distinct from old.subject
     or new.body_text is distinct from old.body_text
     or new.body_html is distinct from old.body_html
     or new.external_in_reply_to is distinct from old.external_in_reply_to
     or new.campaign_recipient_id is distinct from old.campaign_recipient_id
     or new.created_by_user_id is distinct from old.created_by_user_id
     or new.created_at is distinct from old.created_at then
    raise exception 'messages: history is immutable; only provider/provider_message_id may be set once'
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_message_update() from public;
create trigger messages_guard_update
  before update on public.messages
  for each row execute function private.guard_message_update();
create trigger messages_no_delete
  before delete on public.messages
  for each row execute function private.prevent_row_modification();
create trigger messages_no_truncate
  before truncate on public.messages
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- 11 message_deliveries: outbound sending attempts and observed provider results
-- ---------------------------------------------------------------------------

create table public.message_deliveries (
  id uuid not null default gen_random_uuid(),
  message_id uuid not null,
  attempt_number integer not null,
  provider text not null,
  provider_message_id text,
  status text not null default 'queued',
  idempotency_key text not null,
  accepted_at timestamptz,
  delivered_at timestamptz,
  failed_at timestamptz,
  error_code text,
  error_summary text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint message_deliveries_pkey primary key (id),
  constraint message_deliveries_message_id_fkey
    foreign key (message_id) references public.messages (id) on delete restrict,
  constraint message_deliveries_message_id_attempt_number_key unique (message_id, attempt_number),
  constraint message_deliveries_idempotency_key_key unique (idempotency_key),
  constraint message_deliveries_attempt_number_check check (attempt_number > 0),
  constraint message_deliveries_provider_not_blank_check check (btrim(provider) <> ''),
  constraint message_deliveries_provider_message_id_not_blank_check
    check (provider_message_id is null or btrim(provider_message_id) <> ''),
  constraint message_deliveries_idempotency_key_not_blank_check check (btrim(idempotency_key) <> ''),
  constraint message_deliveries_status_check check (status in (
    'queued', 'submitted', 'delivered', 'delayed', 'bounced', 'failed', 'complained'
  )),
  -- Status completeness: each observed outcome carries its timestamp.
  -- accepted_at = accepted by the provider (not inbox delivery); a provider-side bounce implies acceptance.
  constraint message_deliveries_queued_check check (
    status <> 'queued' or (accepted_at is null and delivered_at is null and failed_at is null)
  ),
  constraint message_deliveries_accepted_check check (
    status not in ('submitted', 'delivered', 'delayed', 'bounced', 'complained') or accepted_at is not null
  ),
  constraint message_deliveries_delivered_check check (status <> 'delivered' or delivered_at is not null),
  constraint message_deliveries_failed_check check (status not in ('bounced', 'failed') or failed_at is not null),
  -- A provider-assigned ID only exists once the provider accepted the attempt.
  constraint message_deliveries_provider_message_id_accepted_check
    check (provider_message_id is null or accepted_at is not null),
  constraint message_deliveries_error_code_not_blank_check check (error_code is null or btrim(error_code) <> '')
);
comment on table public.message_deliveries is
  'One row per outbound sending attempt; provider events update its status. Webhook receipt dedup lives in '
  'inbound_webhook_events (later migration); idempotency_key prevents a repeated send of the same attempt.';
comment on column public.message_deliveries.status is
  'Provider events map to this set in server code. Out-of-order events that would move backwards are rejected '
  'by the DB and must be reconciled by the server, not forced.';
-- (message_id, attempt_number) is covered by its unique constraint.
-- Provider event lookup; one attempt per provider message ID.
create unique index message_deliveries_provider_provider_message_id_key
  on public.message_deliveries (provider, provider_message_id)
  where provider_message_id is not null;
create index message_deliveries_status_created_at_idx
  on public.message_deliveries (status, created_at)
  where status in ('queued', 'submitted', 'delayed');
create function private.guard_message_delivery_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not exists (
         select 1 from public.messages m where m.id = new.message_id and m.direction = 'outbound') then
      raise exception 'message_deliveries: deliveries are only recorded for outbound messages'
        using errcode = '23000';
    end if;
    return new;
  end if;

  if new.message_id is distinct from old.message_id
     or new.attempt_number is distinct from old.attempt_number
     or new.provider is distinct from old.provider
     or new.idempotency_key is distinct from old.idempotency_key then
    raise exception 'message_deliveries: message_id, attempt_number, provider and idempotency_key are immutable'
      using errcode = '23000';
  end if;

  if (old.provider_message_id is not null and new.provider_message_id is distinct from old.provider_message_id)
     or (old.accepted_at is not null and new.accepted_at is distinct from old.accepted_at)
     or (old.delivered_at is not null and new.delivered_at is distinct from old.delivered_at)
     or (old.failed_at is not null and new.failed_at is distinct from old.failed_at) then
    raise exception 'message_deliveries: provider_message_id and outcome timestamps are write-once'
      using errcode = '23000';
  end if;

  -- Monotonic provider results. failed / bounced / complained are terminal.
  if new.status is distinct from old.status and not (
       (old.status = 'queued' and new.status in ('submitted', 'delivered', 'delayed', 'bounced', 'failed', 'complained'))
       or (old.status = 'submitted' and new.status in ('delivered', 'delayed', 'bounced', 'failed', 'complained'))
       or (old.status = 'delayed' and new.status in ('delivered', 'bounced', 'failed', 'complained'))
       or (old.status = 'delivered' and new.status in ('bounced', 'complained'))) then
    raise exception 'message_deliveries: status change % -> % is not allowed', old.status, new.status
      using errcode = '23000';
  end if;

  return new;
end;
$$;
revoke all on function private.guard_message_delivery_write() from public;
create trigger message_deliveries_guard_write
  before insert or update on public.message_deliveries
  for each row execute function private.guard_message_delivery_write();
create trigger message_deliveries_set_updated_at
  before update on public.message_deliveries
  for each row execute function private.set_updated_at();
create trigger message_deliveries_no_delete
  before delete on public.message_deliveries
  for each row execute function private.prevent_row_modification();
create trigger message_deliveries_no_truncate
  before truncate on public.message_deliveries
  for each statement execute function private.prevent_row_modification();
-- ---------------------------------------------------------------------------
-- Grants and Row Level Security (same matrix as migrations 1 and 2)
--   anon          : nothing
--   authenticated : SELECT via RLS for active admins only (support gets no customer/communication data)
--   service_role  : server API; SELECT/INSERT/UPDATE, no DELETE/TRUNCATE
-- ---------------------------------------------------------------------------

alter table public.appointments enable row level security;
alter table public.conversations enable row level security;
alter table public.messages enable row level security;
alter table public.message_deliveries enable row level security;
revoke all on table public.appointments, public.conversations, public.messages, public.message_deliveries
  from public, anon, authenticated, service_role;
grant select on table public.appointments, public.conversations, public.messages, public.message_deliveries
  to authenticated;
grant select, insert, update on table public.appointments, public.conversations, public.messages, public.message_deliveries
  to service_role;
create policy appointments_select_admin
  on public.appointments for select to authenticated
  using ((select private.is_active_admin()));
create policy conversations_select_admin
  on public.conversations for select to authenticated
  using ((select private.is_active_admin()));
create policy messages_select_admin
  on public.messages for select to authenticated
  using ((select private.is_active_admin()));
create policy message_deliveries_select_admin
  on public.message_deliveries for select to authenticated
  using ((select private.is_active_admin()));
