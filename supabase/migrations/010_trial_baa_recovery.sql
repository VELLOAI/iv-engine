-- IV Engine — 010: trial, BAA-on-file, lead link, abandoned-checkout recovery
-- Site changes (Dec 4): Checkout Sessions carry metadata brand=eligo, plan, practice_name, contact_name,
-- lead_id (= client_reference_id). Every subscription starts with a 14-day trial. Practice details and the
-- signed BAA arrive later on the subscription's metadata (customer.subscription.updated):
--   specialty, practice_software, clinicians, phone, baa_record_id, baa_signed_at, baa_version,
--   baa_signer_email, baa_sha256. The BAA itself stays in the marketing site's database.

alter table public.practices
  add column if not exists lead_id              text,
  add column if not exists checkout_session_id  text,
  add column if not exists trial_ends_at        timestamptz,
  add column if not exists baa_record_id        text,
  add column if not exists baa_version          text,
  add column if not exists baa_signer_email     text,
  add column if not exists baa_sha256           text,
  add column if not exists trial_reminder_sent_at timestamptz;

create index if not exists practices_lead_idx on public.practices (lead_id) where lead_id is not null;

alter table public.subscriptions
  add column if not exists trial_end timestamptz;

-- One recovery email per lead (client_reference_id), whatever happens.
create table if not exists public.checkout_recovery_emails (
  lead_key             text primary key,      -- client_reference_id, else the checkout session id
  checkout_session_id  text not null,
  email                text,
  outcome              text not null,         -- sent / skipped_subscribed / skipped_opt_out / skipped_no_email / failed
  livemode             boolean not null,
  created_at           timestamptz not null default now()
);
alter table public.checkout_recovery_emails enable row level security;
-- No policies: service role only.

-- Billing overview gains trial, BAA and lead columns (return type changes → drop first).
drop function if exists public.admin_billing_overview();
create function public.admin_billing_overview()
returns table (
  practice_id uuid, name text, plan text, onboarding_status text, contact_name text,
  contact_email text, practice_software text, specialty_label text, clinicians text,
  subscription_status text, current_period_end timestamptz, trial_end timestamptz,
  cancel_at_period_end boolean, livemode boolean, setup_email_sent_at timestamptz,
  baa_signed_at timestamptz, baa_signer_email text, lead_id text, created_at timestamptz
) language plpgsql stable security definer set search_path = public as $$
begin
  perform public.iv_require_admin();
  return query
    select p.id, p.name, p.plan, p.onboarding_status, p.contact_name, p.contact_email,
           p.practice_software, p.specialty_label, p.clinicians,
           s.status, s.current_period_end, coalesce(s.trial_end, p.trial_ends_at),
           s.cancel_at_period_end, s.livemode, p.setup_email_sent_at,
           p.baa_signed_at, p.baa_signer_email, p.lead_id, p.created_at
    from public.practices p
    left join lateral (
      select * from public.subscriptions s where s.practice_id = p.id
      order by s.created_at desc limit 1
    ) s on true
    order by p.created_at desc;
end $$;
revoke all on function public.admin_billing_overview() from public, anon;
grant execute on function public.admin_billing_overview() to authenticated;
