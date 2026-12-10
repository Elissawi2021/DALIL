-- ============================================================
-- دليل — التحديث 4: رسالة بريد للمراجع عند كل طلب توثيق أو إيصال أو بلاغ
-- يرسل عبر Brevo. شغّله مرة واحدة في Supabase › SQL Editor (Database)
-- قبله: احفظ مفتاح Brevo API في الخزنة (Vault) بالأمر الموجود في الدليل.
-- ============================================================

create extension if not exists pg_net with schema extensions;

-- البريد الذي تصله التنبيهات، وبريد المرسل الموثَّق في Brevo
alter table public.settings
  add column if not exists notify_email text,
  add column if not exists sender_email text;

-- يرسل رسالة عبر Brevo. أي خطأ هنا لا يمنع حفظ الطلب أبداً.
create or replace function public.notify_admin(subj text, body text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  k text; dest text; snd text;
begin
  select notify_email, sender_email into dest, snd from public.settings where id = 1;
  if dest is null or snd is null then return; end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  if k is null then return; end if;
  perform net.http_post(
    url := 'https://api.brevo.com/v3/smtp/email',
    headers := jsonb_build_object('api-key', k, 'content-type', 'application/json', 'accept', 'application/json'),
    body := jsonb_build_object(
      'sender', jsonb_build_object('email', snd, 'name', 'Dalil دليل'),
      'to', jsonb_build_array(jsonb_build_object('email', dest)),
      'subject', subj,
      'htmlContent', '<div dir="rtl" style="font-family:Tahoma,Arial;font-size:16px">' || body ||
        '<p><a href="https://dalil.kiffaa.com/#me">افتح لوحة المراجعة</a></p></div>')
  );
exception when others then
  raise warning 'notify_admin failed: %', sqlerrm;
end $$;

revoke all on function public.notify_admin(text, text) from public, anon, authenticated;

-- طلب توثيق جديد
create or replace function public.on_verification_new() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text; w text;
begin
  select name, whatsapp into n, w from public.traders where id = new.trader;
  perform public.notify_admin('دليل: طلب توثيق جديد من ' || coalesce(n, '?'),
    '<p>طلب التاجر <b>' || coalesce(n, '?') || '</b> التوثيق.</p><p>واتساب: +222 ' || coalesce(w, '') || '</p>');
  return new;
end $$;
drop trigger if exists on_verification_new on public.verifications;
create trigger on_verification_new after insert on public.verifications
  for each row execute function public.on_verification_new();

-- إيصال اشتراك جديد
create or replace function public.on_subscription_new() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text;
begin
  select name into n from public.traders where id = new.trader;
  perform public.notify_admin('دليل: إيصال اشتراك من ' || coalesce(n, '?'),
    '<p>أرسل <b>' || coalesce(n, '?') || '</b> إيصال اشتراك ' || new.months || ' شهر بمبلغ ' || new.amount || ' أوقية عبر ' || new.method || '.</p>');
  return new;
end $$;
drop trigger if exists on_subscription_new on public.subscriptions;
create trigger on_subscription_new after insert on public.subscriptions
  for each row execute function public.on_subscription_new();

-- بلاغ احتيال جديد
create or replace function public.on_report_new() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.notify_admin('دليل: بلاغ احتيال جديد',
    '<p>بلاغ عن الرقم <b>+222 ' || new.number || '</b> بمبلغ ' || new.amount || ' أوقية.</p>');
  return new;
end $$;
drop trigger if exists on_report_new on public.reports;
create trigger on_report_new after insert on public.reports
  for each row execute function public.on_report_new();
