-- Additive barber dashboard: private contact details, photos, location and notifications.
set local lock_timeout='5s';

alter table public.barber_contacts
 add column whatsapp text,
 add column photo_path text,
 add column photo_updated_at timestamptz,
 add column latitude double precision,
 add column longitude double precision,
 add column location_accuracy double precision,
 add column location_saved_at timestamptz;
alter table public.barber_contacts
 add constraint barber_contacts_coordinates_check check (
   (latitude is null and longitude is null) or
   (latitude is not null and longitude is not null and latitude between -90 and 90 and longitude between -180 and 180)
 );

create table public.barber_notifications(
 id uuid primary key default gen_random_uuid(),
 barber_id uuid not null references public.barbers(id) on delete cascade,
 booking_id uuid not null references public.bookings(id) on delete cascade,
 kind text not null check(kind in ('assigned','confirmed','unassigned','cancelled','rejected')),
 created_at timestamptz not null default now(),
 read_at timestamptz
);
create index barber_notifications_barber_idx on public.barber_notifications(barber_id,created_at desc);
create index barber_notifications_booking_idx on public.barber_notifications(booking_id);
alter table public.barber_notifications enable row level security;
revoke all on public.barber_notifications from public,anon,authenticated;

create function public.notify_barber_of_booking() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if tg_op='INSERT' then
   if new.barber_id is not null and new.status in ('pending','confirmed') then
     insert into public.barber_notifications(barber_id,booking_id,kind)
     values(new.barber_id,new.id,case when new.status='confirmed' then 'confirmed' else 'assigned' end);
   end if;
   return new;
 end if;

 if new.barber_id is distinct from old.barber_id then
   if old.barber_id is not null then
     insert into public.barber_notifications(barber_id,booking_id,kind) values(old.barber_id,new.id,'unassigned');
   end if;
   if new.barber_id is not null and new.status in ('pending','confirmed') then
     insert into public.barber_notifications(barber_id,booking_id,kind)
     values(new.barber_id,new.id,case when new.status='confirmed' then 'confirmed' else 'assigned' end);
   end if;
 elsif new.barber_id is not null and new.status is distinct from old.status then
   if new.status in ('confirmed','cancelled','rejected') then
     insert into public.barber_notifications(barber_id,booking_id,kind) values(new.barber_id,new.id,new.status);
   end if;
 end if;
 return new;
end $$;
revoke all on function public.notify_barber_of_booking() from public,anon,authenticated;
create trigger notify_barber_of_booking after insert or update on public.bookings
for each row execute function public.notify_barber_of_booking();

insert into public.barber_notifications(barber_id,booking_id,kind)
select barber_id,id,case when status='confirmed' then 'confirmed' else 'assigned' end
from public.bookings where barber_id is not null and status in ('pending','confirmed');

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('barber-photos','barber-photos',false,2097152,array['image/jpeg','image/png','image/webp']);

create function public.can_read_barber_photo(p_name text) returns boolean
language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and exists(
   select 1 from public.barbers b
   where b.profile_id is not null and p_name=b.profile_id::text||'/profile.jpg'
   and (
     b.profile_id=auth.uid()
     or public.is_admin()
     or (
       b.status='approved'
       and not public.viewer_is_barber_only()
       and exists(select 1 from public.barber_contacts c where c.barber_id=b.id and c.photo_path=p_name)
       and exists(
         select 1 from public.profiles p join public.customer_registrations r on r.profile_id=p.id
         where p.id=auth.uid() and r.status='approved'
       )
     )
   )
 );
$$;
create function public.can_write_barber_photo(p_name text) returns boolean
language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and p_name=auth.uid()::text||'/profile.jpg'
 and exists(select 1 from public.barbers b where b.profile_id=auth.uid() and b.status in ('pending','approved'));
$$;
revoke all on function public.can_read_barber_photo(text) from public,anon,authenticated;
revoke all on function public.can_write_barber_photo(text) from public,anon,authenticated;
grant execute on function public.can_read_barber_photo(text) to authenticated;
grant execute on function public.can_write_barber_photo(text) to authenticated;

create policy "read permitted barber photos" on storage.objects for select to authenticated
using(bucket_id='barber-photos' and public.can_read_barber_photo(name));
create policy "barber uploads own photo" on storage.objects for insert to authenticated
with check(bucket_id='barber-photos' and public.can_write_barber_photo(name));
create policy "barber updates own photo" on storage.objects for update to authenticated
using(bucket_id='barber-photos' and public.can_write_barber_photo(name))
with check(bucket_id='barber-photos' and public.can_write_barber_photo(name));
create policy "barber removes own photo" on storage.objects for delete to authenticated
using(bucket_id='barber-photos' and public.can_write_barber_photo(name));

-- Preserve the existing application flow and save WhatsApp in the same transaction.
create function public.save_barber_profile(
 p_name text,p_phone text,p_whatsapp text,p_area text,p_bio text
) returns uuid
language plpgsql security definer set search_path='' as $$
declare
 v_uid uuid:=auth.uid(); b public.barbers; v_id uuid;
 v_name text:=regexp_replace(trim(coalesce(p_name,'')),'\s+',' ','g');
 v_phone text:=trim(coalesce(p_phone,''));
 v_wa text:=trim(coalesce(p_whatsapp,''));
 v_area text:=regexp_replace(trim(coalesce(p_area,'')),'\s+',' ','g');
 v_bio text:=trim(coalesce(p_bio,''));
begin
 if v_uid is null or coalesce(coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'is_anonymous','false')='true' then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 if v_wa !~ '^[+0-9 ()-]+$' or length(regexp_replace(v_wa,'[^0-9]','','g')) not between 7 and 15 or length(v_wa)>25 then
   raise exception 'Enter a valid WhatsApp number.';
 end if;
 if v_phone !~ '^[+0-9 ()-]+$' or length(regexp_replace(v_phone,'[^0-9]','','g')) not between 7 and 15 or length(v_phone)>25 then
   raise exception 'Enter a valid phone number.';
 end if;
 if length(v_name)<2 or length(v_name)>80 then raise exception 'Enter your name (2 to 80 characters).'; end if;
 if length(v_area)<2 or length(v_area)>80 then raise exception 'Enter your area or city (2 to 80 characters).'; end if;
 if length(v_bio)>500 then raise exception 'Keep your bio to 500 characters or fewer.'; end if;

 perform 1 from public.profiles where id=v_uid for update;
 select * into b from public.barbers where profile_id=v_uid for update;
 if b.status='suspended' then raise exception 'Your barber profile is suspended. Contact Austin Signature.' using errcode='42501'; end if;
 if b.id is null or b.status='pending' then
   v_id:=public.apply_as_barber(v_name,v_phone,v_area,v_bio);
 else
   if v_name is distinct from b.display_name then
     raise exception 'Contact Austin Signature to change your approved name.';
   end if;
   update public.barbers set city=v_area,bio=v_bio where id=b.id;
   v_id:=b.id;
 end if;
 insert into public.barber_contacts(barber_id,phone,whatsapp,updated_at)
 values(v_id,v_phone,v_wa,now())
 on conflict(barber_id) do update set phone=excluded.phone,whatsapp=excluded.whatsapp,updated_at=now();
 return v_id;
end $$;

create function public.set_my_barber_photo(p_remove boolean default false) returns void
language plpgsql security definer set search_path='' as $$
declare v_uid uuid:=auth.uid(); b public.barbers; v_path text;
begin
 if v_uid is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 select * into b from public.barbers where profile_id=v_uid for update;
 if b.id is null or b.status not in ('pending','approved') then
   raise exception 'Submit your barber application before adding a photo.' using errcode='42501';
 end if;
 v_path:=v_uid::text||'/profile.jpg';
 if not coalesce(p_remove,false) then
   if not exists(
     select 1 from storage.objects o where o.bucket_id='barber-photos' and o.name=v_path
     and coalesce(o.metadata->>'mimetype','') in ('image/jpeg','image/png','image/webp')
     and coalesce((o.metadata->>'size')::bigint,0) between 1 and 2097152
   ) then raise exception 'Upload a JPG, PNG or WebP photo no larger than 2 MB.'; end if;
 end if;
 update public.barber_contacts set
   photo_path=case when coalesce(p_remove,false) then null else v_path end,
   photo_updated_at=now(),updated_at=now()
 where barber_id=b.id;
 if not found then raise exception 'Save your barber profile first.'; end if;
end $$;

create function public.save_my_barber_location(
 p_latitude double precision,p_longitude double precision,p_accuracy double precision default null
) returns void
language plpgsql security definer set search_path='' as $$
declare b public.barbers;
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 select * into b from public.barbers where profile_id=auth.uid() for update;
 if b.id is null or b.status not in ('pending','approved') then
   raise exception 'Submit your barber application before saving your location.' using errcode='42501';
 end if;
 if not (p_latitude is null and p_longitude is null) then
   if p_latitude is null or p_longitude is null
      or not (p_latitude between -90 and 90) or not (p_longitude between -180 and 180)
      or (p_accuracy is not null and not (p_accuracy>=0 and p_accuracy<100000000)) then
     raise exception 'The location received from your device is invalid.';
   end if;
 end if;
 update public.barber_contacts set
   latitude=p_latitude,longitude=p_longitude,
   location_accuracy=case when p_latitude is null then null else p_accuracy end,
   location_saved_at=case when p_latitude is null then null else now() end,
   updated_at=now()
 where barber_id=b.id;
 if not found then raise exception 'Save your barber profile first.'; end if;
end $$;

create function public.my_barber_dashboard() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare v_uid uuid:=auth.uid(); b public.barbers; profile jsonb; contact jsonb; jobs jsonb:='[]'; notes jsonb:='[]'; unread integer:=0;
begin
 if v_uid is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 profile:=public.my_barber_application();
 select * into b from public.barbers where profile_id=v_uid;
 if b.id is not null then
   select jsonb_build_object(
     'whatsapp',coalesce(c.whatsapp,''),'photo_path',c.photo_path,'photo_updated_at',c.photo_updated_at,
     'latitude',c.latitude,'longitude',c.longitude,'location_accuracy',c.location_accuracy,'location_saved_at',c.location_saved_at
   ) into contact from public.barber_contacts c where c.barber_id=b.id;
 end if;

 if b.status='approved' then
   select coalesce(jsonb_agg(x.data order by x.starts_at desc),'[]'::jsonb) into jobs from (
     select bk.starts_at,jsonb_build_object(
       'id',bk.id,'starts_at',bk.starts_at,'ends_at',bk.ends_at,'status',bk.status,'location_type',bk.location_type,
       'address',case when bk.status='confirmed' then bk.address else null end,
       'customer_area',bk.customer_area,
       'customer_name',case when bk.status in ('confirmed','completed') then p.full_name else null end,
       'customer_phone',case when bk.status='confirmed' then p.phone else null end,
       'notes',case when bk.status in ('confirmed','completed') then bk.notes else null end,
       'payment_status',bk.payment_status,'payment_method',bk.payment_method,
       'transport_pending',bk.location_type='home' and bk.transport_confirmed is not true,
       'total_ngn',bk.services_total_ngn+bk.home_fee_ngn+coalesce(bk.transport_fee_ngn,0),
       'services',(select coalesce(string_agg(s.name,', ' order by s.sort_order),'') from public.booking_items i join public.services s on s.id=i.service_id where i.booking_id=bk.id)
     ) data
     from public.bookings bk join public.profiles p on p.id=bk.customer_id
     where bk.barber_id=b.id
     order by case when bk.status in ('pending','confirmed') then 0 else 1 end,bk.starts_at desc
     limit 200
   ) x;

   select count(*) into unread from public.barber_notifications n where n.barber_id=b.id and n.read_at is null;
   select coalesce(jsonb_agg(jsonb_build_object(
     'id',n.id,'kind',n.kind,'created_at',n.created_at,'read',n.read_at is not null,
     'booking_id',case when bk.barber_id=b.id and n.kind<>'unassigned' then bk.id else null end,
     'starts_at',case when bk.barber_id=b.id and n.kind<>'unassigned' then bk.starts_at else null end
   ) order by n.created_at desc),'[]'::jsonb) into notes
   from (
     select * from public.barber_notifications where barber_id=b.id order by created_at desc limit 50
   ) n join public.bookings bk on bk.id=n.booking_id;
 end if;
 return jsonb_build_object('profile',profile||coalesce(contact,'{}'::jsonb),'bookings',jobs,'notifications',notes,'unread',unread);
end $$;

create function public.read_my_barber_notifications(p_ids uuid[]) returns void
language plpgsql security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 update public.barber_notifications n set read_at=coalesce(n.read_at,now())
 from public.barbers b
 where n.barber_id=b.id and b.profile_id=auth.uid() and b.status='approved'
 and n.id=any(coalesce(p_ids,array[]::uuid[]));
end $$;

create function public.my_booking_barber_contacts() returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object('booking_id',bk.id,'phone',c.phone,'whatsapp',c.whatsapp))
   from public.bookings bk
   join public.barbers b on b.id=bk.barber_id
   join public.barber_contacts c on c.barber_id=b.id
   where bk.customer_id=auth.uid() and bk.status='confirmed' and b.status='approved'
 ),'[]'::jsonb);
end $$;

create function public.barber_profile_photos() returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object('barber_id',b.id,'path',c.photo_path,'updated_at',c.photo_updated_at))
   from public.barbers b join public.barber_contacts c on c.barber_id=b.id
   where c.photo_path is not null and public.can_read_barber_photo(c.photo_path)
 ),'[]'::jsonb);
end $$;

create function public.admin_barber_details() returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can view all barber details.' using errcode='42501';
 end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object(
     'barber_id',c.barber_id,'whatsapp',c.whatsapp,
     'latitude',c.latitude,'longitude',c.longitude,'location_saved_at',c.location_saved_at
   )) from public.barber_contacts c
 ),'[]'::jsonb);
end $$;

revoke all on function public.save_barber_profile(text,text,text,text,text) from public,anon,authenticated;
revoke all on function public.set_my_barber_photo(boolean) from public,anon,authenticated;
revoke all on function public.save_my_barber_location(double precision,double precision,double precision) from public,anon,authenticated;
revoke all on function public.my_barber_dashboard() from public,anon,authenticated;
revoke all on function public.read_my_barber_notifications(uuid[]) from public,anon,authenticated;
revoke all on function public.my_booking_barber_contacts() from public,anon,authenticated;
revoke all on function public.barber_profile_photos() from public,anon,authenticated;
revoke all on function public.admin_barber_details() from public,anon,authenticated;

grant execute on function public.save_barber_profile(text,text,text,text,text) to authenticated;
grant execute on function public.set_my_barber_photo(boolean) to authenticated;
grant execute on function public.save_my_barber_location(double precision,double precision,double precision) to authenticated;
grant execute on function public.my_barber_dashboard() to authenticated;
grant execute on function public.read_my_barber_notifications(uuid[]) to authenticated;
grant execute on function public.my_booking_barber_contacts() to authenticated;
grant execute on function public.barber_profile_photos() to authenticated;
grant execute on function public.admin_barber_details() to authenticated;

notify pgrst,'reload schema';
