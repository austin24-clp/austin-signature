-- Local feature migration: ₦500 customer referrals and in-app wallets.
-- Apply this migration before publishing the matching frontend.
-- All balances are app records only; no bank transfer or payment processor is used.
begin;
set local lock_timeout='5s';

create schema if not exists austin_wallet;
revoke all on schema austin_wallet from public,anon,authenticated;

create function austin_wallet.norm_phone(p text) returns text
language plpgsql immutable set search_path='' as $$
declare v text:=regexp_replace(coalesce(p,''),'[^0-9]','','g');
begin
 if v like '00234%' then v:='0'||substr(v,6);
 elsif v like '234%' and length(v)=13 then v:='0'||substr(v,4);
 elsif length(v)=10 then v:='0'||v;
 end if;
 return nullif(v,'');
end $$;

create function austin_wallet.norm_email(p text) returns text
language plpgsql immutable set search_path='' as $$
declare v text:=lower(btrim(coalesce(p,''))); l text; d text;
begin
 if position('@' in v)=0 then return nullif(v,''); end if;
 d:=split_part(v,'@',2); l:=split_part(v,'@',1);
 if d in ('gmail.com','googlemail.com') then
   l:=replace(split_part(l,'+',1),'.',''); d:='gmail.com';
 end if;
 return l||'@'||d;
end $$;

create table austin_wallet.identities(
 user_id uuid primary key references public.profiles(id) on delete cascade,
 phone text,
 email text
);

create table austin_wallet.referral_codes(
 user_id uuid primary key references public.profiles(id) on delete cascade,
 code text not null unique,
 created_at timestamptz not null default now()
);

create table austin_wallet.referrals(
 referred_id uuid primary key references public.profiles(id) on delete restrict,
 referrer_id uuid not null references public.profiles(id) on delete restrict,
 created_at timestamptz not null default clock_timestamp(),
 rewarded_at timestamptz,
 completed_booking_id uuid references public.bookings(id) on delete set null,
 check(referred_id<>referrer_id)
);
create index referrals_referrer_idx on austin_wallet.referrals(referrer_id);
create index referrals_booking_idx on austin_wallet.referrals(completed_booking_id);

create table austin_wallet.topups(
 id uuid primary key,
 customer_id uuid not null references public.profiles(id) on delete restrict,
 amount_ngn bigint not null check(amount_ngn between 1 and 10000000),
 sender_name text not null check(length(btrim(sender_name)) between 2 and 100),
 transfer_reference text check(transfer_reference is null or length(transfer_reference) between 1 and 100),
 status text not null default 'pending' check(status in ('pending','confirmed','declined')),
 created_at timestamptz not null default clock_timestamp(),
 reviewed_at timestamptz,
 reviewed_by uuid references public.profiles(id) on delete restrict,
 check((status='pending' and reviewed_at is null and reviewed_by is null)
    or (status<>'pending' and reviewed_at is not null and reviewed_by is not null))
);
create index topups_customer_idx on austin_wallet.topups(customer_id,created_at desc);
create index topups_pending_idx on austin_wallet.topups(created_at) where status='pending';
create index topups_reviewer_idx on austin_wallet.topups(reviewed_by);
create unique index topups_unique_transfer_reference on austin_wallet.topups(lower(transfer_reference))
 where transfer_reference is not null and status in ('pending','confirmed');

create table austin_wallet.transactions(
 id uuid primary key default gen_random_uuid(),
 wallet_type text not null check(wallet_type in ('customer','barber')),
 customer_id uuid references public.profiles(id) on delete restrict,
 barber_id uuid references public.barbers(id) on delete restrict,
 kind text not null check(kind in ('referral','topup','barber_credit')),
 amount_ngn bigint not null check(amount_ngn between 1 and 10000000),
 note text not null default '' check(length(note)<=200),
 referred_id uuid unique references public.profiles(id) on delete restrict,
 topup_id uuid unique references austin_wallet.topups(id) on delete restrict,
 request_id uuid unique,
 actor_id uuid references public.profiles(id) on delete set null,
 created_at timestamptz not null default clock_timestamp(),
 check(
   (wallet_type='customer' and customer_id is not null and barber_id is null)
   or (wallet_type='barber' and barber_id is not null and customer_id is null)
 ),
 check(
   (kind='referral' and wallet_type='customer' and amount_ngn=500 and referred_id is not null
      and referred_id<>customer_id and topup_id is null and request_id is null)
   or (kind='topup' and wallet_type='customer' and topup_id is not null and referred_id is null and request_id is null)
   or (kind='barber_credit' and wallet_type='barber' and request_id is not null and referred_id is null and topup_id is null)
 )
);
create index wallet_customer_activity_idx on austin_wallet.transactions(customer_id,created_at desc) where customer_id is not null;
create index wallet_barber_activity_idx on austin_wallet.transactions(barber_id,created_at desc) where barber_id is not null;
create index wallet_actor_idx on austin_wallet.transactions(actor_id);

alter table austin_wallet.identities enable row level security;
alter table austin_wallet.referral_codes enable row level security;
alter table austin_wallet.referrals enable row level security;
alter table austin_wallet.topups enable row level security;
alter table austin_wallet.transactions enable row level security;
revoke all on all tables in schema austin_wallet from public,anon,authenticated;

create function austin_wallet.ensure_customer(p_user uuid) returns text
language plpgsql security definer set search_path='' as $$
declare v_code text;
begin
 select code into v_code from austin_wallet.referral_codes where user_id=p_user;
 if found then return v_code; end if;
 perform pg_advisory_xact_lock(hashtextextended('wallet-user:'||p_user::text,0));
 select code into v_code from austin_wallet.referral_codes where user_id=p_user;
 if found then return v_code; end if;
 loop
   v_code:='AS'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
   insert into austin_wallet.referral_codes(user_id,code) values(p_user,v_code)
   on conflict do nothing;
   select code into v_code from austin_wallet.referral_codes where user_id=p_user;
   exit when found;
 end loop;
 return v_code;
end $$;

create function austin_wallet.is_barber(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select exists(
   select 1 from public.profiles p
   left join auth.users u on u.id=p.id
   where p.id=p_user and (
     p.role='barber'
     or exists(select 1 from public.barbers b where b.profile_id=p.id)
     or coalesce(u.raw_user_meta_data->>'account_type','')='barber'
   )
 );
$$;

create function austin_wallet.same_person(a uuid,b uuid) returns boolean
language sql stable security definer set search_path='' as $$
 select a=b or exists(
   select 1
   from public.profiles pa join auth.users ua on ua.id=pa.id
   left join austin_wallet.identities ia on ia.user_id=pa.id
   join public.profiles pb on pb.id=b
   join auth.users ub on ub.id=pb.id
   left join austin_wallet.identities ib on ib.user_id=pb.id
   where pa.id=a and (
     coalesce(austin_wallet.norm_phone(pa.phone)=austin_wallet.norm_phone(pb.phone),false)
     or coalesce(ia.phone=ib.phone,false)
     or coalesce(ia.phone=austin_wallet.norm_phone(pb.phone),false)
     or coalesce(austin_wallet.norm_phone(pa.phone)=ib.phone,false)
     or coalesce(austin_wallet.norm_email(ua.email)=austin_wallet.norm_email(ub.email),false)
     or coalesce(ia.email=ib.email,false)
     or coalesce(ia.email=austin_wallet.norm_email(ub.email),false)
     or coalesce(austin_wallet.norm_email(ua.email)=ib.email,false)
   )
 );
$$;

create function austin_wallet.require_user() returns uuid
language plpgsql stable security definer set search_path='' as $$
declare v uuid:=auth.uid();
begin
 if v is null or coalesce((select auth.jwt())->>'is_anonymous','false')='true'
    or not exists(select 1 from public.profiles where id=v) then
   raise exception 'Please log in first.' using errcode='42501';
 end if;
 return v;
end $$;

create function austin_wallet.require_customer() returns uuid
language plpgsql stable security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_user();
begin
 if not exists(select 1 from public.profiles where id=v and role='customer')
    or austin_wallet.is_barber(v) then
   raise exception 'Only customer accounts can use the customer wallet.' using errcode='42501';
 end if;
 return v;
end $$;

create function austin_wallet.require_owner() returns uuid
language plpgsql stable security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_user();
begin
 if not coalesce(public.is_admin(),false) then
   raise exception 'Only the owner can manage wallets.' using errcode='42501';
 end if;
 return v;
end $$;

create function austin_wallet.valid_amount(p numeric) returns boolean
language sql immutable set search_path='' as $$
 select coalesce(p>=1 and p<=10000000 and p=trunc(p),false);
$$;

-- Referral attribution never itself creates money.
create function austin_wallet.attach_referral(p_user uuid,p_code text) returns void
language plpgsql security definer set search_path='' as $$
declare v_referrer uuid; existing austin_wallet.referrals;
 v_code text:=upper(btrim(coalesce(p_code,'')));
begin
 perform pg_advisory_xact_lock(hashtextextended('austin-wallet-referrals',0));
 select user_id into v_referrer from austin_wallet.referral_codes where code=v_code;
 if v_referrer is null then raise exception 'That referral code is not valid.'; end if;
 if austin_wallet.same_person(p_user,v_referrer) then
   raise exception 'You cannot use your own referral code.';
 end if;
 select * into existing from austin_wallet.referrals where referred_id=p_user;
 if found then
   if existing.referrer_id=v_referrer then return; end if;
   raise exception 'Your account already has a referral. It cannot be changed.';
 end if;
 if not exists(select 1 from public.profiles where id=v_referrer and role='customer')
    or austin_wallet.is_barber(v_referrer) then
   raise exception 'That referral code is not available.';
 end if;
 if exists(select 1 from austin_wallet.referrals where referred_id=v_referrer and referrer_id=p_user) then
   raise exception 'You cannot use the referral code of someone you referred.';
 end if;
 if exists(select 1 from public.bookings where customer_id=p_user and status='completed') then
   raise exception 'A referral code can only be added before your first completed booking.';
 end if;
 insert into austin_wallet.referrals(referred_id,referrer_id) values(p_user,v_referrer);
end $$;

create function austin_wallet.new_profile() returns trigger
language plpgsql security definer set search_path='' as $$
declare meta jsonb; mail text; v_code text;
begin
 select raw_user_meta_data,email into meta,mail from auth.users where id=new.id;
 insert into austin_wallet.identities(user_id,phone,email)
 values(new.id,austin_wallet.norm_phone(new.phone),austin_wallet.norm_email(mail))
 on conflict(user_id) do nothing;
 if new.role='customer' and coalesce(meta->>'account_type','')<>'barber' then
   v_code:=austin_wallet.ensure_customer(new.id);
   v_code:=upper(btrim(coalesce(meta->>'referral_code','')));
   if v_code<>'' then
     begin
       perform austin_wallet.attach_referral(new.id,v_code);
     exception when others then
       -- An invalid referral must not prevent account creation.
       -- The wallet screen lets the customer see and correct an unlinked referral.
       null;
     end;
   end if;
 end if;
 return new;
end $$;

insert into austin_wallet.identities(user_id,phone,email)
select p.id,austin_wallet.norm_phone(p.phone),austin_wallet.norm_email(u.email)
from public.profiles p join auth.users u on u.id=p.id;

do $$
declare r record;
begin
 for r in select p.id from public.profiles p
   where p.role='customer' and not austin_wallet.is_barber(p.id)
 loop
   perform austin_wallet.ensure_customer(r.id);
 end loop;
end $$;

create trigger wallet_new_profile after insert on public.profiles
for each row execute function austin_wallet.new_profile();

create function austin_wallet.complete_referral() returns trigger
language plpgsql security definer set search_path='' as $$
declare r austin_wallet.referrals; inserted_count integer;
begin
 if new.status<>'completed' or new.payment_status='refunded' then return new; end if;
 if tg_op='UPDATE' then
   if old.status='completed' then return new; end if;
 end if;
 perform pg_advisory_xact_lock(hashtextextended('austin-wallet-referrals',0));
 select * into r from austin_wallet.referrals where referred_id=new.customer_id for update;
 if not found or r.rewarded_at is not null then return new; end if;
 if austin_wallet.same_person(r.referred_id,r.referrer_id) then return new; end if;

 insert into austin_wallet.transactions(wallet_type,customer_id,kind,amount_ngn,note,referred_id,actor_id)
 values('customer',r.referrer_id,'referral',500,'Referral bonus: a friend completed a booking',r.referred_id,auth.uid())
 on conflict(referred_id) do nothing;
 get diagnostics inserted_count=row_count;
 if inserted_count=1 then
   update austin_wallet.referrals set rewarded_at=clock_timestamp(),completed_booking_id=new.id
   where referred_id=r.referred_id;
 end if;
 return new;
end $$;
create trigger wallet_complete_referral after insert or update of status on public.bookings
for each row execute function austin_wallet.complete_referral();

create function public.my_wallet(p_wallet text default 'customer') returns jsonb
language plpgsql security definer set search_path='' as $$
declare
 v uuid:=austin_wallet.require_user();
 b public.barbers;
 v_balance bigint;
 v_name text;
 v_code text;
 result jsonb;
begin
 select coalesce(nullif(full_name,''),'Austin Signature') into v_name from public.profiles where id=v;
 if p_wallet='customer' then
   perform austin_wallet.require_customer();
   v_code:=austin_wallet.ensure_customer(v);
   select coalesce(sum(amount_ngn),0) into v_balance from austin_wallet.transactions
     where wallet_type='customer' and customer_id=v;
   result:=jsonb_build_object(
     'wallet_type','customer','name',v_name,'balance_ngn',v_balance,'referral_code',v_code,'referral_bonus_ngn',500,
     'can_topup',exists(select 1 from public.customer_registrations where profile_id=v and status='approved'),
     'has_referrer',exists(select 1 from austin_wallet.referrals where referred_id=v),
     'can_apply_referral',not exists(select 1 from austin_wallet.referrals where referred_id=v)
        and not exists(select 1 from public.bookings where customer_id=v and status='completed'),
     'unlinked_signup_code',case when not exists(select 1 from austin_wallet.referrals where referred_id=v)
        then (select nullif(btrim(u.raw_user_meta_data->>'referral_code'),'') from auth.users u where u.id=v)
        else null end,
     'activity',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id desc) from (
        select id,kind,amount_ngn,note,created_at from austin_wallet.transactions
        where wallet_type='customer' and customer_id=v order by created_at desc,id desc limit 20
      ) x),'[]'::jsonb),
     'topups',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id desc) from (
        select id,amount_ngn,sender_name,transfer_reference,status,created_at,reviewed_at
        from (
          select t.* from austin_wallet.topups t where customer_id=v and status='pending'
          union all
          (select t.* from austin_wallet.topups t where customer_id=v and status<>'pending'
           order by created_at desc limit 10)
        ) recent
      ) x),'[]'::jsonb),
     'referral_count',(select count(*) from austin_wallet.referrals where referrer_id=v),
     'rewarded_count',(select count(*) from austin_wallet.referrals where referrer_id=v and rewarded_at is not null),
     'referrals',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc) from (
        select split_part(coalesce(nullif(p.full_name,''),'Friend'),' ',1) as name,
               r.created_at,r.rewarded_at
        from austin_wallet.referrals r join public.profiles p on p.id=r.referred_id
        where r.referrer_id=v order by r.created_at desc limit 20
      ) x),'[]'::jsonb)
   );
   return result;
 elsif p_wallet='barber' then
   select * into b from public.barbers where profile_id=v;
   if b.id is null and not exists(select 1 from public.profiles where id=v and role='barber')
      and not austin_wallet.is_barber(v) then
     raise exception 'Only barber accounts can use the barber wallet.' using errcode='42501';
   end if;
   select coalesce(sum(amount_ngn),0) into v_balance from austin_wallet.transactions
     where wallet_type='barber' and barber_id=b.id;
   return jsonb_build_object(
     'previous_customer_balance_ngn',(select coalesce(sum(amount_ngn),0) from austin_wallet.transactions where wallet_type='customer' and customer_id=v),
     'previous_customer_activity',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id desc) from (
       select id,kind,amount_ngn,note,created_at from austin_wallet.transactions
       where wallet_type='customer' and customer_id=v order by created_at desc,id desc limit 20
     ) x),'[]'::jsonb),
     'wallet_type','barber','name',coalesce(b.display_name,v_name),'balance_ngn',v_balance,
     'linked',b.id is not null,
     'activity',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id desc) from (
        select id,kind,amount_ngn,note,created_at from austin_wallet.transactions
        where wallet_type='barber' and barber_id=b.id order by created_at desc,id desc limit 20
     ) x),'[]'::jsonb)
   );
 else
   raise exception 'Choose a customer or barber wallet.';
 end if;
end $$;

create function public.check_referral_code(p_code text) returns boolean
language sql stable security definer set search_path='' as $$
 select exists(
   select 1 from austin_wallet.referral_codes c join public.profiles p on p.id=c.user_id
   where c.code=upper(btrim(coalesce(p_code,''))) and p.role='customer'
     and not austin_wallet.is_barber(p.id)
 );
$$;

create function public.apply_referral_code(p_code text) returns void
language plpgsql security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_customer();
begin
 perform austin_wallet.attach_referral(v,p_code);
end $$;

create function public.request_wallet_topup(
 p_amount numeric,p_sender_name text,p_transfer_reference text,p_request_id uuid
) returns uuid
language plpgsql security definer set search_path='' as $$
declare
 v uuid:=austin_wallet.require_customer();
 sender text:=btrim(coalesce(p_sender_name,''));
 ref text:=nullif(btrim(coalesce(p_transfer_reference,'')),'');
 existing austin_wallet.topups;
 v_status text;
begin
 if not austin_wallet.valid_amount(p_amount) then
   raise exception 'Enter a whole amount from ₦1 to ₦10,000,000.';
 end if;
 if length(sender)<2 or length(sender)>100 then raise exception 'Enter the name of the person who sent the transfer.'; end if;
 if ref is not null and length(ref)>100 then raise exception 'The transfer reference must be 100 characters or fewer.'; end if;
 if p_request_id is null then raise exception 'Please refresh and try again.'; end if;

 perform pg_advisory_xact_lock(hashtextextended('wallet-user:'||v::text,0));
 select * into existing from austin_wallet.topups where id=p_request_id;
 if found then
   if existing.customer_id=v and existing.amount_ngn=p_amount and existing.sender_name=sender
      and existing.transfer_reference is not distinct from ref then return existing.id; end if;
   raise exception 'This request has already been used. Refresh and try again.';
 end if;
 select status into v_status from public.customer_registrations where profile_id=v;
 if v_status is distinct from 'approved' then
   raise exception 'You can add money after Austin Signature approves your customer account.' using errcode='42501';
 end if;
 if (select count(*) from austin_wallet.topups where customer_id=v and status='pending')>=5 then
   raise exception 'You already have 5 transfers waiting for confirmation. Please wait for the owner to review them.';
 end if;
 begin
   insert into austin_wallet.topups(id,customer_id,amount_ngn,sender_name,transfer_reference)
   values(p_request_id,v,p_amount::bigint,sender,ref);
 exception when unique_violation then
   raise exception 'That transfer reference or request has already been submitted.';
 end;
 return p_request_id;
end $$;

create function public.admin_review_wallet_topup(p_topup_id uuid,p_action text) returns void
language plpgsql security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_owner(); t austin_wallet.topups; target text;
begin
 if p_action is null or p_action not in ('confirm','decline') then raise exception 'Choose confirm or decline.'; end if;
 target:=case when p_action='confirm' then 'confirmed' else 'declined' end;
 select * into t from austin_wallet.topups where id=p_topup_id for update;
 if not found then raise exception 'Transfer request not found.'; end if;
 if t.status=target then return; end if;
 if t.status<>'pending' then raise exception 'This transfer was already reviewed. Refresh the wallet list.'; end if;
 update austin_wallet.topups set status=target,reviewed_at=clock_timestamp(),reviewed_by=v where id=t.id;
 if target='confirmed' then
   insert into austin_wallet.transactions(wallet_type,customer_id,kind,amount_ngn,note,topup_id,actor_id)
   values('customer',t.customer_id,'topup',t.amount_ngn,'Bank transfer confirmed by Austin Signature',t.id,v);
 end if;
end $$;

create function public.admin_credit_barber_wallet(
 p_barber_id uuid,p_amount numeric,p_note text,p_request_id uuid
) returns void
language plpgsql security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_owner(); b public.barbers;
 existing austin_wallet.transactions; v_note text:=btrim(coalesce(p_note,''));
begin
 if not austin_wallet.valid_amount(p_amount) then raise exception 'Enter a whole amount from ₦1 to ₦10,000,000.'; end if;
 if length(v_note)>200 then raise exception 'The note must be 200 characters or fewer.'; end if;
 if p_request_id is null then raise exception 'Please refresh and try again.'; end if;
 perform pg_advisory_xact_lock(hashtextextended('wallet-credit:'||p_request_id::text,0));
 select * into existing from austin_wallet.transactions where request_id=p_request_id;
 if found then
   if existing.kind='barber_credit' and existing.barber_id=p_barber_id and existing.amount_ngn=p_amount
      and existing.note=v_note then return; end if;
   raise exception 'This request has already been used. Refresh and try again.';
 end if;
 -- Match the owner barber-status lock order: profile, then barber.
 perform 1 from public.profiles where id=(select profile_id from public.barbers where id=p_barber_id) for share;
 select * into b from public.barbers where id=p_barber_id for share;
 if b.id is null then raise exception 'Barber not found.'; end if;
 if b.profile_id is null then raise exception 'This barber does not have a linked app account.'; end if;
 if b.status<>'approved' then raise exception 'Only approved barbers can receive new wallet credit.'; end if;
 insert into austin_wallet.transactions(wallet_type,barber_id,kind,amount_ngn,note,request_id,actor_id)
 values('barber',b.id,'barber_credit',p_amount::bigint,v_note,p_request_id,v);
end $$;

create function public.admin_wallets(p_search text default '',p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare v uuid:=austin_wallet.require_owner(); result jsonb;
 q text:=left(lower(btrim(coalesce(p_search,''))),100);
 off integer:=greatest(coalesce(p_offset,0),0);
begin
 with wallets as (
   select 'customer'::text as wallet_type,p.id,coalesce(nullif(p.full_name,''),'Customer') as name,
          coalesce(r.status,'') as status,coalesce(u.email,'')::text as email,
          coalesce((select sum(t.amount_ngn) from austin_wallet.transactions t
                    where t.wallet_type='customer' and t.customer_id=p.id),0) as balance_ngn,
          true as linked
   from public.profiles p join auth.users u on u.id=p.id
   left join public.customer_registrations r on r.profile_id=p.id
   where (p.role='customer' and not austin_wallet.is_barber(p.id))
      -- Preserve visibility if a customer with existing wallet credit later became a barber.
      or exists(select 1 from austin_wallet.transactions t where t.wallet_type='customer' and t.customer_id=p.id)
   union all
   select 'barber',b.id,b.display_name,b.status,coalesce(u.email,'')::text,
          coalesce((select sum(t.amount_ngn) from austin_wallet.transactions t
                    where t.wallet_type='barber' and t.barber_id=b.id),0),
          b.profile_id is not null
   from public.barbers b left join auth.users u on u.id=b.profile_id
 ),
 filtered as (
   select * from wallets w where q='' or position(q in lower(w.name||' '||w.email||' '||w.wallet_type))>0
 ),
 page as (
   select * from filtered order by lower(name),wallet_type,id limit 30 offset off
 )
 select jsonb_build_object(
   'pending_count',(select count(*) from austin_wallet.topups where status='pending'),
   'pending',coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at,x.id) from (
      select t.id,t.customer_id,coalesce(nullif(p.full_name,''),'Customer') as customer_name,
             coalesce(u.email,'') as customer_email,t.amount_ngn,t.sender_name,t.transfer_reference,t.status,t.created_at
      from austin_wallet.topups t join public.profiles p on p.id=t.customer_id
      join auth.users u on u.id=p.id
      where t.status='pending' order by t.created_at,t.id limit 50
    ) x),'[]'::jsonb),
   'barbers',coalesce((select jsonb_agg(jsonb_build_object(
       'id',w.id,'name',w.name,'balance_ngn',w.balance_ngn,
       'email',w.email) order by w.name,w.id)
      from wallets w where w.wallet_type='barber' and w.status='approved' and w.linked),'[]'::jsonb),
   'wallets',coalesce((select jsonb_agg(to_jsonb(x) order by lower(x.name),x.wallet_type,x.id) from page x),'[]'::jsonb),
   'total',(select count(*) from filtered),
   'offset',off,
   'customer_total_ngn',(select coalesce(sum(amount_ngn),0) from austin_wallet.transactions where wallet_type='customer'),
   'barber_total_ngn',(select coalesce(sum(amount_ngn),0) from austin_wallet.transactions where wallet_type='barber'),
   'reviewed',coalesce((select jsonb_agg(to_jsonb(x) order by x.reviewed_at desc,x.id desc) from (
      select t.id,coalesce(nullif(p.full_name,''),'Customer') as customer_name,t.amount_ngn,t.status,t.reviewed_at
      from austin_wallet.topups t join public.profiles p on p.id=t.customer_id
      where t.status<>'pending' order by t.reviewed_at desc,t.id desc limit 20
    ) x),'[]'::jsonb)
 ) into result;
 return result;
end $$;

create function public.admin_wallet_activity(p_wallet text,p_id uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 perform austin_wallet.require_owner();
 if p_wallet is null or p_wallet not in ('customer','barber') then raise exception 'Choose a customer or barber wallet.'; end if;
 return coalesce((select jsonb_agg(to_jsonb(x) order by x.created_at desc,x.id desc) from (
   select id,kind,amount_ngn,note,created_at from austin_wallet.transactions
   where wallet_type=p_wallet and ((p_wallet='customer' and customer_id=p_id) or (p_wallet='barber' and barber_id=p_id))
   order by created_at desc,id desc limit 20
 ) x),'[]'::jsonb);
end $$;

revoke all on all functions in schema austin_wallet from public,anon,authenticated;
revoke all on function public.my_wallet(text) from public,anon,authenticated;
revoke all on function public.check_referral_code(text) from public,anon,authenticated;
revoke all on function public.apply_referral_code(text) from public,anon,authenticated;
revoke all on function public.request_wallet_topup(numeric,text,text,uuid) from public,anon,authenticated;
revoke all on function public.admin_review_wallet_topup(uuid,text) from public,anon,authenticated;
revoke all on function public.admin_credit_barber_wallet(uuid,numeric,text,uuid) from public,anon,authenticated;
revoke all on function public.admin_wallets(text,integer) from public,anon,authenticated;
revoke all on function public.admin_wallet_activity(text,uuid) from public,anon,authenticated;

grant execute on function public.my_wallet(text) to authenticated;
grant execute on function public.check_referral_code(text) to anon,authenticated;
grant execute on function public.apply_referral_code(text) to authenticated;
grant execute on function public.request_wallet_topup(numeric,text,text,uuid) to authenticated;
grant execute on function public.admin_review_wallet_topup(uuid,text) to authenticated;
grant execute on function public.admin_credit_barber_wallet(uuid,numeric,text,uuid) to authenticated;
grant execute on function public.admin_wallets(text,integer) to authenticated;
grant execute on function public.admin_wallet_activity(text,uuid) to authenticated;

notify pgrst,'reload schema';
commit;
