-- Decision 2026-11-28 (docs/decisions/2026-11-28-product-and-architecture.md, Q8):
-- one email model. Everything we send (Resend) and everything in the Gmail inbox lives in
-- conversations -> messages, with deliveries, attachments and reply drafts hanging off a message.
-- inbox_emails / inbox_attachments are copied over (keeping their ids, so links, drafts and stored
-- files stay valid) and then dropped.

-- ---------------------------------------------------------------------------
-- 1. conversations: may start from an unknown sender; carries the Gmail thread
-- ---------------------------------------------------------------------------
alter table public.conversations alter column contact_id drop not null;
alter table public.conversations add column provider_thread_id text;
alter table public.conversations
  add constraint conversations_project_needs_contact_check check (project_id is null or contact_id is not null),
  add constraint conversations_marketing_needs_contact_check check (type = 'service' or contact_id is not null),
  add constraint conversations_provider_thread_not_blank_check check (provider_thread_id is null or btrim(provider_thread_id) <> '');
create unique index conversations_provider_thread_key on public.conversations (provider_thread_id) where provider_thread_id is not null;

-- An unknown sender's thread can be linked to a client once; links and the mail thread are never moved.
create or replace function private.guard_conversation_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if (old.contact_id is not null and new.contact_id is distinct from old.contact_id)
     or new.channel is distinct from old.channel
     or new.type is distinct from old.type then
    raise exception 'conversations: contact_id is write-once; channel and type are immutable' using errcode = '23000';
  end if;
  if old.project_id is not null and new.project_id is distinct from old.project_id then
    raise exception 'conversations: project_id is write-once' using errcode = '23000';
  end if;
  if old.provider_thread_id is not null and new.provider_thread_id is distinct from old.provider_thread_id then
    raise exception 'conversations: provider_thread_id is write-once' using errcode = '23000';
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. messages: both directions, with inbox triage and handling fields
-- ---------------------------------------------------------------------------
drop trigger messages_guard_update on public.messages; -- recreated below against the new columns

alter table public.messages rename column sender_address to from_address;
alter table public.messages rename constraint messages_sender_address_not_blank_check to messages_from_address_not_blank_check;
alter table public.messages
  add column from_name text,
  add column to_addresses text[] not null default '{}',
  add column occurred_at timestamptz,
  add column analysis_status text not null default 'skipped',
  add column category text,
  add column priority text,
  add column needs_reply boolean,
  add column summary text,
  add column suggested_action text,
  add column analysis_model text,
  add column analyzed_at timestamptz,
  add column status text not null default 'open',
  add column handled_by uuid references public.app_users (id) on delete restrict,
  add column handled_at timestamptz,
  add column read_at timestamptz;

update public.messages
set to_addresses = array[lower(btrim(recipient_address))],
    from_address = lower(btrim(from_address)),
    occurred_at = created_at,
    subject = coalesce(subject, ''),
    body_text = coalesce(body_text, '');

alter table public.messages
  drop column recipient_address,
  drop column external_in_reply_to,
  drop constraint messages_body_present_check,
  drop constraint messages_subject_email_only_check;
alter table public.messages
  alter column occurred_at set not null,
  alter column occurred_at set default now(),
  alter column subject set not null,
  alter column subject set default '',
  alter column body_text set not null,
  alter column body_text set default '';
alter table public.messages
  add constraint messages_from_normalized_check check (from_address = lower(btrim(from_address))),
  add constraint messages_to_size_check check (cardinality(to_addresses) <= 20),
  add constraint messages_outbound_to_check check (direction = 'inbound' or cardinality(to_addresses) >= 1),
  add constraint messages_body_size_check check (char_length(body_text) <= 50000),
  add constraint messages_analysis_status_check check (analysis_status in ('pending', 'done', 'failed', 'skipped')),
  add constraint messages_category_check check (category is null or category in
    ('lead_reply', 'customer_question', 'scheduling', 'quote_or_contract', 'invoice_or_payment', 'supplier', 'spam_or_marketing', 'other')),
  add constraint messages_priority_check check (priority is null or priority in ('urgent', 'high', 'normal', 'low')),
  add constraint messages_status_check check (status in ('open', 'handled', 'archived')),
  add constraint messages_handled_check check ((status = 'open') = (handled_at is null));

comment on column public.messages.occurred_at is 'When the email was sent or received (the provider''s time for inbound mail).';
comment on column public.messages.status is 'Inbox handling state. Meaningful for inbound mail; outbound mail stays open.';
comment on table public.messages is
  'Every email in or out (Resend and Gmail). Content, addresses and times are immutable; provider ids are write-once; only inbox triage and handling fields change.';

create or replace function private.guard_message_update()
returns trigger language plpgsql set search_path = '' as $$
begin
  if (old.provider is not null and new.provider is distinct from old.provider)
     or (old.provider_message_id is not null and new.provider_message_id is distinct from old.provider_message_id)
     or new.conversation_id is distinct from old.conversation_id
     or new.direction is distinct from old.direction
     or new.channel is distinct from old.channel
     or new.from_address is distinct from old.from_address
     or new.from_name is distinct from old.from_name
     or new.to_addresses is distinct from old.to_addresses
     or new.subject is distinct from old.subject
     or new.body_text is distinct from old.body_text
     or new.body_html is distinct from old.body_html
     or new.occurred_at is distinct from old.occurred_at
     or new.campaign_recipient_id is distinct from old.campaign_recipient_id
     or new.created_by_user_id is distinct from old.created_by_user_id
     or new.created_at is distinct from old.created_at then
    raise exception 'messages: content is immutable; only provider ids (once) and inbox triage/handling fields may change'
      using errcode = '23000';
  end if;
  return new;
end;
$$;
create trigger messages_guard_update
  before update on public.messages
  for each row execute function private.guard_message_update();

-- Demo mode: every recipient of an outbound email must be allowlisted.
create or replace function private.guard_message_delivery_demo_mode()
returns trigger language plpgsql set search_path = '' as $$
declare
  demo jsonb;
  recipients text[];
begin
  select s.value into demo from public.settings s where s.key = 'demo_mode';
  if demo is null then
    raise exception 'message_deliveries: demo_mode is not configured; outbound delivery is blocked' using errcode = '23000';
  end if;
  if (demo ->> 'enabled')::boolean then
    select m.to_addresses into recipients from public.messages m where m.id = new.message_id;
    if coalesce(cardinality(recipients), 0) = 0 or exists (
         select 1 from unnest(recipients) r
         where not (coalesce(demo -> 'recipient_allowlist', '[]'::jsonb) ? lower(btrim(r)))) then
      raise exception 'message_deliveries: demo_mode is enabled and a recipient is not allowlisted' using errcode = '23000';
    end if;
  end if;
  return new;
end;
$$;

create index messages_conversation_occurred_idx on public.messages (conversation_id, occurred_at);
create index messages_needs_reply_idx on public.messages (occurred_at desc)
  where direction = 'inbound' and status = 'open' and needs_reply is not false;
create index messages_inbound_recent_idx on public.messages (occurred_at desc) where direction = 'inbound';
create index messages_outbound_recent_idx on public.messages (occurred_at desc) where direction = 'outbound';
create index messages_unread_idx on public.messages (occurred_at desc) where direction = 'inbound' and read_at is null;
create index messages_inbound_sender_idx on public.messages (from_address, occurred_at desc) where direction = 'inbound';
create index messages_handled_by_idx on public.messages (handled_by);

-- ---------------------------------------------------------------------------
-- 3. message_attachments: agreement PDFs we send, or files a customer sent us
-- ---------------------------------------------------------------------------
alter table public.message_attachments
  alter column agreement_document_id drop not null,
  add column filename text,
  add column content_type text,
  add column size_bytes integer,
  add column storage_path text unique;
alter table public.message_attachments
  add constraint message_attachments_one_kind_check check (
    (agreement_document_id is not null and filename is null and content_type is null and size_bytes is null and storage_path is null)
    or (agreement_document_id is null and filename is not null and content_type is not null and size_bytes is not null)),
  add constraint message_attachments_filename_check check (filename is null or char_length(filename) between 1 and 255),
  add constraint message_attachments_size_check check (size_bytes is null or size_bytes >= 0);
create index message_attachments_message_idx on public.message_attachments (message_id);

create or replace function private.guard_message_attachment_insert()
returns trigger language plpgsql set search_path = '' as $$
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

  -- A file that arrived with a customer's email.
  if new.agreement_document_id is null then
    if m_direction is distinct from 'inbound' then
      raise exception 'message_attachments: stored files are only for inbound email' using errcode = '23000';
    end if;
    return new;
  end if;

  if m_direction is distinct from 'outbound' or m_channel is distinct from 'email' then
    raise exception 'message_attachments: agreement documents are only attached to outbound email' using errcode = '23000';
  end if;

  -- Attachments are part of the message content: fixed before any sending attempt exists.
  if exists (select 1 from public.message_deliveries md where md.message_id = new.message_id) then
    raise exception 'message_attachments: cannot attach to a message that already has delivery attempts' using errcode = '23000';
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
    raise exception 'message_attachments: agreement project/contact does not match the message conversation' using errcode = '23000';
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Copy the Gmail inbox into the one model (same ids), then repoint drafts
-- ---------------------------------------------------------------------------
create temporary table inbox_thread_map on commit drop as
select k,
       gen_random_uuid() as conversation_id,
       contact_id,
       provider_thread_id,
       subject,
       created_at
from (
  select coalesce('t:' || provider_thread_id, 'm:' || id::text) as k,
         (array_agg(contact_id order by received_at) filter (where contact_id is not null))[1] as contact_id,
         max(provider_thread_id) as provider_thread_id,
         (array_agg(nullif(btrim(subject), '') order by received_at) filter (where btrim(subject) <> ''))[1] as subject,
         min(created_at) as created_at
  from public.inbox_emails
  group by 1
) g;

insert into public.conversations (id, contact_id, project_id, channel, type, subject, status, provider_thread_id, created_at)
select conversation_id, contact_id, null, 'email', 'service', subject, 'open', provider_thread_id, created_at
from inbox_thread_map;

insert into public.messages (
  id, conversation_id, direction, channel, from_address, from_name, to_addresses, subject, body_text, body_html,
  provider, provider_message_id, occurred_at, analysis_status, category, priority, needs_reply, summary,
  suggested_action, analysis_model, analyzed_at, status, handled_by, handled_at, read_at, created_at)
select e.id, t.conversation_id, e.direction, 'email', e.from_address, e.from_name,
       e.to_addresses[1:20],
       e.subject, e.body_text, e.body_html, e.provider, e.provider_message_id, e.received_at, e.analysis_status,
       e.category, e.priority, e.needs_reply, e.summary, e.suggested_action, e.analysis_model, e.analyzed_at,
       e.status, e.handled_by, e.handled_at, e.read_at, e.created_at
from public.inbox_emails e
join inbox_thread_map t on t.k = coalesce('t:' || e.provider_thread_id, 'm:' || e.id::text);

insert into public.message_attachments (id, message_id, filename, content_type, size_bytes, storage_path, created_at)
select id, email_id, filename, content_type, size_bytes, storage_path, created_at
from public.inbox_attachments;

alter table public.email_drafts drop constraint email_drafts_email_id_fkey;
alter table public.email_drafts rename column email_id to message_id;
alter table public.email_drafts
  add constraint email_drafts_message_id_fkey foreign key (message_id) references public.messages (id) on delete restrict;
alter index public.email_drafts_email_idx rename to email_drafts_message_idx;
alter index public.email_drafts_one_open_per_email rename to email_drafts_one_open_per_message;

drop table public.inbox_attachments;
drop table public.inbox_emails;

-- ---------------------------------------------------------------------------
-- 5. Read model: a message with its conversation's links, for lists and search
-- ---------------------------------------------------------------------------
create view public.mail_messages with (security_invoker = true) as
select m.*, c.contact_id, c.project_id, c.provider_thread_id, c.type as conversation_type
from public.messages m
join public.conversations c on c.id = m.conversation_id;
comment on view public.mail_messages is
  'Messages with their conversation''s contact, project and mail thread. Row security of messages and conversations applies (security_invoker).';
revoke all on public.mail_messages from anon, authenticated;
grant select on public.mail_messages to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 6. Inbox functions, now over one model
-- ---------------------------------------------------------------------------
create or replace function public.email_panel(p_id uuid)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'email', to_jsonb(e) || jsonb_build_object(
      'contacts', (select to_jsonb(c) from (select id, first_name, last_name from public.contacts where id = e.contact_id) c),
      'message_attachments', coalesce((
        select jsonb_agg(to_jsonb(a) order by a.created_at)
        from (select id, filename, content_type, size_bytes, created_at, (storage_path is not null) as stored
              from public.message_attachments where message_id = e.id and agreement_document_id is null) a
      ), '[]'::jsonb)
    ),
    'thread', coalesce((
      select jsonb_agg(to_jsonb(t) order by t.occurred_at)
      from (
        select id, direction, from_address, from_name, body_text, occurred_at
        from public.messages
        where conversation_id = e.conversation_id
        order by occurred_at desc
        limit 30
      ) t
    ), '[]'::jsonb),
    'drafts', coalesce((
      select jsonb_agg(to_jsonb(d))
      from (
        select id, status, subject, body_text, checks, source, error_summary, sent_at
        from public.email_drafts
        where message_id = e.id
        order by created_at desc
        limit 5
      ) d
    ), '[]'::jsonb)
  )
  from public.mail_messages e
  where e.id = p_id;
$$;

-- Conversations where the customer wrote to us, we answered last, and they have been quiet for p_days.
-- Returns the customer's latest email, which is where a follow-up draft is written.
create or replace function public.waiting_on_customers(p_days integer default 3)
returns table (email_id uuid, name text, subject text, sent_at timestamptz, days_waiting integer)
language sql stable set search_path = '' as $$
  with last_msg as (
    select distinct on (m.conversation_id) m.conversation_id, m.direction, m.occurred_at
    from public.messages m
    where m.occurred_at > now() - interval '60 days'
    order by m.conversation_id, m.occurred_at desc
  )
  select t.id,
         coalesce(t.from_name, t.from_address),
         t.subject,
         l.occurred_at,
         floor(extract(epoch from (now() - l.occurred_at)) / 86400)::integer
  from last_msg l
  cross join lateral (
    select i.id, i.from_name, i.from_address, i.subject
    from public.messages i
    where i.conversation_id = l.conversation_id and i.direction = 'inbound'
    order by i.occurred_at desc
    limit 1
  ) t
  where l.direction = 'outbound'
    and l.occurred_at <= now() - make_interval(days => greatest(p_days, 0))
  order by l.occurred_at asc
  limit 200;
$$;
