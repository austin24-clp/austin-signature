-- Verify that the amount shown to the customer still matches database prices.
create function public.create_booking_reviewed(
 p_service_ids uuid[],p_barber_id uuid,p_location_type text,p_address text,
 p_starts_at timestamptz,p_payment_method text,p_notes text,p_area text,
 p_expected_total integer
) returns uuid
language plpgsql security definer set search_path='' as $$
declare v_id uuid; v_total integer;
begin
 if auth.uid() is null then raise exception 'Please log in first.' using errcode='42501'; end if;
 if p_expected_total is null then raise exception 'Check the total before sending your booking.'; end if;
 v_id:=public.create_booking_with_area(p_service_ids,p_barber_id,p_location_type,p_address,p_starts_at,p_payment_method,p_notes,p_area);
 select services_total_ngn+home_fee_ngn into v_total from public.bookings where id=v_id;
 if v_total is distinct from p_expected_total then
   raise exception 'The price has changed. Refresh the page and review the new total before booking.' using errcode='P0001';
 end if;
 return v_id;
end $$;
revoke all on function public.create_booking_reviewed(uuid[],uuid,text,text,timestamptz,text,text,text,integer) from public,anon,authenticated;
grant execute on function public.create_booking_reviewed(uuid[],uuid,text,text,timestamptz,text,text,text,integer) to authenticated;
notify pgrst,'reload schema';
