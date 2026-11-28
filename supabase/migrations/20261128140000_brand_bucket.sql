-- Decision 2026-11-28 (step 3a): each client's logo lives in their own database's storage, in a public
-- "brand" bucket, so emails, PDFs, the widget and the dashboard can all show it. Public read only: files are
-- written by the setup script with the service role, never by visitors. PNG or JPEG so PDFs can embed it.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('brand', 'brand', true, 1048576, array['image/png', 'image/jpeg'])
on conflict (id) do nothing;
