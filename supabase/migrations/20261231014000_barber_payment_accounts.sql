-- Additive, private barber payment accounts. Customer sharing is off by default.
set local lock_timeout='5s';

create table public.barber_payment_accounts(
 barber_id uuid primary key references public.barbers(id) on delete cascade,
 bank_name text not null check(length(btrim(bank_name)) between 2 and 80),
 account_name text not null check(length(btrim(account_name)) between 2 and 100),
 account_number text not null check(account_number ~ '^[0-9]{10}$'),
 visible_to_customers boolean not null default false,
 revision integer not null default 1,
 updated_at timestamptz not null default now()
);
alter table public.barber_payment_accounts enable row level security;
revoke all on table public.barber_payment_accounts from public,anon,authenticated;

create function public.my_barber_payment_account() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare v_uid uuid:=auth.uid(); v jsonb;
begin
 if v_uid is null or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 select jsonb_build_object(
   'barber_id',b.id,
   'saved',a.barber_id is not null,
   'bank_name',coalesce(a.bank_name,''),
   'account_name',coalesce(a.account_name,''),
   'account_number',coalesce(a.account_number,''),
   'visible_to_customers',coalesce(a.visible_to_customers,false),
   'can_edit',b.status in ('pending','approved'),
   'revision',coalesce(a.revision,0)
 ) into v
 from public.barbers b
 left join public.barber_payment_accounts a on a.barber_id=b.id
 where b.profile_id=v_uid;
 return v;
end $$;

create function public.save_my_barber_payment_account(
 p_bank_name text,p_account_name text,p_account_number text
) returns jsonb
language plpgsql security definer set search_path='' as $$
declare v_uid uuid:=auth.uid(); b public.barbers;
 v_bank text:=regexp_replace(btrim(coalesce(p_bank_name,'')),'\s+',' ','g');
 v_name text:=regexp_replace(btrim(coalesce(p_account_name,'')),'\s+',' ','g');
 v_number text:=btrim(coalesce(p_account_number,''));
begin
 if v_uid is null or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 select * into b from public.barbers where profile_id=v_uid for update;
 if b.id is null then raise exception 'Send your barber application before adding payment details.' using errcode='42501'; end if;
 if b.status not in ('pending','approved') then
   raise exception 'Your barber profile is suspended. Contact Austin Signature.' using errcode='42501';
 end if;
 if length(v_bank)<2 or length(v_bank)>80 then raise exception 'Enter the bank name (2 to 80 characters).'; end if;
 if length(v_name)<2 or length(v_name)>100 then raise exception 'Enter the account name (2 to 100 characters).'; end if;
 if v_number !~ '^[0-9]{10}$' then raise exception 'Enter a 10-digit account number.'; end if;
 insert into public.barber_payment_accounts as a(barber_id,bank_name,account_name,account_number)
 values(b.id,v_bank,v_name,v_number)
 on conflict(barber_id) do update set
   bank_name=excluded.bank_name,account_name=excluded.account_name,account_number=excluded.account_number,
   revision=a.revision+1,updated_at=now();
 return public.my_barber_payment_account();
end $$;

create function public.admin_barber_payment_accounts() returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false)
    or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Only the owner can view all barber payment details.' using errcode='42501';
 end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object(
     'barber_id',b.id,'barber_name',b.display_name,'status',b.status,
     'saved',a.barber_id is not null,
     'bank_name',coalesce(a.bank_name,''),
     'account_name',coalesce(a.account_name,''),
     'account_number',coalesce(a.account_number,''),
     'visible_to_customers',coalesce(a.visible_to_customers,false),
     'revision',coalesce(a.revision,0)
   ) order by b.display_name,b.id)
   from public.barbers b
   left join public.barber_payment_accounts a on a.barber_id=b.id
 ),'[]'::jsonb);
end $$;

create function public.admin_save_barber_payment_account(
 p_barber_id uuid,p_bank_name text,p_account_name text,p_account_number text,p_expected_revision integer
) returns void
language plpgsql security definer set search_path='' as $$
declare v_revision integer;
 v_bank text:=regexp_replace(btrim(coalesce(p_bank_name,'')),'\s+',' ','g');
 v_name text:=regexp_replace(btrim(coalesce(p_account_name,'')),'\s+',' ','g');
 v_number text:=btrim(coalesce(p_account_number,''));
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false)
    or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Only the owner can change another barber''s payment details.' using errcode='42501';
 end if;
 perform 1 from public.barbers where id=p_barber_id for update;
 if not found then raise exception 'Barber not found.'; end if;
 select revision into v_revision from public.barber_payment_accounts where barber_id=p_barber_id;
 if p_expected_revision is distinct from coalesce(v_revision,0) then
   raise exception 'These payment details changed. Refresh and try again.';
 end if;
 if length(v_bank)<2 or length(v_bank)>80 then raise exception 'Enter the bank name (2 to 80 characters).'; end if;
 if length(v_name)<2 or length(v_name)>100 then raise exception 'Enter the account name (2 to 100 characters).'; end if;
 if v_number !~ '^[0-9]{10}$' then raise exception 'Enter a 10-digit account number.'; end if;
 insert into public.barber_payment_accounts as a(barber_id,bank_name,account_name,account_number)
 values(p_barber_id,v_bank,v_name,v_number)
 on conflict(barber_id) do update set
   bank_name=excluded.bank_name,account_name=excluded.account_name,account_number=excluded.account_number,
   revision=a.revision+1,updated_at=now();
end $$;

create function public.admin_set_barber_payment_visibility(
 p_barber_id uuid,p_visible boolean,p_expected_revision integer
) returns void
language plpgsql security definer set search_path='' as $$
declare v_revision integer;
begin
 if auth.uid() is null or not coalesce(public.is_admin(),false)
    or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Only the owner can choose whether customers see barber payment details.' using errcode='42501';
 end if;
 if p_visible is null then raise exception 'Choose whether customers can see these details.'; end if;
 perform 1 from public.barbers where id=p_barber_id for update;
 if not found then raise exception 'Barber not found.'; end if;
 select revision into v_revision from public.barber_payment_accounts where barber_id=p_barber_id for update;
 if not found then raise exception 'Add this barber''s payment details first.'; end if;
 -- Turning sharing off is always allowed, even if the details changed.
 if p_visible and p_expected_revision is distinct from v_revision then
   raise exception 'These payment details changed. Refresh and check them before sharing.';
 end if;
 update public.barber_payment_accounts
 set visible_to_customers=p_visible,revision=revision+1,updated_at=now()
 where barber_id=p_barber_id;
end $$;

create function public.my_booking_barber_payment_accounts() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare v_uid uuid:=auth.uid();
begin
 if v_uid is null or coalesce((select auth.jwt())->>'is_anonymous','false')='true' then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 if not exists(
   select 1 from public.profiles p
   join public.customer_registrations r on r.profile_id=p.id
   where p.id=v_uid and p.role='customer' and r.status='approved'
 ) or coalesce(public.viewer_is_barber_only(),false) then
   return '[]'::jsonb;
 end if;
 return coalesce((
   select jsonb_agg(jsonb_build_object(
     'booking_id',bk.id,'barber_id',b.id,'barber_name',b.display_name,
     'bank_name',a.bank_name,'account_name',a.account_name,'account_number',a.account_number
   ))
   from public.bookings bk
   join public.barbers b on b.id=bk.barber_id
   join public.barber_payment_accounts a on a.barber_id=b.id
   where bk.customer_id=v_uid
     and a.visible_to_customers=true
     and b.status='approved'
     and bk.status in ('pending','confirmed','completed')
     and bk.payment_status='unpaid'
 ),'[]'::jsonb);
end $$;

revoke all on function public.my_barber_payment_account() from public,anon,authenticated;
revoke all on function public.save_my_barber_payment_account(text,text,text) from public,anon,authenticated;
revoke all on function public.admin_barber_payment_accounts() from public,anon,authenticated;
revoke all on function public.admin_save_barber_payment_account(uuid,text,text,text,integer) from public,anon,authenticated;
revoke all on function public.admin_set_barber_payment_visibility(uuid,boolean,integer) from public,anon,authenticated;
revoke all on function public.my_booking_barber_payment_accounts() from public,anon,authenticated;

grant execute on function public.my_barber_payment_account() to authenticated;
grant execute on function public.save_my_barber_payment_account(text,text,text) to authenticated;
grant execute on function public.admin_barber_payment_accounts() to authenticated;
grant execute on function public.admin_save_barber_payment_account(uuid,text,text,text,integer) to authenticated;
grant execute on function public.admin_set_barber_payment_visibility(uuid,boolean,integer) to authenticated;
grant execute on function public.my_booking_barber_payment_accounts() to authenticated;

notify pgrst,'reload schema';
