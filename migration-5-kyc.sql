-- ============================================================
-- دليل — التحديث 5: طلب توثيق ببطاقة التعريف وصورة الوجه
-- شغّله مرة واحدة في Supabase › SQL Editor (Database)
-- ============================================================

alter table public.verifications
  add column if not exists full_name text check (char_length(full_name) between 3 and 80),
  add column if not exists id_number text check (id_number ~ '^[0-9A-Za-z]{6,20}$'),
  add column if not exists id_photo text,
  add column if not exists selfie text;

-- طلب جديد يجب أن يحمل الاسم الكامل ورقم البطاقة وصورتيها
create or replace function public.verifications_new() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.full_name is null or new.id_number is null or new.id_photo is null or new.selfie is null then
    raise exception 'missing identity data';
  end if;
  new.status := 'pending'; new.created_at := now(); new.decided_at := null; new.decided_by := null;
  return new;
end $$;
drop trigger if exists verifications_new on public.verifications;
create trigger verifications_new before insert on public.verifications
  for each row execute function public.verifications_new();

-- طلب واحد مفتوح فقط لكل تاجر
create unique index if not exists verifications_one_pending on public.verifications (trader) where status = 'pending';

-- مخزن خاص لصور الهوية: يراها صاحبها والمراجع فقط، والمراجع وحده يحذفها
insert into storage.buckets (id, name, public) values ('kyc','kyc', false) on conflict (id) do nothing;

drop policy if exists p_files_ins on storage.objects;
create policy p_files_ins on storage.objects for insert to authenticated
  with check (bucket_id in ('evidence','receipts','kyc') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists p_files_sel on storage.objects;
create policy p_files_sel on storage.objects for select to authenticated
  using (bucket_id in ('evidence','receipts','kyc') and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));
drop policy if exists p_kyc_del on storage.objects;
create policy p_kyc_del on storage.objects for delete to authenticated
  using (bucket_id = 'kyc' and public.is_admin());
