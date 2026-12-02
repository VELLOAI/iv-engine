-- IV Engine — 009: paid signup through Stripe
-- A purchase on eligoverify.com (Stripe Checkout in the VELLO account) reaches the Edge Function
-- `stripe-webhook`, which (service role) creates the practice, its owner login and the
-- subscription, then emails a one-click setup link. Public sign-up stays off.
-- Clients never write these tables; admins read everything, practice members read their own row.

-- ───────────── practices: who bought, which plan, where setup stands ─────────────
alter table public.practices
  add column if not exists contact_name           text,
  add column if not exists contact_email          text,
  add column if not exists contact_phone          text,
  add column if not exists practice_software      text,
  add column if not exists specialty_label        text,     -- what the buyer picked on the site
  add column if not exists clinicians             text,
  add column if not exists plan                   text check (plan in ('practice','growth')),
  add column if not exists monthly_verifications  integer,
  add column if not exists stripe_customer_id     text,
  add column if not exists onboarding_status      text not null default 'active'
    check (onboarding_status in ('awaiting_setup','setup_sent','active','past_due','canceled')),
  add column if not exists setup_email_sent_at    timestamptz,
  add column if not exists baa_signed_at          timestamptz;

create unique index if not exists practices_stripe_customer_uq
  on public.practices (stripe_customer_id) where stripe_customer_id is not null;

-- ───────────── subscriptions ─────────────
create table if not exists public.subscriptions (
  id                      uuid primary key default gen_random_uuid(),
  practice_id             uuid not null references public.practices(id) on delete cascade,
  stripe_subscription_id  text not null unique,
  stripe_customer_id      text not null,
  stripe_product_id       text,
  stripe_price_id         text,
  plan                    text check (plan in ('practice','growth')),
  status                  text not null,            -- Stripe's own status: active, past_due, canceled…
  current_period_end      timestamptz,
  cancel_at_period_end    boolean not null default false,
  livemode                boolean not null default true,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now()
);
create index if not exists subscriptions_practice_idx on public.subscriptions (practice_id);

drop trigger if exists subscriptions_touch on public.subscriptions;
create trigger subscriptions_touch before update on public.subscriptions
  for each row execute function public.touch_updated_at();

alter table public.subscriptions enable row level security;
drop policy if exists subscriptions_read on public.subscriptions;
create policy subscriptions_read on public.subscriptions
  for select to authenticated using (public.is_practice_member(practice_id));

-- ───────────── Stripe event log (idempotency + audit) ─────────────
create table if not exists public.stripe_events (
  id            text primary key,          -- Stripe event id (evt_…)
  type          text not null,
  livemode      boolean not null,
  received_at   timestamptz not null default now(),
  processed_at  timestamptz,
  outcome       text,                      -- provisioned / updated / ignored_other_product / error …
  practice_id   uuid references public.practices(id) on delete set null,
  error         text
);
alter table public.stripe_events enable row level security;
-- No policies: only the service role (Edge Function) and admin RPCs touch it.

-- ───────────── admin view of billing ─────────────
create or replace function public.admin_billing_overview()
returns table (
  practice_id uuid, name text, plan text, onboarding_status text, contact_name text,
  contact_email text, practice_software text, specialty_label text, clinicians text,
  subscription_status text, current_period_end timestamptz, cancel_at_period_end boolean,
  livemode boolean, setup_email_sent_at timestamptz, created_at timestamptz
) language plpgsql stable security definer set search_path = public as $$
begin
  perform public.iv_require_admin();
  return query
    select p.id, p.name, p.plan, p.onboarding_status, p.contact_name, p.contact_email,
           p.practice_software, p.specialty_label, p.clinicians,
           s.status, s.current_period_end, s.cancel_at_period_end, s.livemode,
           p.setup_email_sent_at, p.created_at
    from public.practices p
    left join lateral (
      select * from public.subscriptions s where s.practice_id = p.id
      order by s.created_at desc limit 1
    ) s on true
    order by p.created_at desc;
end $$;

create or replace function public.admin_recent_stripe_events(p_limit int default 50)
returns setof public.stripe_events
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.iv_require_admin();
  return query select * from public.stripe_events order by received_at desc limit least(coalesce(p_limit, 50), 200);
end $$;

-- A clinic owner finishing first sign-in moves the practice from setup_sent to active.
create or replace function public.mark_password_changed()
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  update auth.users set raw_user_meta_data = coalesce(raw_user_meta_data, '{}'::jsonb) - 'must_change_password'
  where id = auth.uid();
  update public.practices p set onboarding_status = 'active'
  where p.onboarding_status in ('awaiting_setup','setup_sent')
    and exists (select 1 from public.practice_members m where m.practice_id = p.id and m.user_id = auth.uid() and m.role = 'owner');
end $$;

-- Service role only: find an existing login by email (the auth admin API can't filter by email).
create or replace function public.iv_user_id_by_email(p_email text)
returns uuid language sql stable security definer set search_path = public, auth as $$
  select id from auth.users where lower(email) = lower(trim(p_email)) limit 1
$$;
revoke all on function public.iv_user_id_by_email(text) from public, anon, authenticated;
grant execute on function public.iv_user_id_by_email(text) to service_role;

revoke all on function public.admin_billing_overview() from public, anon;
revoke all on function public.admin_recent_stripe_events(int) from public, anon;
grant execute on function public.admin_billing_overview() to authenticated;
grant execute on function public.admin_recent_stripe_events(int) to authenticated;
