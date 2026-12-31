-- ============================================================
-- Support Hub — Referral / Joining system migration
-- Run once in Supabase Dashboard -> SQL Editor (project support-hub).
-- User invites a friend -> friend joins -> user submits joining
-- screenshot + invited person's ID name + Email/ID ->
-- Admin approves -> referrer gets +500 points (atomic RPC).
-- Safe to re-run.
-- ============================================================

create table if not exists public.referrals (
  id uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references public.profiles(id) on delete cascade,
  referrer_name text not null,
  invited_name text not null,
  invited_identifier text not null,
  image_path text not null,
  points integer not null default 500 check (points = 500),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by uuid references public.profiles(id)
);

-- One live referral per invited person (same Email/ID cannot be
-- claimed twice; a rejected referral may be resubmitted)
create unique index if not exists referrals_one_live_per_invited
  on public.referrals (lower(invited_identifier))
  where status in ('pending','approved');

alter table public.referrals enable row level security;

-- referrals: referrer and admin only; a logged-in user submits own
-- pending referral (screenshot in own storage folder, fixed 500 points);
-- approve/reject only through RPCs below (so +500 is atomic)
drop policy if exists referrals_select on public.referrals;
create policy referrals_select on public.referrals for select
  using (referrer_id = auth.uid() or public.is_admin());
drop policy if exists referrals_insert on public.referrals;
create policy referrals_insert on public.referrals for insert to authenticated
  with check (referrer_id = auth.uid() and status = 'pending' and points = 500
              and split_part(image_path,'/',1) = auth.uid()::text);

grant select, insert on public.referrals to authenticated;

-- Approve referral: +500 points to the referrer + transaction record.
-- Double-approve is blocked (only a pending row can be approved).
create or replace function public.approve_referral(p_referral_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_referrer uuid; v_invited text;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.referrals
     set status = 'approved', decided_at = now(), decided_by = auth.uid()
   where id = p_referral_id and status = 'pending'
   returning referrer_id, invited_name into v_referrer, v_invited;
  if not found then raise exception 'referral not pending'; end if;
  update public.profiles set points = points + 500 where id = v_referrer;
  if not found then raise exception 'referrer not found'; end if;
  insert into public.point_transactions(user_id, amount, reason)
    values (v_referrer, 500, 'referral approved - invited ' || coalesce(v_invited,''));
end; $$;

create or replace function public.reject_referral(p_referral_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.referrals
     set status = 'rejected', decided_at = now(), decided_by = auth.uid()
   where id = p_referral_id and status = 'pending';
  if not found then raise exception 'referral not pending'; end if;
end; $$;

grant execute on function public.approve_referral(uuid) to authenticated;
grant execute on function public.reject_referral(uuid) to authenticated;

-- ---------- Referral screenshot storage bucket (private) ----------
-- Files live at: referrals/<user-id>/ref-<timestamp>.jpg
insert into storage.buckets (id, name, public)
values ('referrals', 'referrals', false)
on conflict (id) do nothing;

drop policy if exists referrals_upload_own on storage.objects;
create policy referrals_upload_own on storage.objects for insert to authenticated
  with check (bucket_id = 'referrals' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists referrals_read_own_or_admin on storage.objects;
create policy referrals_read_own_or_admin on storage.objects for select to authenticated
  using (bucket_id = 'referrals'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

drop policy if exists referrals_delete_own_or_admin on storage.objects;
create policy referrals_delete_own_or_admin on storage.objects for delete to authenticated
  using (bucket_id = 'referrals'
         and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

notify pgrst, 'reload schema';

-- Verify:
-- select count(*) as referrals_total from public.referrals;
-- select proname from pg_proc where proname in ('approve_referral','reject_referral');
