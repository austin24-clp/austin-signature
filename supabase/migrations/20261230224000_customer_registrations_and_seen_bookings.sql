-- Owner review of new customer registrations and owner tracking of seen bookings.
set local lock_timeout='5s';

lock table public.profiles in share row exclusive mode;

create table public.customer_registrations (
 profile_id uuid primary key references public.profiles(id) on delete cascade,
 status text not null default 'pending' check(status in ('pending','approved','declined')),
 created_at timestamptz not null default now(),
 reviewed_at timestamptz,
 reviewed_by uuid references public.profiles(id) on delete set null,
 existing_account boolean not null default false
);
alter table public.customer_registrations enable row level security;
revoke all on public.customer_registrations from public,anon,authenticated;
create index customer_registrations_status_idx on public.customer_registrations(status,created_at);
create index customer_registrations_reviewed_by_idx on public.customer_registrations(reviewed_by);

-- Preserve access for every account that existed before this change.
insert into public.customer_registrations(profile_id,status,created_at,existing_account)
select id,'approved',coalesce(created_at,now()),true from public.profiles;

create function public.record_customer_registration() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 insert into public.customer_registrations(profile_id,status)
 values(new.id,case when new.role='admin' then 'approved' else 'pending' end);
 return new;
end $$;
create trigger record_customer_registration after insert on public.profiles
for each row execute function public.record_customer_registration();

alter table public.bookings add column owner_seen_at timestamptz;

create function public.guard_customer_registration() returns trigger
language plpgsql security definer set search_path='' as $$
declare v_role text; v_status text;
begin
 select role into v_role from public.profiles where id=new.customer_id;
 if v_role='admin' then return new; end if;
 select status into v_status from public.customer_registrations where profile_id=new.customer_id for share;
 if v_status is distinct from 'approved' then
   if v_status='declined' then
     raise exception 'Your customer registration was declined. Contact Austin Signature for more information.';
   end if;
   raise exception 'Your customer account is waiting for approval by Austin Signature. You can book once it is approved.';
 end if;
 return new;
end $$;
create trigger guard_customer_registration before insert on public.bookings
for each row execute function public.guard_customer_registration();

create function public.mark_booking_seen_on_owner_update() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if new.owner_seen_at is null and public.is_admin() then
   new.owner_seen_at:=now();
 end if;
 return new;
end $$;
create trigger mark_booking_seen_on_owner_update before update on public.bookings
for each row execute function public.mark_booking_seen_on_owner_update();

create function public.approve_customer_with_barber() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if new.status='approved' and old.status is distinct from new.status and new.profile_id is not null then
   update public.customer_registrations
   set status='approved',reviewed_at=now(),reviewed_by=auth.uid()
   where profile_id=new.profile_id and status='pending';
 end if;
 return new;
end $$;
create trigger approve_customer_with_barber after update of status on public.barbers
for each row execute function public.approve_customer_with_barber();

create function public.my_customer_registration() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare v jsonb;
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 select jsonb_build_object('status',case when p.role='admin' then 'approved' else coalesce(r.status,'pending') end)
 into v
 from public.profiles p left join public.customer_registrations r on r.profile_id=p.id
 where p.id=auth.uid();
 return coalesce(v,jsonb_build_object('status','pending'));
end $$;

create function public.admin_registrations() returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage registrations.' using errcode='42501';
 end if;
 return jsonb_build_object(
 'registrations',(select coalesce(jsonb_agg(jsonb_build_object(
    'id',p.id,'name',p.full_name,'phone',p.phone,'email',u.email,
    'created_at',r.created_at,'status',r.status,'reviewed_at',r.reviewed_at,
    'existing_account',r.existing_account,'barber_status',b.status,
    'booking_count',(select count(*) from public.bookings bk where bk.customer_id=p.id)
 ) order by case r.status when 'pending' then 0 when 'approved' then 1 else 2 end,r.created_at desc),'[]'::jsonb)
 from public.customer_registrations r
 join public.profiles p on p.id=r.profile_id
 left join auth.users u on u.id=p.id
 left join public.barbers b on b.profile_id=p.id
 where p.role<>'admin'),
 'unseen_bookings',(select count(*) from public.bookings where owner_seen_at is null)
 );
end $$;

create function public.admin_review_customer(p_profile_id uuid,p_status text,p_expected_status text) returns void
language plpgsql security definer set search_path='' as $$
declare v_status text;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage registrations.' using errcode='42501';
 end if;
 if p_status is null or p_status not in ('approved','declined') then raise exception 'Choose approve or decline.'; end if;
 if exists(select 1 from public.profiles where id=p_profile_id and role='admin') then
   raise exception 'The owner account does not need registration approval.';
 end if;
 select status into v_status from public.customer_registrations where profile_id=p_profile_id for update;
 if not found then raise exception 'Registration not found.'; end if;
 if v_status is distinct from p_expected_status then raise exception 'This registration changed. Refresh the page and try again.'; end if;
 update public.customer_registrations
 set status=p_status,reviewed_at=now(),reviewed_by=auth.uid(),existing_account=false
 where profile_id=p_profile_id;
end $$;

create function public.admin_mark_bookings_seen(p_booking_ids uuid[]) returns void
language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage bookings.' using errcode='42501';
 end if;
 if p_booking_ids is null or cardinality(p_booking_ids)>1000 then raise exception 'Choose the bookings to mark as seen.'; end if;
 update public.bookings set owner_seen_at=now()
 where id=any(p_booking_ids) and owner_seen_at is null;
end $$;

revoke all on function public.record_customer_registration() from public,anon,authenticated;
revoke all on function public.guard_customer_registration() from public,anon,authenticated;
revoke all on function public.mark_booking_seen_on_owner_update() from public,anon,authenticated;
revoke all on function public.approve_customer_with_barber() from public,anon,authenticated;
revoke all on function public.my_customer_registration() from public,anon,authenticated;
revoke all on function public.admin_registrations() from public,anon,authenticated;
revoke all on function public.admin_review_customer(uuid,text,text) from public,anon,authenticated;
revoke all on function public.admin_mark_bookings_seen(uuid[]) from public,anon,authenticated;

grant execute on function public.my_customer_registration() to authenticated;
grant execute on function public.admin_registrations() to authenticated;
grant execute on function public.admin_review_customer(uuid,text,text) to authenticated;
grant execute on function public.admin_mark_bookings_seen(uuid[]) to authenticated;

CREATE OR REPLACE FUNCTION public.admin_dashboard(p_filter text DEFAULT 'all'::text, p_offset integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_bookings jsonb; v_count integer;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can use this page.' using errcode='42501';
 end if;
 if p_filter is null or p_filter not in ('all','pending','confirmed','completed','closed','unpaid','unseen') then
   raise exception 'Unknown booking filter.';
 end if;

 select count(*) into v_count from public.bookings b
 where p_filter='all' or b.status=p_filter
 or (p_filter='closed' and b.status in ('rejected','cancelled')) or (p_filter='unseen' and b.owner_seen_at is null)
 or (p_filter='unpaid' and b.payment_status='unpaid' and b.status in ('confirmed','completed'));

 select coalesce(jsonb_agg(x.data order by x.priority,x.created_at desc),'[]'::jsonb) into v_bookings
 from (
  select case when b.status='pending' then 0 when b.status='confirmed' then 1 else 2 end priority,
   b.created_at,
   to_jsonb(b) || jsonb_build_object(
     'customer_name',p.full_name,'customer_phone',p.phone,
     'barber_name',br.display_name,'barber_status',br.status,
     'services',(select coalesce(jsonb_agg(jsonb_build_object('name',s.name,'price_ngn',i.price_ngn) order by s.sort_order),'[]'::jsonb)
       from public.booking_items i join public.services s on s.id=i.service_id where i.booking_id=b.id)
   ) data
  from public.bookings b
  join public.profiles p on p.id=b.customer_id
  left join public.barbers br on br.id=b.barber_id
  where p_filter='all' or b.status=p_filter
   or (p_filter='closed' and b.status in ('rejected','cancelled')) or (p_filter='unseen' and b.owner_seen_at is null)
   or (p_filter='unpaid' and b.payment_status='unpaid' and b.status in ('confirmed','completed'))
  order by priority,b.created_at desc
  limit 30 offset greatest(coalesce(p_offset,0),0)
 ) x;

 return jsonb_build_object(
  'bookings',v_bookings,'booking_count',v_count,
  'counts',jsonb_build_object(
    'pending',(select count(*) from public.bookings where status='pending'),
    'confirmed',(select count(*) from public.bookings where status='confirmed'),
    'applications',(select count(*) from public.barbers where status='pending')
  ),
  'barbers',(select coalesce(jsonb_agg(jsonb_build_object(
     'id',br.id,'name',br.display_name,'area',br.city,'bio',br.bio,'status',br.status,
     'phone',coalesce(c.phone,p.phone),'created_at',br.created_at
   ) order by case br.status when 'pending' then 0 when 'approved' then 1 else 2 end,br.display_name),'[]'::jsonb)
   from public.barbers br left join public.barber_contacts c on c.barber_id=br.id
   left join public.profiles p on p.id=br.profile_id)
 );
end $function$
;

notify pgrst,'reload schema';
