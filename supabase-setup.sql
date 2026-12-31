-- ============================================================
-- Support Hub — Supabase setup (login + shared database)
-- Run this whole file once in: Supabase Dashboard -> SQL Editor
-- Safe to re-run: tables/policies use IF NOT EXISTS / drop-if-exists.
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- Tables ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  display_name text,
  country text,
  points integer not null default 50 check (points >= 0),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.links (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid references public.profiles(id) on delete set null,
  name text not null,
  handle text,
  platform text not null,
  url text not null,
  want text not null default 'Follow',
  description text,
  country text,
  supports integer not null default 0,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now()
);

create table if not exists public.campaigns (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid references public.profiles(id) on delete set null,
  title text not null,
  platform text not null,
  url text not null,
  want text not null default 'Follow',
  handle text,
  target integer not null check (target > 0),
  points_spent integer not null check (points_spent > 0),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now()
);

create table if not exists public.proofs (
  id uuid primary key default gen_random_uuid(),
  submitter_id uuid not null references public.profiles(id) on delete cascade,
  link_id uuid not null references public.links(id) on delete cascade,
  submitter_name text not null,
  profile_url text,
  image_path text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles(id)
);
-- Screenshot proof also stores the submitter's own ID/profile link (safe on existing DBs)
alter table public.proofs add column if not exists profile_url text;

-- One live proof per user per link (rejected proofs may be resubmitted)
create unique index if not exists proofs_one_live_per_user_link
  on public.proofs(submitter_id, link_id) where status in ('pending','approved');

create table if not exists public.point_transactions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  amount integer not null,
  reason text,
  created_at timestamptz not null default now()
);

-- ---------- Helper: is the caller an admin? ----------
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;

-- ---------- Auto-create a profile (50 starting points) on signup ----------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, display_name, country, age)
  values (new.id, new.email,
          coalesce(new.raw_user_meta_data->>'display_name', split_part(new.email,'@',1)),
          new.raw_user_meta_data->>'country',
          nullif(new.raw_user_meta_data->>'age','')::integer)
  on conflict (id) do nothing;
  return new;
end; $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- Row Level Security ----------
alter table public.profiles enable row level security;
alter table public.links enable row level security;
alter table public.campaigns enable row level security;
alter table public.proofs enable row level security;
alter table public.point_transactions enable row level security;

-- profiles: read own (admin reads all); create own; only admin updates rows
-- (points/is_admin change only through the RPCs below, never directly)
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select
  using (id = auth.uid() or public.is_admin());
drop policy if exists profiles_insert on public.profiles;
create policy profiles_insert on public.profiles for insert
  with check (id = auth.uid() and points = 50 and is_admin = false);
drop policy if exists profiles_update_admin on public.profiles;
create policy profiles_update_admin on public.profiles for update
  using (public.is_admin()) with check (public.is_admin());

-- links: approved are public; owner sees own; admin sees/updates all;
-- a logged-in user may submit a pending link as themselves
drop policy if exists links_select on public.links;
create policy links_select on public.links for select
  using (status = 'approved' or owner_id = auth.uid() or public.is_admin());
drop policy if exists links_insert on public.links;
create policy links_insert on public.links for insert to authenticated
  with check (owner_id = auth.uid() and status = 'pending' and supports = 0);
drop policy if exists links_update_admin on public.links;
create policy links_update_admin on public.links for update
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists links_delete_admin on public.links;
create policy links_delete_admin on public.links for delete
  using (public.is_admin());

-- campaigns: approved are public; owner/admin see the rest.
-- No direct insert/update: create/approve/reject go through RPCs so
-- points are deducted/refunded atomically.
drop policy if exists campaigns_select on public.campaigns;
create policy campaigns_select on public.campaigns for select
  using (status = 'approved' or owner_id = auth.uid() or public.is_admin());

-- proofs: submitter and admin only; submit own pending proof;
-- approve/reject only through RPCs (so +1 point is atomic)
drop policy if exists proofs_select on public.proofs;
create policy proofs_select on public.proofs for select
  using (submitter_id = auth.uid() or public.is_admin());
drop policy if exists proofs_insert on public.proofs;
create policy proofs_insert on public.proofs for insert to authenticated
  with check (submitter_id = auth.uid() and status = 'pending');

-- point history: own rows, admin sees all
drop policy if exists tx_select on public.point_transactions;
create policy tx_select on public.point_transactions for select
  using (user_id = auth.uid() or public.is_admin());

-- ---------- RPCs (atomic point movements) ----------
-- Create a campaign: deduct points, insert as pending for admin approval
create or replace function public.create_campaign(
  p_title text, p_platform text, p_url text, p_want text, p_target integer)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_points integer;
begin
  if auth.uid() is null then raise exception 'login required'; end if;
  if p_target is null or p_target < 1 then raise exception 'target must be at least 1'; end if;
  select points into v_points from public.profiles where id = auth.uid() for update;
  if v_points is null then raise exception 'profile not found'; end if;
  if v_points < p_target then raise exception 'not enough points'; end if;
  update public.profiles set points = points - p_target where id = auth.uid();
  insert into public.point_transactions(user_id, amount, reason)
    values (auth.uid(), -p_target, 'campaign: ' || p_title);
  insert into public.campaigns(owner_id, title, platform, url, want, target, points_spent, status)
    values (auth.uid(), p_title, p_platform, p_url, coalesce(p_want,'Follow'), p_target, p_target, 'pending')
    returning id into v_id;
  return v_id;
end; $$;

create or replace function public.approve_campaign(p_campaign_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.campaigns set status = 'approved'
   where id = p_campaign_id and status = 'pending';
  if not found then raise exception 'campaign not pending'; end if;
end; $$;

-- Reject a campaign and refund the spent points to its owner
create or replace function public.reject_campaign(p_campaign_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_owner uuid; v_spent integer;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.campaigns set status = 'rejected'
   where id = p_campaign_id and status = 'pending'
   returning owner_id, points_spent into v_owner, v_spent;
  if not found then raise exception 'campaign not pending'; end if;
  if v_owner is not null then
    update public.profiles set points = points + v_spent where id = v_owner;
    insert into public.point_transactions(user_id, amount, reason)
      values (v_owner, v_spent, 'campaign rejected - refund');
  end if;
end; $$;

-- Approve screenshot proof: +1 point to submitter, +1 support on the link
create or replace function public.approve_proof(p_proof_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_submitter uuid; v_link uuid;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.proofs
     set status = 'approved', decided_at = now(), decided_by = auth.uid()
   where id = p_proof_id and status = 'pending'
   returning submitter_id, link_id into v_submitter, v_link;
  if not found then raise exception 'proof not pending'; end if;
  update public.profiles set points = points + 1 where id = v_submitter;
  update public.links set supports = supports + 1 where id = v_link;
  insert into public.point_transactions(user_id, amount, reason)
    values (v_submitter, 1, 'screenshot proof approved');
end; $$;

create or replace function public.reject_proof(p_proof_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.proofs
     set status = 'rejected', decided_at = now(), decided_by = auth.uid()
   where id = p_proof_id and status = 'pending';
  if not found then raise exception 'proof not pending'; end if;
end; $$;

-- Admin gives points (e.g. after verifying a bKash/PayPal/Binance payment)
create or replace function public.give_points(p_user_id uuid, p_amount integer, p_reason text default 'admin give')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if p_amount is null or p_amount < 1 then raise exception 'amount must be at least 1'; end if;
  update public.profiles set points = points + p_amount where id = p_user_id;
  if not found then raise exception 'user not found'; end if;
  insert into public.point_transactions(user_id, amount, reason)
    values (p_user_id, p_amount, coalesce(p_reason,'admin give'));
end; $$;

-- ---------- Screenshot storage bucket (private) ----------
-- Files live at: proofs/<user-id>/<link-id>-<timestamp>.jpg
insert into storage.buckets (id, name, public)
values ('proofs', 'proofs', false)
on conflict (id) do nothing;

drop policy if exists proofs_upload_own on storage.objects;
create policy proofs_upload_own on storage.objects for insert to authenticated
  with check (bucket_id = 'proofs' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists proofs_read_own_or_admin on storage.objects;
create policy proofs_read_own_or_admin on storage.objects for select to authenticated
  using (bucket_id = 'proofs'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

drop policy if exists proofs_delete_own_or_admin on storage.objects;
create policy proofs_delete_own_or_admin on storage.objects for delete to authenticated
  using (bucket_id = 'proofs'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ---------- Payments: buy-points screenshot, admin approve = points ----------
create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  email text not null,
  tier integer not null check (tier >= 100),
  points integer not null check (points >= 100),
  amount_text text,
  method text not null check (method in ('bKash','PayPal','Binance')),
  image_path text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles(id),
  check (points = tier)
);
alter table public.payments enable row level security;

-- payments: owner and admin only; a logged-in user submits own pending
-- payment (any points >= 100, points must equal the tier column which now
-- stores the custom amount, screenshot in own storage folder);
-- approve/reject only through RPCs below (so points are added atomically)
drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments for select
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists payments_insert on public.payments;
create policy payments_insert on public.payments for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending' and points = tier and points >= 100
              and split_part(image_path,'/',1) = auth.uid()::text);

grant select, insert on public.payments to authenticated;

-- Approve payment: add the paid points (any amount >= 100) to the buyer + transaction record
create or replace function public.approve_payment(p_payment_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_points integer; v_method text;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.payments
     set status = 'approved', decided_at = now(), decided_by = auth.uid()
   where id = p_payment_id and status = 'pending'
   returning user_id, points, method into v_user, v_points, v_method;
  if not found then raise exception 'payment not pending'; end if;
  update public.profiles set points = points + v_points where id = v_user;
  if not found then raise exception 'user not found'; end if;
  insert into public.point_transactions(user_id, amount, reason)
    values (v_user, v_points, 'payment approved (' || coalesce(v_method,'') || ')');
end; $$;

create or replace function public.reject_payment(p_payment_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.payments
     set status = 'rejected', decided_at = now(), decided_by = auth.uid()
   where id = p_payment_id and status = 'pending';
  if not found then raise exception 'payment not pending'; end if;
end; $$;

grant execute on function public.approve_payment(uuid) to authenticated;
grant execute on function public.reject_payment(uuid) to authenticated;

-- ---------- Payment screenshot storage bucket (private) ----------
-- Files live at: payments/<user-id>/<points>-<timestamp>.jpg
insert into storage.buckets (id, name, public)
values ('payments', 'payments', false)
on conflict (id) do nothing;

drop policy if exists payments_upload_own on storage.objects;
create policy payments_upload_own on storage.objects for insert to authenticated
  with check (bucket_id = 'payments' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists payments_read_own_or_admin on storage.objects;
create policy payments_read_own_or_admin on storage.objects for select to authenticated
  using (bucket_id = 'payments'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

drop policy if exists payments_delete_own_or_admin on storage.objects;
create policy payments_delete_own_or_admin on storage.objects for delete to authenticated
  using (bucket_id = 'payments'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ---------- Seed: Affiliate Launch Lab links (approved, public) ----------
insert into public.links (name, handle, platform, url, want, description, country, status)
select 'Affiliate Launch Lab','@AffiliateLaunchLab','Facebook',
       'https://www.facebook.com/AffiliateLaunchLab/','Follow',
       'Daily AI tools, KDP tools and affiliate updates.','BD','approved'
where not exists (select 1 from public.links where url = 'https://www.facebook.com/AffiliateLaunchLab/');

insert into public.links (name, handle, platform, url, want, description, country, status)
select 'Affiliate Launch Lab','@AffiliateLaunchLab','YouTube',
       'https://www.youtube.com/@AffiliateLaunchLab','Subscribe',
       'AI tool videos and online-business updates.','BD','approved'
where not exists (select 1 from public.links where url = 'https://www.youtube.com/@AffiliateLaunchLab');

-- ============================================================
-- AFTER signup, make the owner an admin (change the email):
--   update public.profiles set is_admin = true
--    where email = 'OWNER_EMAIL_HERE';
-- ============================================================

-- ===== Login gate: age + photo + forgot-password profile save =====
alter table public.profiles add column if not exists age integer;
alter table public.profiles add column if not exists photo_url text;
insert into storage.buckets (id, name, public) values ('avatars','avatars',true)
on conflict (id) do update set public = true;
drop policy if exists avatars_upload_own on storage.objects;
create policy avatars_upload_own on storage.objects for insert to authenticated
  with check (bucket_id='avatars' and (storage.foldername(name))[1]=auth.uid()::text);
drop policy if exists avatars_update_own on storage.objects;
create policy avatars_update_own on storage.objects for update to authenticated
  using (bucket_id='avatars' and (storage.foldername(name))[1]=auth.uid()::text)
  with check (bucket_id='avatars' and (storage.foldername(name))[1]=auth.uid()::text);
drop policy if exists avatars_read_public on storage.objects;
create policy avatars_read_public on storage.objects for select
  using (bucket_id='avatars');
create or replace function public.update_my_profile(p_age integer, p_photo_url text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'login required'; end if;
  update public.profiles set age = p_age, photo_url = p_photo_url where id = auth.uid();
  if not found then raise exception 'profile not found'; end if;
end; $$;
grant execute on function public.update_my_profile(integer,text) to authenticated;

-- ---------- Cash out: any points >= 1000, 1000 points = 250 BDT / $2.50, proportional ----------
create table if not exists public.cashout_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  email text not null,
  bkash_number text not null check (bkash_number ~ '^01[3-9][0-9]{8}$'),
  points integer not null default 1000 constraint cashout_requests_points_check check (points >= 1000),
  amount_bdt numeric(12,2) not null default 250 constraint cashout_requests_amount_bdt_check check (amount_bdt = points * 0.25),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles(id)
);
alter table public.cashout_requests enable row level security;

-- One pending cashout per user at a time
create unique index if not exists cashout_one_pending_per_user
  on public.cashout_requests(user_id) where status = 'pending';

-- cashout_requests: owner and admin only; a logged-in user submits own
-- pending request only when their profile really has >= the requested points;
-- approve/reject only through RPCs below (points deducted atomically)
create or replace function public.has_points(p_points integer)
returns boolean language sql security definer set search_path = public stable as $$
  select exists (select 1 from public.profiles
                  where id = auth.uid() and points >= p_points);
$$;
grant execute on function public.has_points(integer) to authenticated;

drop policy if exists cashout_select on public.cashout_requests;
create policy cashout_select on public.cashout_requests for select
  using (user_id = auth.uid() or public.is_admin());
drop policy if exists cashout_insert on public.cashout_requests;
create policy cashout_insert on public.cashout_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending'
              and points >= 1000 and amount_bdt = points * 0.25
              and public.has_points(points));

grant select, insert on public.cashout_requests to authenticated;

-- Approve cashout: admin sends the proportional amount first (1000 points
-- = 250 BDT / $2.50, e.g. 1500 points = 375 BDT / $3.75), then approves
-- here; the requested points are deducted atomically + transaction record.
-- Fails (request stays pending) if the user no longer has those points.
create or replace function public.approve_cashout(p_cashout_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_bkash text; v_points integer; v_amount numeric;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select user_id, bkash_number, points, amount_bdt
    into v_user, v_bkash, v_points, v_amount
    from public.cashout_requests
   where id = p_cashout_id and status = 'pending'
   for update;
  if not found then raise exception 'cashout not pending'; end if;
  update public.profiles set points = points - v_points
   where id = v_user and points >= v_points;
  if not found then raise exception 'user does not have enough points'; end if;
  update public.cashout_requests
     set status = 'approved', decided_at = now(), decided_by = auth.uid()
   where id = p_cashout_id;
  insert into public.point_transactions(user_id, amount, reason)
    values (v_user, -v_points,
            'cashout approved ' || v_points || ' points = ' || v_amount
            || ' BDT value, account ' || coalesce(v_bkash,''));
end; $$;

create or replace function public.reject_cashout(p_cashout_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.cashout_requests
     set status = 'rejected', decided_at = now(), decided_by = auth.uid()
   where id = p_cashout_id and status = 'pending';
  if not found then raise exception 'cashout not pending'; end if;
end; $$;

grant execute on function public.approve_cashout(uuid) to authenticated;
grant execute on function public.reject_cashout(uuid) to authenticated;
notify pgrst, 'reload schema';

-- ---------- Cash out foreign: Binance/PayPal account in bkash_number ----------
-- bkash_number now stores: BD bKash number, or "Binance: <UID>", or "PayPal: <email>".
-- 1000 points = 250 BDT bKash / $2.50 Binance or PayPal, proportional above 1000.
alter table public.cashout_requests drop constraint if exists cashout_requests_bkash_number_check;
alter table public.cashout_requests add constraint cashout_requests_bkash_number_check
  check (bkash_number ~ '^01[3-9][0-9]{8}$'
         or bkash_number ~ '^Binance: [0-9]{5,20}$'
         or bkash_number ~ '^PayPal: [^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$');
notify pgrst, 'reload schema';

-- ---------- Cash out variable amount migration (existing database) ----------
-- Run this block on the LIVE database before/with the app upload that lets
-- users write any points >= 1000 (e.g. 1500 points = 375 BDT / $3.75).
-- Until it runs, the old checks (points = 1000, amount_bdt = 250) reject
-- any request above 1000 points.
alter table public.cashout_requests drop constraint if exists cashout_requests_points_check;
alter table public.cashout_requests drop constraint if exists cashout_requests_amount_bdt_check;
alter table public.cashout_requests alter column amount_bdt type numeric(12,2);
alter table public.cashout_requests add constraint cashout_requests_points_check
  check (points >= 1000);
alter table public.cashout_requests add constraint cashout_requests_amount_bdt_check
  check (amount_bdt = points * 0.25);
create or replace function public.has_points(p_points integer)
returns boolean language sql security definer set search_path = public stable as $$
  select exists (select 1 from public.profiles
                  where id = auth.uid() and points >= p_points);
$$;
grant execute on function public.has_points(integer) to authenticated;

drop policy if exists cashout_insert on public.cashout_requests;
create policy cashout_insert on public.cashout_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending'
              and points >= 1000 and amount_bdt = points * 0.25
              and public.has_points(points));
create or replace function public.approve_cashout(p_cashout_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_bkash text; v_points integer; v_amount numeric;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select user_id, bkash_number, points, amount_bdt
    into v_user, v_bkash, v_points, v_amount
    from public.cashout_requests
   where id = p_cashout_id and status = 'pending'
   for update;
  if not found then raise exception 'cashout not pending'; end if;
  update public.profiles set points = points - v_points
   where id = v_user and points >= v_points;
  if not found then raise exception 'user does not have enough points'; end if;
  update public.cashout_requests
     set status = 'approved', decided_at = now(), decided_by = auth.uid()
   where id = p_cashout_id;
  insert into public.point_transactions(user_id, amount, reason)
    values (v_user, -v_points,
            'cashout approved ' || v_points || ' points = ' || v_amount
            || ' BDT value, account ' || coalesce(v_bkash,''));
end; $$;
grant execute on function public.approve_cashout(uuid) to authenticated;
notify pgrst, 'reload schema';

-- ---------- Recharge custom amount migration (existing database) ----------
-- Run this block on the LIVE database before/with the app upload that lets
-- users recharge any points >= 100 (1000, 5000, 10000 or more;
-- 100 points = 50 BDT / $0.50, proportional: 5000 = 2500 BDT / $25).
-- Until it runs, the old checks (tier/points in 100,500,1000) reject any
-- custom amount. The tier column now stores the custom points amount and
-- points = tier is kept; approve_payment already adds payments.points,
-- so no RPC change is needed.
alter table public.payments drop constraint if exists payments_tier_check;
alter table public.payments drop constraint if exists payments_points_check;
alter table public.payments add constraint payments_tier_check check (tier >= 100);
alter table public.payments add constraint payments_points_check check (points >= 100);
drop policy if exists payments_insert on public.payments;
create policy payments_insert on public.payments for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending' and points = tier
              and points >= 100
              and split_part(image_path,'/',1) = auth.uid()::text);
notify pgrst, 'reload schema';
