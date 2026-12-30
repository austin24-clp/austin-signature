-- Additive changes for owner management, barber applications and home-service areas.
set local lock_timeout = '5s';

alter table public.barbers add column if not exists bio text;
alter table public.bookings add column if not exists customer_area text;
alter table public.bookings add column if not exists transport_confirmed_at timestamptz;
alter table public.bookings add column if not exists transport_confirmation_method text;

create table public.barber_contacts (
  barber_id uuid primary key references public.barbers(id) on delete cascade,
  phone text not null,
  updated_at timestamptz not null default now()
);
alter table public.barber_contacts enable row level security;
revoke all on public.barber_contacts from public, anon, authenticated;

create unique index barbers_one_profile_per_account on public.barbers(profile_id) where profile_id is not null;
create index bookings_customer_id_idx on public.bookings(customer_id);
create index booking_items_booking_id_idx on public.booking_items(booking_id);

-- Users can edit their own name and phone, but cannot grant themselves a role.
create function public.protect_profile_role() returns trigger
language plpgsql security invoker set search_path = '' as $$
begin
  if current_user in ('authenticated','anon')
     and (new.role is distinct from old.role or new.id is distinct from old.id)
     and not coalesce(public.is_admin(), false) then
    raise exception 'You cannot change account permissions.' using errcode = '42501';
  end if;
  return new;
end $$;
create trigger protect_profile_role before update on public.profiles
for each row execute function public.protect_profile_role();

create function public.guard_booking_approval() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_status text;
begin
  if new.status in ('pending','confirmed') and new.barber_id is not null then
    if tg_op = 'INSERT' then
      select status into v_status from public.barbers where id = new.barber_id for share;
      if v_status is distinct from 'approved' then raise exception 'That barber is not available.'; end if;
    elsif new.barber_id is distinct from old.barber_id
       or (new.status = 'confirmed' and old.status is distinct from new.status) then
      select status into v_status from public.barbers where id = new.barber_id for share;
      if v_status is distinct from 'approved' then raise exception 'That barber is not available. Assign another approved barber.'; end if;
    end if;
  end if;
  if new.location_type = 'home' and new.status = 'confirmed' then
    if new.transport_fee_ngn is null or new.transport_confirmed is not true then
      raise exception 'Confirm the transport charge with the customer before accepting this home booking.';
    end if;
  end if;
  return new;
end $$;
create trigger guard_booking_approval before insert or update on public.bookings
for each row execute function public.guard_booking_approval();

create function public.my_barber_application() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := auth.uid(); v_result jsonb;
begin
  if v_uid is null then raise exception 'Please log in first.' using errcode='42501'; end if;
  select jsonb_build_object(
    'exists', b.id is not null,
    'id', b.id,
    'status', b.status,
    'name', coalesce(b.display_name,p.full_name),
    'phone', coalesce(c.phone,p.phone,''),
    'area', b.city,
    'bio', coalesce(b.bio,''),
    'role', p.role
  ) into v_result
  from public.profiles p
  left join public.barbers b on b.profile_id=p.id
  left join public.barber_contacts c on c.barber_id=b.id
  where p.id=v_uid;
  return v_result;
end $$;

create function public.apply_as_barber(p_name text,p_phone text,p_area text,p_bio text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
 v_uid uuid := auth.uid();
 v_barber public.barbers;
 v_name text := regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g');
 v_phone text := trim(coalesce(p_phone,''));
 v_area text := regexp_replace(trim(coalesce(p_area,'')), '\s+', ' ', 'g');
 v_bio text := trim(coalesce(p_bio,''));
 v_id uuid;
begin
 if v_uid is null or coalesce(coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb ->> 'is_anonymous','false') = 'true' then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 perform 1 from public.profiles where id=v_uid for update;
 if not found then raise exception 'Your account profile could not be found.'; end if;
 if length(v_name)<2 or length(v_name)>80 then raise exception 'Enter your name (2 to 80 characters).'; end if;
 if v_phone !~ '^[+0-9 ()-]+$' or length(regexp_replace(v_phone,'[^0-9]','','g')) not between 7 and 15 or length(v_phone)>25 then
   raise exception 'Enter a valid phone number.';
 end if;
 if length(v_area)<2 or length(v_area)>80 then raise exception 'Enter your area or city (2 to 80 characters).'; end if;
 if length(v_bio)>500 then raise exception 'Keep your bio to 500 characters or fewer.'; end if;

 select * into v_barber from public.barbers where profile_id=v_uid for update;
 if found then
   if v_barber.status <> 'pending' then
     raise exception 'Your application has already been reviewed. Contact Austin Signature to change your profile.';
   end if;
   update public.barbers set display_name=v_name,city=v_area,bio=v_bio where id=v_barber.id;
   v_id:=v_barber.id;
 else
   insert into public.barbers(profile_id,display_name,city,bio,status,is_independent)
   values(v_uid,v_name,v_area,v_bio,'pending',false) returning id into v_id;
 end if;
 insert into public.barber_contacts(barber_id,phone) values(v_id,v_phone)
 on conflict(barber_id) do update set phone=excluded.phone,updated_at=now();
 return v_id;
end $$;

create function public.create_booking_with_area(
 p_service_ids uuid[],p_barber_id uuid,p_location_type text,p_address text,
 p_starts_at timestamptz,p_payment_method text,p_notes text,p_area text
) returns uuid
language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_area text := nullif(regexp_replace(trim(coalesce(p_area,'')), '\s+', ' ', 'g'),'');
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 if p_location_type is null or p_location_type not in ('shop','home') then raise exception 'Choose shop or home service.'; end if;
 if p_location_type='home' and (v_area is null or length(v_area)<2 or length(v_area)>80) then
   raise exception 'Enter your area or city for home service.';
 end if;
 if p_starts_at is null then raise exception 'Choose a date and time.'; end if;
 if p_payment_method is null or p_payment_method <> 'after_service' then raise exception 'Only pay-after-service is available right now.'; end if;
 v_id := public.create_booking(p_service_ids,p_barber_id,p_location_type,
   case when p_location_type='home' then p_address else null end,
   p_starts_at,p_payment_method,p_notes);
 update public.bookings set customer_area=case when p_location_type='home' then v_area else null end where id=v_id;
 return v_id;
end $$;

create function public.my_bookings() returns jsonb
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
       'barber_name',br.display_name
     ) as data
     from public.bookings b left join public.barbers br on br.id=b.barber_id
     where b.customer_id=auth.uid()
     order by b.starts_at desc limit 50
   ) x
 );
end $$;

create function public.accept_booking_transport(p_booking_id uuid,p_transport_fee integer) returns void
language plpgsql security definer set search_path = '' as $$
declare b public.bookings;
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 select * into b from public.bookings where id=p_booking_id and customer_id=auth.uid() for update;
 if not found then raise exception 'Booking not found.' using errcode='42501'; end if;
 if b.location_type<>'home' or b.status<>'pending' then raise exception 'This booking is not waiting for transport confirmation.'; end if;
 if b.transport_fee_ngn is null or p_transport_fee is distinct from b.transport_fee_ngn then
   raise exception 'The transport charge has changed. Refresh and check the new amount.';
 end if;
 update public.bookings set transport_confirmed=true,transport_confirmed_at=now(),transport_confirmation_method='customer' where id=b.id;
end $$;

create function public.my_barber_bookings() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 return (
  select coalesce(jsonb_agg(x.data order by x.starts_at),'[]'::jsonb)
  from (
   select b.starts_at,jsonb_build_object(
    'id',b.id,'starts_at',b.starts_at,'status',b.status,'location_type',b.location_type,
    'address',b.address,'customer_area',b.customer_area,'customer_name',p.full_name,'customer_phone',p.phone,
    'notes',b.notes,'payment_status',b.payment_status,
    'total_ngn',b.services_total_ngn+b.home_fee_ngn+coalesce(b.transport_fee_ngn,0),
    'services',(select coalesce(string_agg(s.name,', ' order by s.sort_order),'') from public.booking_items i join public.services s on s.id=i.service_id where i.booking_id=b.id)
   ) data
   from public.bookings b
   join public.barbers br on br.id=b.barber_id
   join public.profiles p on p.id=b.customer_id
   where br.profile_id=auth.uid() and br.status='approved' and b.status='confirmed'
   order by b.starts_at limit 100
  ) x
 );
end $$;

create function public.admin_dashboard(p_filter text default 'all',p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_bookings jsonb; v_count integer;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can use this page.' using errcode='42501';
 end if;
 if p_filter is null or p_filter not in ('all','pending','confirmed','completed','closed','unpaid') then
   raise exception 'Unknown booking filter.';
 end if;

 select count(*) into v_count from public.bookings b
 where p_filter='all' or b.status=p_filter
 or (p_filter='closed' and b.status in ('rejected','cancelled'))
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
   or (p_filter='closed' and b.status in ('rejected','cancelled'))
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
end $$;

create function public.admin_booking_action(
 p_booking_id uuid,p_action text,p_barber_id uuid default null,
 p_transport_fee integer default null,p_transport_agreed boolean default false,
 p_expected jsonb default null
) returns void
language plpgsql security definer set search_path = '' as $$
declare b public.bookings;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage bookings.' using errcode='42501';
 end if;
 select * into b from public.bookings where id=p_booking_id for update;
 if not found then raise exception 'Booking not found.'; end if;

 if p_expected is not null and (
   p_expected->>'status' is distinct from b.status
   or p_expected->>'barber_id' is distinct from b.barber_id::text
   or (p_expected->>'transport_fee_ngn')::integer is distinct from b.transport_fee_ngn
   or (p_expected->>'transport_confirmed')::boolean is distinct from b.transport_confirmed
   or p_expected->>'payment_status' is distinct from b.payment_status
 ) then
   raise exception 'This booking changed. Refresh the page and try again.';
 end if;

 if p_action='assign' then
   if b.status not in ('pending','confirmed') then raise exception 'Only pending or confirmed bookings can be reassigned.'; end if;
   if b.status='confirmed' and p_barber_id is null then raise exception 'Choose an approved barber for this confirmed booking.'; end if;
   if p_barber_id is not null and not exists(select 1 from public.barbers where id=p_barber_id and status='approved') then
     raise exception 'Choose an approved barber.';
   end if;
   update public.bookings set barber_id=p_barber_id where id=b.id;

 elsif p_action='transport' then
   if b.location_type<>'home' then raise exception 'Transport charges apply only to home service.'; end if;
   if b.status<>'pending' then raise exception 'Transport can only be changed while the booking is pending.'; end if;
   if p_transport_fee is null or p_transport_fee<0 or p_transport_fee>10000000 then
     raise exception 'Enter a whole transport amount in naira. Enter 0 if there is no extra transport charge.';
   end if;
   update public.bookings set
     transport_fee_ngn=p_transport_fee,
     transport_confirmed=coalesce(p_transport_agreed,false)
       or (b.transport_confirmed and b.transport_fee_ngn is not distinct from p_transport_fee),
     transport_confirmed_at=case
       when b.transport_confirmed and b.transport_fee_ngn is not distinct from p_transport_fee then b.transport_confirmed_at
       when coalesce(p_transport_agreed,false) then now() else null end,
     transport_confirmation_method=case
       when b.transport_confirmed and b.transport_fee_ngn is not distinct from p_transport_fee then b.transport_confirmation_method
       when coalesce(p_transport_agreed,false) then 'owner' else null end
   where id=b.id;

 elsif p_action='confirm' then
   if b.status<>'pending' then raise exception 'Only pending bookings can be confirmed.'; end if;
   if b.location_type='home' and (b.transport_fee_ngn is null or b.transport_confirmed is not true) then
     raise exception 'Confirm the transport charge with the customer before accepting this home booking.';
   end if;
   update public.bookings set status='confirmed' where id=b.id;

 elsif p_action='reject' then
   if b.status<>'pending' then raise exception 'Only pending bookings can be rejected.'; end if;
   update public.bookings set status='rejected' where id=b.id;

 elsif p_action='complete' then
   if b.status<>'confirmed' then raise exception 'Confirm the booking before marking it completed.'; end if;
   update public.bookings set status='completed' where id=b.id;

 elsif p_action='paid' then
   if b.status not in ('confirmed','completed') then raise exception 'Only confirmed or completed bookings can be marked paid.'; end if;
   if b.payment_status='refunded' then raise exception 'This booking was refunded.'; end if;
   update public.bookings set payment_status='paid' where id=b.id;

 else
   raise exception 'Unknown booking action.';
 end if;
end $$;

create function public.admin_set_barber_status(p_barber_id uuid,p_status text) returns void
language plpgsql security definer set search_path = '' as $$
declare v_profile uuid;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage barbers.' using errcode='42501';
 end if;
 if p_status is null or p_status not in ('approved','suspended') then raise exception 'Choose approve or suspend.'; end if;
 select profile_id into v_profile from public.barbers where id=p_barber_id;
 if not found then raise exception 'Barber not found.'; end if;
 if v_profile is not null then perform 1 from public.profiles where id=v_profile for update; end if;
 perform 1 from public.barbers where id=p_barber_id for update;
 update public.barbers set status=p_status where id=p_barber_id;
 if v_profile is not null then
   if p_status='approved' then
     update public.profiles set role='barber' where id=v_profile and role='customer';
   else
     update public.profiles set role='customer' where id=v_profile and role='barber';
   end if;
 end if;
end $$;

revoke all on function public.protect_profile_role() from public,anon,authenticated;
revoke all on function public.guard_booking_approval() from public,anon,authenticated;

revoke all on function public.my_barber_application() from public,anon,authenticated;
revoke all on function public.apply_as_barber(text,text,text,text) from public,anon,authenticated;
revoke all on function public.create_booking_with_area(uuid[],uuid,text,text,timestamptz,text,text,text) from public,anon,authenticated;
revoke all on function public.my_bookings() from public,anon,authenticated;
revoke all on function public.accept_booking_transport(uuid,integer) from public,anon,authenticated;
revoke all on function public.my_barber_bookings() from public,anon,authenticated;
revoke all on function public.admin_dashboard(text,integer) from public,anon,authenticated;
revoke all on function public.admin_booking_action(uuid,text,uuid,integer,boolean,jsonb) from public,anon,authenticated;
revoke all on function public.admin_set_barber_status(uuid,text) from public,anon,authenticated;

grant execute on function public.my_barber_application() to authenticated;
grant execute on function public.apply_as_barber(text,text,text,text) to authenticated;
grant execute on function public.create_booking_with_area(uuid[],uuid,text,text,timestamptz,text,text,text) to authenticated;
grant execute on function public.my_bookings() to authenticated;
grant execute on function public.accept_booking_transport(uuid,integer) to authenticated;
grant execute on function public.my_barber_bookings() to authenticated;
grant execute on function public.admin_dashboard(text,integer) to authenticated;
grant execute on function public.admin_booking_action(uuid,text,uuid,integer,boolean,jsonb) to authenticated;
grant execute on function public.admin_set_barber_status(uuid,text) to authenticated;

notify pgrst, 'reload schema';
