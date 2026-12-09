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
