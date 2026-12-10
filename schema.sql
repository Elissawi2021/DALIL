-- ============================================================
-- دليل Dalil — قاعدة البيانات (Supabase / PostgreSQL)
-- انسخ هذا الملف كاملاً في: Supabase › SQL Editor › New query › Run
-- ============================================================

-- ---------- الحسابات والأدوار ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'user' check (role in ('user','trader','admin')),
  created_at timestamptz not null default now()
);

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin');
$$;

-- كل حساب جديد يحصل على ملف تلقائياً
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id) values (new.id) on conflict do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- الإعدادات (مبلغ الاشتراك وأرقام الدفع) ----------
create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  fee_month numeric not null default 200 check (fee_month >= 0),
  pay_bankily text,
  pay_sedad text,
  pay_masrvi text
);
insert into public.settings (id) values (1) on conflict do nothing;

-- ---------- التجار ----------
create table if not exists public.traders (
  id uuid primary key references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 2 and 40),
  city text check (char_length(city) <= 40),
  whatsapp text not null check (whatsapp ~ '^[234][0-9]{7}$'),
  pay text[] not null default '{}' check (pay <@ array['bankily','sedad','masrvi']),
  hours text check (char_length(hours) <= 40),
  level int not null default 0 check (level between 0 and 1),
  buy numeric check (buy > 0),
  sell numeric check (sell > 0),
  price_at timestamptz,
  paid_until date,
  created_at timestamptz not null default now()
);

-- التاجر لا يستطيع تغيير توثيقه ولا اشتراكه بنفسه
create or replace function public.traders_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    if tg_op = 'INSERT' then
      new.level := 0; new.paid_until := null;
    else
      new.level := old.level; new.paid_until := old.paid_until; new.created_at := old.created_at;
    end if;
  end if;
  if tg_op = 'INSERT' or new.buy is distinct from old.buy or new.sell is distinct from old.sell then
    new.price_at := now();
  end if;
  return new;
end $$;
drop trigger if exists traders_guard on public.traders;
create trigger traders_guard before insert or update on public.traders
  for each row execute function public.traders_guard();

-- تسجيل التاجر يغيّر دور الحساب إلى «تاجر»
create or replace function public.traders_role() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.profiles set role = 'trader' where id = new.id and role = 'user';
  return new;
end $$;
drop trigger if exists traders_role on public.traders;
create trigger traders_role after insert on public.traders
  for each row execute function public.traders_role();

-- ---------- طلبات التوثيق ----------
create table if not exists public.verifications (
  id bigint generated always as identity primary key,
  trader uuid not null references public.traders(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  note text check (char_length(note) <= 300),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid
);

create or replace function public.verifications_after() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'approved' and old.status <> 'approved' then
    update public.traders set level = 1 where id = new.trader;
  end if;
  return new;
end $$;
drop trigger if exists verifications_after on public.verifications;
create trigger verifications_after after update on public.verifications
  for each row execute function public.verifications_after();

-- ---------- الاشتراكات ----------
create table if not exists public.subscriptions (
  id bigint generated always as identity primary key,
  trader uuid not null references public.traders(id) on delete cascade,
  months int not null check (months in (1,3,6,12)),
  amount numeric not null default 0,
  method text not null check (method in ('bankily','sedad','masrvi')),
  receipt text,
  status text not null default 'pending' check (status in ('pending','active','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid
);

-- المبلغ يُحسب من الإعدادات، لا من التطبيق
create or replace function public.subscriptions_before() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.amount := new.months * (select fee_month from public.settings where id = 1);
    new.status := 'pending';
  elsif new.status <> old.status then
    new.decided_at := now(); new.decided_by := auth.uid();
  end if;
  return new;
end $$;
drop trigger if exists subscriptions_before on public.subscriptions;
create trigger subscriptions_before before insert or update on public.subscriptions
  for each row execute function public.subscriptions_before();

-- تفعيل الاشتراك يمدّد مدة ظهور التاجر
create or replace function public.subscriptions_after() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'active' and old.status <> 'active' then
    update public.traders
      set paid_until = (greatest(coalesce(paid_until, current_date), current_date) + make_interval(months => new.months))::date
      where id = new.trader;
  end if;
  return new;
end $$;
drop trigger if exists subscriptions_after on public.subscriptions;
create trigger subscriptions_after after update on public.subscriptions
  for each row execute function public.subscriptions_after();

-- ---------- الصفقات ----------
create table if not exists public.deals (
  id bigint generated always as identity primary key,
  buyer uuid not null references public.profiles(id) on delete cascade,
  trader uuid not null references public.traders(id) on delete cascade,
  amount numeric not null check (amount > 0),
  status text not null default 'pending' check (status in ('pending','confirmed','rejected')),
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  check (buyer <> trader)
);

create or replace function public.deals_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.status := 'pending'; new.confirmed_at := null; new.created_at := now();
  else
    new.buyer := old.buyer; new.trader := old.trader; new.amount := old.amount; new.created_at := old.created_at;
    if old.status <> 'pending' and not public.is_admin() then new.status := old.status; end if;
    if new.status = 'confirmed' and old.status <> 'confirmed' then new.confirmed_at := now(); end if;
  end if;
  return new;
end $$;
drop trigger if exists deals_guard on public.deals;
create trigger deals_guard before insert or update on public.deals
  for each row execute function public.deals_guard();

-- ---------- التقييمات ----------
create table if not exists public.reviews (
  id bigint generated always as identity primary key,
  deal bigint not null unique references public.deals(id) on delete cascade,
  author uuid not null references public.profiles(id) on delete cascade,
  trader uuid not null references public.traders(id) on delete cascade,
  stars int not null check (stars between 1 and 5),
  comment text check (char_length(comment) <= 200),
  reply text check (char_length(reply) <= 200),
  created_at timestamptz not null default now()
);

-- التاجر يكتب رداً فقط، ولا يغيّر النجوم ولا التعليق
create or replace function public.reviews_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.reply := null; new.created_at := now();
  elsif not public.is_admin() then
    new.deal := old.deal; new.author := old.author; new.trader := old.trader;
    new.stars := old.stars; new.comment := old.comment; new.created_at := old.created_at;
  end if;
  return new;
end $$;
drop trigger if exists reviews_guard on public.reviews;
create trigger reviews_guard before insert or update on public.reviews
  for each row execute function public.reviews_guard();

-- ---------- البلاغات وقائمة التحذير ----------
create table if not exists public.reports (
  id bigint generated always as identity primary key,
  author uuid not null references public.profiles(id) on delete cascade,
  number text not null check (number ~ '^[0-9]{8}$'),
  trader uuid references public.traders(id) on delete set null,
  amount numeric not null check (amount > 0),
  deal_date date not null,
  facts text not null check (char_length(facts) between 10 and 400),
  evidence text[] not null default '{}',
  status text not null default 'open' check (status in ('open','fraud','dispute','fake')),
  reply text check (char_length(reply) <= 400),
  deadline timestamptz not null default now() + interval '72 hours',
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid
);

create table if not exists public.warnings (
  id bigint generated always as identity primary key,
  number text not null check (number ~ '^[0-9]{8}$'),
  amount numeric,
  deal_date date,
  facts text not null,
  report bigint references public.reports(id) on delete set null,
  created_at timestamptz not null default now()
);

-- البلاغ يرتبط تلقائياً بالتاجر صاحب الرقم، والمتهم يكتب رده فقط
create or replace function public.reports_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.status := 'open'; new.reply := null; new.created_at := now();
    new.deadline := now() + interval '72 hours'; new.decided_at := null; new.decided_by := null;
    select id into new.trader from public.traders where whatsapp = new.number limit 1;
  elsif not public.is_admin() then
    new.author := old.author; new.number := old.number; new.trader := old.trader; new.amount := old.amount;
    new.deal_date := old.deal_date; new.facts := old.facts; new.evidence := old.evidence;
    new.status := old.status; new.deadline := old.deadline; new.created_at := old.created_at;
    new.decided_at := old.decided_at; new.decided_by := old.decided_by;
    if old.status <> 'open' then new.reply := old.reply; end if;
  elsif new.status <> old.status then
    new.decided_at := now(); new.decided_by := auth.uid();
  end if;
  return new;
end $$;
drop trigger if exists reports_guard on public.reports;
create trigger reports_guard before insert or update on public.reports
  for each row execute function public.reports_guard();

-- احتيال مثبت: الرقم إلى قائمة التحذير، وإلغاء توثيق التاجر
create or replace function public.reports_after() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'fraud' and old.status = 'open' then
    insert into public.warnings (number, amount, deal_date, facts, report)
      values (new.number, new.amount, new.deal_date, new.facts, new.id);
    if new.trader is not null then
      update public.traders set level = 0, buy = null, sell = null, paid_until = null where id = new.trader;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists reports_after on public.reports;
create trigger reports_after after update on public.reports
  for each row execute function public.reports_after();

-- ---------- ما يراه الجميع ----------
-- يظهر التاجر فقط إذا كان موثّقاً واشتراكه ساري المفعول.
-- «موثوق» يُحسب تلقائياً: 20 تقييماً على الأقل ومتوسط 4.5 أو أكثر.
-- تقييمات الحسابات التي عمرها أقل من 7 أيام لا تُحسب.
create or replace view public.public_traders as
select t.id, t.name, t.city, t.whatsapp, t.pay, t.hours, t.buy, t.sell, t.price_at,
  (select count(*) from public.deals d where d.trader = t.id and d.status = 'confirmed')::int as n_deals,
  coalesce(r.n, 0)::int as n_reviews,
  r.avg_stars,
  exists (select 1 from public.reports p where p.trader = t.id and p.status = 'open') as held,
  case when coalesce(r.n, 0) >= 20 and coalesce(r.avg_stars, 0) >= 4.5 then 2 else 1 end as level
from public.traders t
left join lateral (
  select count(*) as n, round(avg(v.stars), 2) as avg_stars
  from public.reviews v join public.profiles a on a.id = v.author
  where v.trader = t.id and a.created_at < v.created_at - interval '7 days'
) r on true
where t.level >= 1 and t.paid_until >= current_date;

create or replace view public.public_reviews as
select v.id, v.trader, v.stars, v.comment, v.reply, v.created_at
from public.reviews v join public.profiles a on a.id = v.author
where a.created_at < v.created_at - interval '7 days';

-- ---------- الصلاحيات (Row Level Security) ----------
alter table public.profiles enable row level security;
alter table public.settings enable row level security;
alter table public.traders enable row level security;
alter table public.verifications enable row level security;
alter table public.subscriptions enable row level security;
alter table public.deals enable row level security;
alter table public.reviews enable row level security;
alter table public.reports enable row level security;
alter table public.warnings enable row level security;

drop policy if exists p_profiles_sel on public.profiles;
create policy p_profiles_sel on public.profiles for select using (id = auth.uid() or public.is_admin());
drop policy if exists p_profiles_upd on public.profiles;
create policy p_profiles_upd on public.profiles for update using (public.is_admin());

drop policy if exists p_settings_sel on public.settings;
create policy p_settings_sel on public.settings for select using (true);
drop policy if exists p_settings_upd on public.settings;
create policy p_settings_upd on public.settings for update using (public.is_admin());

drop policy if exists p_traders_sel on public.traders;
create policy p_traders_sel on public.traders for select using (id = auth.uid() or public.is_admin());
drop policy if exists p_traders_ins on public.traders;
create policy p_traders_ins on public.traders for insert with check (id = auth.uid());
drop policy if exists p_traders_upd on public.traders;
create policy p_traders_upd on public.traders for update using (id = auth.uid() or public.is_admin());

drop policy if exists p_ver_sel on public.verifications;
create policy p_ver_sel on public.verifications for select using (trader = auth.uid() or public.is_admin());
drop policy if exists p_ver_ins on public.verifications;
create policy p_ver_ins on public.verifications for insert with check (trader = auth.uid() and status = 'pending');
drop policy if exists p_ver_upd on public.verifications;
create policy p_ver_upd on public.verifications for update using (public.is_admin());

drop policy if exists p_sub_sel on public.subscriptions;
create policy p_sub_sel on public.subscriptions for select using (trader = auth.uid() or public.is_admin());
drop policy if exists p_sub_ins on public.subscriptions;
create policy p_sub_ins on public.subscriptions for insert with check (trader = auth.uid());
drop policy if exists p_sub_upd on public.subscriptions;
create policy p_sub_upd on public.subscriptions for update using (public.is_admin());

drop policy if exists p_deals_sel on public.deals;
create policy p_deals_sel on public.deals for select using (buyer = auth.uid() or trader = auth.uid() or public.is_admin());
drop policy if exists p_deals_ins on public.deals;
create policy p_deals_ins on public.deals for insert with check (
  buyer = auth.uid() and exists (select 1 from public.public_traders pt where pt.id = trader));
drop policy if exists p_deals_upd on public.deals;
create policy p_deals_upd on public.deals for update using ((trader = auth.uid() and status = 'pending') or public.is_admin())
  with check (trader = auth.uid() or public.is_admin());

drop policy if exists p_rev_sel on public.reviews;
create policy p_rev_sel on public.reviews for select using (author = auth.uid() or trader = auth.uid() or public.is_admin());
drop policy if exists p_rev_ins on public.reviews;
create policy p_rev_ins on public.reviews for insert with check (
  author = auth.uid() and exists (
    select 1 from public.deals d where d.id = deal and d.buyer = auth.uid() and d.trader = reviews.trader and d.status = 'confirmed'));
drop policy if exists p_rev_upd on public.reviews;
create policy p_rev_upd on public.reviews for update using (trader = auth.uid() or public.is_admin());

drop policy if exists p_rep_sel on public.reports;
create policy p_rep_sel on public.reports for select using (author = auth.uid() or trader = auth.uid() or public.is_admin());
drop policy if exists p_rep_ins on public.reports;
create policy p_rep_ins on public.reports for insert with check (author = auth.uid());
drop policy if exists p_rep_upd on public.reports;
create policy p_rep_upd on public.reports for update using (trader = auth.uid() or public.is_admin());

drop policy if exists p_warn_sel on public.warnings;
create policy p_warn_sel on public.warnings for select using (true);
drop policy if exists p_warn_all on public.warnings;
create policy p_warn_all on public.warnings for all using (public.is_admin()) with check (public.is_admin());

-- صلاحيات الوصول عبر الـ API (الحماية الفعلية تأتي من قواعد RLS أعلاه)
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant select on public.public_traders, public.public_reviews, public.settings, public.warnings to anon;

-- ---------- الملفات: الأدلة والإيصالات (خاصة) ----------
insert into storage.buckets (id, name, public) values ('evidence','evidence', false), ('receipts','receipts', false)
  on conflict (id) do nothing;

drop policy if exists p_files_ins on storage.objects;
create policy p_files_ins on storage.objects for insert to authenticated
  with check (bucket_id in ('evidence','receipts') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists p_files_sel on storage.objects;
create policy p_files_sel on storage.objects for select to authenticated
  using (bucket_id in ('evidence','receipts') and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ============================================================
-- بعد أن تنشئ حسابك في المنصة، اجعل نفسك مراجعاً بهذا الأمر
-- (غيّر البريد إلى بريدك ثم شغّله وحده):
-- update public.profiles set role = 'admin'
--   where id = (select id from auth.users where email = 'ضع-بريدك-هنا');
-- ============================================================
-- ============================================================
-- دليل — التحديث 2: إعلانات شراء وبيع لكل تاجر (مثل Binance P2P)
-- شغّله مرة واحدة في Supabase › SQL Editor (Database) بعد schema.sql
-- ============================================================

-- إعلان البيع (التاجر يبيع USDT) وإعلان الشراء (التاجر يشتري USDT)
alter table public.traders
  add column if not exists sell_on boolean not null default true,
  add column if not exists sell_qty numeric check (sell_qty >= 0),
  add column if not exists sell_min numeric check (sell_min > 0),
  add column if not exists sell_max numeric check (sell_max > 0),
  add column if not exists buy_on boolean not null default true,
  add column if not exists buy_qty numeric check (buy_qty >= 0),
  add column if not exists buy_min numeric check (buy_min > 0),
  add column if not exists buy_max numeric check (buy_max > 0);

do $$ begin
  alter table public.traders add constraint traders_sell_limits check (sell_min is null or sell_max is null or sell_min <= sell_max);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.traders add constraint traders_buy_limits check (buy_min is null or buy_max is null or buy_min <= buy_max);
exception when duplicate_object then null; end $$;

-- نوع الصفقة من جهة المستخدم: اشترى USDT من التاجر أو باعه له
alter table public.deals
  add column if not exists side text not null default 'buy' check (side in ('buy','sell'));

-- وقت التحديث يتغير عند تعديل أي شيء في الإعلانين
create or replace function public.traders_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    if tg_op = 'INSERT' then
      new.level := 0; new.paid_until := null;
    else
      new.level := old.level; new.paid_until := old.paid_until; new.created_at := old.created_at;
    end if;
  end if;
  if tg_op = 'INSERT' or
     (new.buy, new.sell, new.sell_on, new.sell_qty, new.sell_min, new.sell_max, new.buy_on, new.buy_qty, new.buy_min, new.buy_max)
     is distinct from
     (old.buy, old.sell, old.sell_on, old.sell_qty, old.sell_min, old.sell_max, old.buy_on, old.buy_qty, old.buy_min, old.buy_max) then
    new.price_at := now();
  end if;
  return new;
end $$;

-- ما يراه الجميع: الأعمدة الجديدة + نسبة إتمام الصفقات
create or replace view public.public_traders as
select t.id, t.name, t.city, t.whatsapp, t.pay, t.hours, t.buy, t.sell, t.price_at,
  (select count(*) from public.deals d where d.trader = t.id and d.status = 'confirmed')::int as n_deals,
  coalesce(r.n, 0)::int as n_reviews,
  r.avg_stars,
  exists (select 1 from public.reports p where p.trader = t.id and p.status = 'open') as held,
  case when coalesce(r.n, 0) >= 20 and coalesce(r.avg_stars, 0) >= 4.5 then 2 else 1 end as level,
  t.sell_on, t.sell_qty, t.sell_min, t.sell_max,
  t.buy_on, t.buy_qty, t.buy_min, t.buy_max,
  (select round(100.0 * count(*) filter (where d.status = 'confirmed') / nullif(count(*) filter (where d.status in ('confirmed','rejected')), 0))
     from public.deals d where d.trader = t.id)::int as completion
from public.traders t
left join lateral (
  select count(*) as n, round(avg(v.stars), 2) as avg_stars
  from public.reviews v join public.profiles a on a.id = v.author
  where v.trader = t.id and a.created_at < v.created_at - interval '7 days'
) r on true
where t.level >= 1 and t.paid_until >= current_date;

grant select on public.public_traders to anon, authenticated;
-- ============================================================
-- دليل — التحديث 3: محادثة داخل المنصة لكل صفقة (مثل Binance P2P)
-- شغّله مرة واحدة في Supabase › SQL Editor (Database)
-- ============================================================

-- سعر الصفقة وكميتها وقت الطلب
alter table public.deals
  add column if not exists price numeric check (price > 0),
  add column if not exists qty numeric check (qty > 0);


-- السعر والكمية لا يتغيران بعد إنشاء الصفقة
create or replace function public.deals_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.status := 'pending'; new.confirmed_at := null; new.created_at := now();
  else
    new.buyer := old.buyer; new.trader := old.trader; new.amount := old.amount; new.created_at := old.created_at;
    new.price := old.price; new.qty := old.qty; new.side := old.side;
    if old.status <> 'pending' and not public.is_admin() then new.status := old.status; end if;
    if new.status = 'confirmed' and old.status <> 'confirmed' then new.confirmed_at := now(); end if;
  end if;
  return new;
end $$;

-- رسائل المحادثة: كل رسالة تابعة لصفقة
create table if not exists public.messages (
  id bigint generated always as identity primary key,
  deal bigint not null references public.deals(id) on delete cascade,
  sender uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 1000),
  created_at timestamptz not null default now()
);
create index if not exists messages_deal_idx on public.messages (deal, id);

-- المرسل والوقت يحددهما الخادم، لا التطبيق
create or replace function public.messages_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.sender := auth.uid();
  new.created_at := now();
  return new;
end $$;
drop trigger if exists messages_guard on public.messages;
create trigger messages_guard before insert on public.messages
  for each row execute function public.messages_guard();

-- طرف في الصفقة؟ (المشتري/البائع أو التاجر)
create or replace function public.in_deal(d bigint) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.deals x where x.id = d and (x.buyer = auth.uid() or x.trader = auth.uid()));
$$;

alter table public.messages enable row level security;
drop policy if exists p_msg_sel on public.messages;
create policy p_msg_sel on public.messages for select using (public.in_deal(deal) or public.is_admin());
drop policy if exists p_msg_ins on public.messages;
create policy p_msg_ins on public.messages for insert with check (public.in_deal(deal));

grant select, insert on public.messages to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- وصول الرسائل فوراً (Realtime)
do $$ begin
  alter publication supabase_realtime add table public.messages;
exception when others then null; end $$;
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
