-- Allow customers to choose a manual bank transfer or payment after service.
-- Existing bookings and prices are unchanged. No online payment is enabled.
set local lock_timeout='5s';

alter table public.bookings drop constraint bookings_payment_method_check;
alter table public.bookings add constraint bookings_payment_method_check
 check (payment_method in ('online','after_service','transfer'));

CREATE OR REPLACE FUNCTION public.create_booking(p_service_ids uuid[], p_barber_id uuid, p_location_type text, p_address text, p_starts_at timestamp with time zone, p_payment_method text, p_notes text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_customer uuid := auth.uid();
  v_total integer;
  v_found integer;
  v_wanted integer;
  v_home integer := 0;
  v_booking uuid;
begin
  if v_customer is null then raise exception 'Please log in first.'; end if;
  if p_service_ids is null or coalesce(array_length(p_service_ids, 1), 0) = 0 then raise exception 'Choose at least one service.'; end if;
  if p_location_type not in ('shop', 'home') then raise exception 'Choose shop or home service.'; end if;
  if p_payment_method is null or p_payment_method not in ('transfer','after_service') then raise exception 'Choose pay by transfer or pay after service.'; end if;
  if p_starts_at < now() then raise exception 'Choose a time in the future.'; end if;
  if p_location_type = 'home' and coalesce(trim(p_address), '') = '' then raise exception 'Enter your address for home service.'; end if;
  if p_barber_id is not null and not exists (select 1 from public.barbers where id = p_barber_id and status = 'approved') then raise exception 'That barber is not available.'; end if;

  select count(*), coalesce(sum(price_ngn), 0) into v_found, v_total
  from public.services where id = any(p_service_ids) and active;
  select count(distinct s) into v_wanted from unnest(p_service_ids) as s;
  if v_found <> v_wanted then raise exception 'One of those services is not available.'; end if;

  if p_location_type = 'home' then
    select value_ngn into v_home from public.settings where key = 'nearby_home_service_fee';
    v_home := coalesce(v_home, 0);
  end if;

  insert into public.bookings (customer_id, barber_id, location_type, address, starts_at, ends_at, payment_method, services_total_ngn, home_fee_ngn, notes)
  values (v_customer, p_barber_id, p_location_type, nullif(trim(p_address), ''), p_starts_at, p_starts_at + interval '60 minutes', p_payment_method, v_total, v_home, left(p_notes, 500))
  returning id into v_booking;

  insert into public.booking_items (booking_id, service_id, price_ngn)
  select v_booking, id, price_ngn from public.services where id = any(p_service_ids);

  return v_booking;
end;
$function$;

CREATE OR REPLACE FUNCTION public.create_booking_with_area(p_service_ids uuid[], p_barber_id uuid, p_location_type text, p_address text, p_starts_at timestamp with time zone, p_payment_method text, p_notes text, p_area text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_id uuid; v_area text := nullif(regexp_replace(trim(coalesce(p_area,'')), '\s+', ' ', 'g'),'');
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 if p_location_type is null or p_location_type not in ('shop','home') then raise exception 'Choose shop or home service.'; end if;
 if p_location_type='home' and (v_area is null or length(v_area)<2 or length(v_area)>80) then
   raise exception 'Enter your area or city for home service.';
 end if;
 if p_starts_at is null then raise exception 'Choose a date and time.'; end if;
 if p_payment_method is null or p_payment_method not in ('transfer','after_service') then raise exception 'Choose pay by transfer or pay after service.'; end if;
 v_id := public.create_booking(p_service_ids,p_barber_id,p_location_type,
   case when p_location_type='home' then p_address else null end,
   p_starts_at,p_payment_method,p_notes);
 update public.bookings set customer_area=case when p_location_type='home' then v_area else null end where id=v_id;
 return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.my_bookings()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 return (
   select coalesce(jsonb_agg(x.data order by x.starts_at desc),'[]'::jsonb)
   from (
     select b.starts_at,jsonb_build_object(
       'id',b.id,'starts_at',b.starts_at,'status',b.status,'location_type',b.location_type,
       'services_total_ngn',b.services_total_ngn,'home_fee_ngn',b.home_fee_ngn,
       'transport_fee_ngn',b.transport_fee_ngn,'transport_confirmed',b.transport_confirmed,
       'payment_status',b.payment_status,'payment_method',b.payment_method,'customer_area',b.customer_area,
       'barber_id',b.barber_id,'barber_name',br.display_name
     ) as data
     from public.bookings b left join public.barbers br on br.id=b.barber_id
     where b.customer_id=auth.uid()
     order by b.starts_at desc limit 50
   ) x
 );
end $function$;

notify pgrst,'reload schema';
