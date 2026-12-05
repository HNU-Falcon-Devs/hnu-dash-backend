-- DASH-A1B-DELEGATED-AUTHORITY-001. Additive, synthetic-only authority extension.
begin;

-- Membership is the serialization point used by both legacy and v2 assignment.
-- A transition out of active Staff, or a return to Staff from a previously
-- ineligible state, closes every still-open assignment period in this org.
-- No historical row is touched merely by installing this trigger.
create function membership_private.revoke_stale_assignments()
returns trigger language plpgsql security definer set search_path='' as $fn$
begin
  if (old.role='staff' and old.active and (new.role<>'staff' or not new.active))
     or (new.role='staff' and new.active and (old.role<>'staff' or not old.active)) then
    update public.event_staff a
       set revoked_at=greatest(clock_timestamp(),a.assigned_at), revoked_by=auth.uid()
      from public.events e
     where a.event_id=e.id and e.organization_id=old.organization_id
       and a.staff_user_id=old.user_id and a.revoked_at is null;
  end if;
  return new;
end; $fn$;
create trigger revoke_stale_assignments_before_membership_change
before update of role,active on public.organization_memberships
for each row execute function membership_private.revoke_stale_assignments();

-- The existing audit and actor-wide admission state are shared by both APIs.
alter table membership_private.operation_audit drop constraint operation_audit_operation_check;
alter table membership_private.operation_audit add constraint operation_audit_operation_check
  check (operation in ('assign','update','head_assign','head_update','rate_summary','deactivation_summary'));
alter table membership_private.operation_audit drop constraint operation_audit_check;
alter table membership_private.operation_audit add constraint operation_audit_check
  check (request_id is null or operation in ('assign','head_assign'));

create function membership_private.require_head()
returns uuid language plpgsql volatile set search_path='' as $fn$
declare a uuid:=auth.uid();
begin
  if a is null then raise exception 'Forbidden' using errcode='42501'; end if;
  if current_setting('transaction_isolation')<>'read committed' then
    raise exception 'Unsupported transaction isolation' using errcode='55000';
  end if;
  return a;
end; $fn$;

-- Call before target/receipt lookup. Locks are retained through the write and
-- receipt, so loss of Head or org authority cannot race the response.
create function membership_private.lock_head(a uuid,o uuid)
returns bigint language plpgsql volatile set search_path='' as $fn$
declare rev bigint;
begin
  if o is null or a is null or auth.uid() is distinct from a then
    raise exception 'Forbidden' using errcode='42501';
  end if;
  perform 1 from auth.users u where u.id=a and u.email_confirmed_at is not null
    and lower(coalesce(u.email,'')) ~ '^[^@[:space:]]+@hnu[.]edu[.]ph$'
    for share nowait;
  if not found then raise exception 'Forbidden' using errcode='42501'; end if;
  perform 1 from public.organizations org where org.id=o and org.active for share nowait;
  if not found then raise exception 'Forbidden' using errcode='42501'; end if;
  select m.revision into rev from public.organization_memberships m
    where m.organization_id=o and m.user_id=a and m.role='leader' and m.active
    for share nowait;
  if rev is null then raise exception 'Forbidden' using errcode='42501'; end if;
  return rev;
end; $fn$;

-- v2 adds an operation tag and Head membership revision to the v1 fields.
-- A lost/regranted tenure has a different revision, including on replay.
create function membership_private.head_canonical(a uuid,r uuid,o uuid,n text,k uuid,aud text,
 i bigint,e bigint,p bigint,rev bigint)
returns bytea language sql immutable strict set search_path='' as $fn$
 select convert_to(jsonb_build_array('v2','head_assign',aud,k::text,a::text,r::text,
   i,e,p,o::text,n,'staff',rev)::text,'UTF8')
$fn$;

create function public.prepare_head_staff_assignment(p_organization_id uuid,p_email text)
returns jsonb language plpgsql volatile security definer set search_path=''
set statement_timeout='2s' set lock_timeout='250ms' as $fn$
declare a uuid; rev bigint; n text; k membership_private.signing_keys%rowtype;
 r uuid; i bigint; e bigint; p bigint; tag bytea;
begin
 a:=membership_private.require_head();
 rev:=membership_private.lock_head(a,p_organization_id);
 n:=membership_private.valid_email(p_email);
 if n is null then return membership_private.preparation_result('invalid_input'); end if;
 select * into k from membership_private.signing_keys where signing for share nowait;
 if not found then raise exception 'Signing unavailable' using errcode='55000'; end if;
 r:=gen_random_uuid(); i:=floor(extract(epoch from clock_timestamp()))::bigint;
 e:=i+300; p:=i+2592000;
 tag:=extensions.hmac(membership_private.head_canonical(a,r,p_organization_id,n,k.key_id,k.audience,i,e,p,rev),k.secret,'sha256');
 if tag is null or octet_length(tag)<>32 then raise exception 'Signing unavailable' using errcode='55000'; end if;
 return membership_private.preparation_result('intent_issued',r,
   'v2.'||k.audience||'.'||k.key_id||'.'||r||'.'||i||'.'||e||'.'||p||'.'||rev||'.'||encode(tag,'hex'),e,p);
exception when lock_not_available or deadlock_detected then
 return membership_private.preparation_result('busy');
end; $fn$;

create function public.assign_head_staff(p_organization_id uuid,p_email text,p_request_id uuid,p_intent_token text)
returns jsonb language plpgsql volatile security definer set search_path=''
set statement_timeout='2s' set lock_timeout='250ms' as $fn$
declare a uuid; rev bigint; n text; fields text[]; k membership_private.signing_keys%rowtype;
 i bigint; e bigint; p bigint; token_rev bigint; at_time timestamptz; retry integer; s text;
 receipt membership_private.operation_audit%rowtype; rid uuid; t uuid; matches bigint;
 m public.organization_memberships%rowtype; snap jsonb;
begin
 a:=membership_private.require_head();
 perform membership_private.lock_rate(a);
 rev:=membership_private.lock_head(a,p_organization_id);
 n:=membership_private.valid_email(p_email);
 if n is null or p_request_id is null or p_intent_token is null or octet_length(p_intent_token)>512
   or p_intent_token collate "C" !~ '^v2[.][a-zA-Z0-9_-]{1,64}[.][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.][0-9]{1,12}[.][0-9]{1,12}[.][0-9]{1,12}[.][0-9]{1,18}[.][0-9a-f]{64}$' then
   s:='invalid_input';
 else
   fields:=string_to_array(p_intent_token,'.');
   i:=fields[5]::bigint; e:=fields[6]::bigint; p:=fields[7]::bigint; token_rev:=fields[8]::bigint;
   select * into k from membership_private.signing_keys where key_id=fields[3]::uuid for share nowait;
   if not found or k.audience<>fields[2] or (not k.signing and clock_timestamp()>=k.verify_until)
      or e<>i+300 or p<>i+2592000 or i>extract(epoch from clock_timestamp()) then
     s:='invalid_input';
   elsif fields[4]::uuid<>p_request_id or token_rev<>rev or
      not membership_private.blinded_equal(decode(fields[9],'hex'),
       extensions.hmac(membership_private.head_canonical(a,p_request_id,p_organization_id,n,
         k.key_id,k.audience,i,e,p,rev),k.secret,'sha256')) then
     s:='request_mismatch';
   elsif extract(epoch from clock_timestamp())>=p then s:='request_expired';
   else
     select * into receipt from membership_private.operation_audit
       where actor_uid=a and request_id=p_request_id;
     if found then
       if receipt.operation<>'head_assign' then return membership_private.result('request_mismatch'); end if;
       rev:=membership_private.lock_head(a,p_organization_id);
       if rev<>token_rev then raise exception 'Forbidden' using errcode='42501'; end if;
       if extract(epoch from clock_timestamp())>=p then return membership_private.result('request_expired'); end if;
       return membership_private.result(receipt.outcome,receipt.membership,true);
     elsif extract(epoch from clock_timestamp())>=e then s:='request_expired';
     else rid:=p_request_id;
     end if;
   end if;
 end if;
 at_time:=clock_timestamp(); retry:=membership_private.budget(a,at_time);
 if retry>0 then
   if s='request_expired' then return membership_private.result(s); end if;
   return membership_private.result('rate_limited',null,false,retry);
 end if;
 if s is not null then
   perform membership_private.record_attempt(a,at_time,'head_assign',null,p_organization_id,'staff',s,true,null,null);
   return membership_private.result(s);
 end if;
 if extract(epoch from clock_timestamp())>=e then
   perform membership_private.record_attempt(a,at_time,'head_assign',null,p_organization_id,'staff','request_expired',true,null,null);
   return membership_private.result('request_expired');
 end if;
 begin
   select count(*),min(u.id::text)::uuid into matches,t from auth.users u
     where membership_private.normalized(u.email)=n;
   if matches<>1 then t:=null; end if;
   if t=a then raise exception 'Forbidden' using errcode='42501'; end if;
   -- Target identity is locked after scope, in the existing selected-row style.
   if t is not null then
     perform 1 from auth.users u where u.id=t for share nowait;
   end if;
   if membership_private.lock_head(a,p_organization_id)<>rev then
     raise exception 'Forbidden' using errcode='42501';
   end if;
   if t is null or not membership_private.matches_target(n,t) then s:='account_unavailable';
   else
     insert into public.organization_memberships(organization_id,user_id,role,granted_by)
       values(p_organization_id,t,'staff',a) on conflict (organization_id,user_id) do nothing returning * into m;
     if found then s:='assigned';
     else
       select * into strict m from public.organization_memberships
         where organization_id=p_organization_id and user_id=t for update nowait;
       if m.role<>'staff' then s:='membership_unavailable';
       else s:='already_member'; snap:=membership_private.snapshot(m);
       end if;
     end if;
     if s='assigned' then snap:=membership_private.snapshot(m); end if;
     if not membership_private.matches_target(n,t) then
       raise exception 'Account unavailable' using errcode='PZ001';
     end if;
   end if;
 exception when sqlstate 'PZ001' then s:='account_unavailable'; snap:=null;
           when lock_not_available or deadlock_detected then s:='busy'; snap:=null;
 end;
 if s in ('busy','account_unavailable') then perform membership_private.lock_head(a,p_organization_id); end if;
 perform membership_private.record_attempt(a,at_time,'head_assign',rid,p_organization_id,'staff',s,true,snap,null);
 return membership_private.result(s,snap);
exception when lock_not_available or deadlock_detected then return membership_private.result('busy');
end; $fn$;

create function public.update_head_staff(p_organization_id uuid,p_user_id uuid,p_active boolean,p_expected_revision bigint)
returns jsonb language plpgsql volatile security definer set search_path=''
set statement_timeout='2s' set lock_timeout='250ms' as $fn$
declare a uuid; rev bigint; initial_m public.organization_memberships%rowtype;
 m public.organization_memberships%rowtype; exempt boolean; at_time timestamptz;
 retry integer; s text; n text; snap jsonb; prior jsonb;
begin
 a:=membership_private.require_head();
 perform membership_private.lock_rate(a);
 rev:=membership_private.lock_head(a,p_organization_id);
 if p_user_id=a then raise exception 'Forbidden' using errcode='42501'; end if;
 select * into initial_m from public.organization_memberships
   where organization_id=p_organization_id and user_id=p_user_id;
 exempt:=found and initial_m.role='staff' and p_active is false;
 at_time:=clock_timestamp();
 if not exempt then
   retry:=membership_private.budget(a,at_time);
   if retry>0 then return membership_private.result('rate_limited',null,false,retry); end if;
 end if;
 if p_user_id is null or p_active is null or p_expected_revision is null or p_expected_revision<=0 then
   s:='invalid_input';
 else
   begin
     if p_active and initial_m.role='staff' and not initial_m.active
        and initial_m.revision=p_expected_revision then
       select membership_private.valid_email(u.email) into n from auth.users u where u.id=p_user_id;
       perform 1 from auth.users u where u.id=p_user_id for share nowait;
     end if;
     if membership_private.lock_head(a,p_organization_id)<>rev then
       raise exception 'Forbidden' using errcode='42501';
     end if;
     select * into m from public.organization_memberships
       where organization_id=p_organization_id and user_id=p_user_id for update nowait;
     if not found or m.role<>'staff' then s:='membership_unavailable';
     elsif m.revision<>p_expected_revision or m.revision<>initial_m.revision
       or m.active<>initial_m.active or m.role<>initial_m.role then
       s:='state_conflict'; snap:=membership_private.snapshot(m);
     elsif m.active=p_active then s:='unchanged'; snap:=membership_private.snapshot(m);
     elsif p_active and (n is null or not membership_private.matches_target(n,p_user_id)) then
       s:='account_unavailable';
     else
       prior:=membership_private.snapshot(m);
       update public.organization_memberships set active=p_active,revision=revision+1
         where organization_id=p_organization_id and user_id=p_user_id
           and revision=p_expected_revision returning * into strict m;
       snap:=membership_private.snapshot(m); s:='updated';
       if p_active and not membership_private.matches_target(n,p_user_id) then
         raise exception 'Account unavailable' using errcode='PZ001';
       end if;
     end if;
   exception when sqlstate 'PZ001' then s:='account_unavailable'; snap:=null; prior:=null;
             when lock_not_available or deadlock_detected then s:='busy'; snap:=null; prior:=null;
   end;
 end if;
 if s in ('busy','account_unavailable') then perform membership_private.lock_head(a,p_organization_id); end if;
 if not exempt or s='updated' then
   perform membership_private.record_attempt(a,at_time,'head_update',null,p_organization_id,'staff',s,not exempt,snap,prior);
 else perform membership_private.coarse(a,false,at_time); end if;
 return membership_private.result(s,snap);
exception when lock_not_available or deadlock_detected then return membership_private.result('busy');
end; $fn$;

revoke all on function membership_private.revoke_stale_assignments(),
 membership_private.require_head(),membership_private.lock_head(uuid,uuid),
 membership_private.head_canonical(uuid,uuid,uuid,text,uuid,text,bigint,bigint,bigint,bigint)
 from public,anon,authenticated;
revoke all on function public.prepare_head_staff_assignment(uuid,text),
 public.assign_head_staff(uuid,text,uuid,text),public.update_head_staff(uuid,uuid,boolean,bigint)
 from public,anon,authenticated;
grant execute on function public.prepare_head_staff_assignment(uuid,text),
 public.assign_head_staff(uuid,text,uuid,text),public.update_head_staff(uuid,uuid,boolean,bigint)
 to authenticated;
commit;
