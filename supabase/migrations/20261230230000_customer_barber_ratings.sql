-- Additive customer ratings for completed bookings.
set local lock_timeout = '5s';

create table public.barber_ratings (
 booking_id uuid primary key references public.bookings(id) on delete cascade,
 customer_id uuid not null references public.profiles(id) on delete cascade,
 barber_id uuid not null references public.barbers(id) on delete cascade,
 rating text not null check (rating in ('good','bad')),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
alter table public.barber_ratings enable row level security;
revoke all on public.barber_ratings from public, anon, authenticated;
grant select on public.barber_ratings to authenticated;
create index barber_ratings_customer_id_idx on public.barber_ratings(customer_id);
create index barber_ratings_barber_id_idx on public.barber_ratings(barber_id);

create policy "customer sees own ratings or owner sees all"
on public.barber_ratings for select to authenticated
using (customer_id = (select auth.uid()) or (select public.is_admin()));

-- The customer and barber are taken from the booking, never chosen by the caller.
create function public.rate_completed_booking(
 p_booking_id uuid, p_barber_id uuid, p_rating text
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
 v_uid uuid := auth.uid();
 b public.bookings;
 v_role text;
 v_status text;
 v_barber_profile uuid;
 v_result public.barber_ratings;
begin
 if v_uid is null then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 if p_rating is null or p_rating not in ('good','bad') then
   raise exception 'Choose Good or Bad.';
 end if;

 select role into v_role from public.profiles where id=v_uid;
 if v_role is null then
   raise exception 'Your account cannot submit a rating.' using errcode='42501';
 end if;
 if v_role <> 'admin' then
   select status into v_status from public.customer_registrations
   where profile_id=v_uid for share;
   if v_status is distinct from 'approved' then
     raise exception 'Your customer account must be approved before you can rate a barber.' using errcode='42501';
   end if;
 end if;

 select * into b from public.bookings
 where id=p_booking_id and customer_id=v_uid
 for update;
 if not found then
   raise exception 'You can only rate your own completed bookings.' using errcode='42501';
 end if;
 if b.status is distinct from 'completed' or b.barber_id is null then
   raise exception 'You can rate a barber only after a completed booking with an assigned barber.';
 end if;
 if p_barber_id is distinct from b.barber_id then
   raise exception 'The barber for this booking has changed. Refresh your bookings and try again.';
 end if;

 select profile_id into v_barber_profile from public.barbers where id=b.barber_id;
 if v_barber_profile=v_uid then
   raise exception 'You cannot rate yourself.' using errcode='42501';
 end if;

 insert into public.barber_ratings as r (booking_id,customer_id,barber_id,rating)
 values (b.id,v_uid,b.barber_id,p_rating)
 on conflict (booking_id) do update
 set rating=excluded.rating, updated_at=now()
 where r.customer_id=v_uid and r.barber_id=excluded.barber_id
 returning * into v_result;

 if v_result.booking_id is null then
   raise exception 'This rating cannot be changed. Refresh your bookings and try again.';
 end if;
 return jsonb_build_object('booking_id',v_result.booking_id,'barber_id',v_result.barber_id,'rating',v_result.rating);
end $$;

-- Private details of the signed-in customer's own ratings.
create function public.my_barber_ratings() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := auth.uid();
begin
 if v_uid is null then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 return jsonb_build_object(
   'approved',exists(
     select 1 from public.profiles p
     left join public.customer_registrations c on c.profile_id=p.id
     where p.id=v_uid and (p.role='admin' or c.status='approved')
   ),
   'ratings',coalesce((
     select jsonb_agg(jsonb_build_object(
       'booking_id',r.booking_id,'barber_id',r.barber_id,'rating',r.rating
     ))
     from public.barber_ratings r
     join public.bookings b on b.id=r.booking_id
     where r.customer_id=v_uid and b.customer_id=v_uid
       and b.status='completed' and b.barber_id=r.barber_id
   ),'[]'::jsonb)
 );
end $$;

-- Only totals are shared; customer identities and bookings are not returned.
create function public.barber_rating_summary() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := auth.uid();
begin
 if v_uid is null then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 if not exists (
   select 1 from public.profiles p
   left join public.customer_registrations c on c.profile_id=p.id
   where p.id=v_uid and (p.role='admin' or c.status='approved')
 ) then
   return '[]'::jsonb;
 end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object(
     'barber_id',x.id,
     'good',x.good,
     'bad',x.bad
   ))
   from (
     select br.id,
       count(r.booking_id) filter (where r.rating='good') as good,
       count(r.booking_id) filter (where r.rating='bad') as bad
     from public.barbers br
     left join (
       select r0.* from public.barber_ratings r0
       join public.bookings b on b.id=r0.booking_id
       where b.status='completed' and b.barber_id=r0.barber_id
         and b.customer_id=r0.customer_id
     ) r on r.barber_id=br.id
     where br.status='approved'
       and (not public.viewer_is_barber_only() or br.profile_id=v_uid)
     group by br.id
   ) x
 ),'[]'::jsonb);
end $$;

create or replace function public.my_bookings() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 return (
   select coalesce(jsonb_agg(x.data order by x.starts_at desc),'[]'::jsonb)
   from (
     select b.starts_at,jsonb_build_object(
       'id',b.id,'starts_at',b.starts_at,'status',b.status,'location_type',b.location_type,
       'services_total_ngn',b.services_total_ngn,'home_fee_ngn',b.home_fee_ngn,
       'transport_fee_ngn',b.transport_fee_ngn,'transport_confirmed',b.transport_confirmed,
       'payment_status',b.payment_status,'customer_area',b.customer_area,
       'barber_id',b.barber_id,'barber_name',br.display_name
     ) as data
     from public.bookings b left join public.barbers br on br.id=b.barber_id
     where b.customer_id=auth.uid()
     order by b.starts_at desc limit 50
   ) x
 );
end $$;

revoke all on function public.rate_completed_booking(uuid,uuid,text) from public,anon,authenticated;
revoke all on function public.my_barber_ratings() from public,anon,authenticated;
revoke all on function public.barber_rating_summary() from public,anon,authenticated;
grant execute on function public.rate_completed_booking(uuid,uuid,text) to authenticated;
grant execute on function public.my_barber_ratings() to authenticated;
grant execute on function public.barber_rating_summary() to authenticated;

-- Barbers use their own dashboard and do not need the other barbers' directory.
create function public.viewer_is_barber_only() returns boolean
language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and exists(
   select 1 from public.profiles p
   where p.id=auth.uid() and p.role<>'admin'
   and (p.role='barber' or exists(
     select 1 from public.barbers b where b.profile_id=p.id
   ))
 );
$$;
revoke all on function public.viewer_is_barber_only() from public,anon,authenticated;
grant execute on function public.viewer_is_barber_only() to anon,authenticated;

alter policy "anyone sees approved barbers" on public.barbers
using (
 status='approved'
 and (
   not (select public.viewer_is_barber_only())
   or profile_id=(select auth.uid())
 )
);

notify pgrst,'reload schema';
