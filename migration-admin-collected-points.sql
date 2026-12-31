-- Campaign points deducted from users are collected in Admin Panel total.
-- Rejected campaigns are refunded, so excluded.
create or replace function public.admin_collected_points()
returns bigint language sql stable security definer set search_path=public as $$
 select coalesce(sum(points_spent),0)::bigint
 from public.campaigns
 where status in ('pending','approved');
$$;
revoke all on function public.admin_collected_points() from public, anon;
grant execute on function public.admin_collected_points() to authenticated;
notify pgrst, 'reload schema';
select public.admin_collected_points() as admin_collected_points;
