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
