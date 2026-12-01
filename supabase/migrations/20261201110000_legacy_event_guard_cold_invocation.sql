-- Restore cold policy-1 invocations without granting access to private evidence.
-- A typed private row is resolved during invoker compilation, before the v1 return.
-- Resolve the finalization record only in the existing privileged v2 branch.
create or replace function offline_b1_private.guard_event()
returns trigger language plpgsql security invoker set search_path=''
as $$
declare c record; f record;
begin
  if tg_op='UPDATE' then
    if new.policy_version is distinct from old.policy_version then
      raise exception 'Event policy version is immutable' using errcode='42501';
    end if;
  end if;
  if new.policy_version=1 then return new; end if;
  if current_user <> 'postgres' then
    raise exception 'Successor events are restricted to isolated fixtures' using errcode='42501';
  end if;
  if tg_op='INSERT' then
    if new.state <> 'DRAFT' then
      raise exception 'Successor fixture must begin as DRAFT' using errcode='55000';
    end if;
    return new;
  end if;
  if old.opened_at is not null and new.opened_at is distinct from old.opened_at then
    raise exception 'Successor opening time is immutable' using errcode='42501';
  end if;
  if new.state is distinct from old.state and not (
    (old.state='DRAFT' and new.state='OPEN') or
    (old.state='OPEN' and new.state='SYNCING') or
    (old.state='SYNCING' and new.state='FINALIZED')
  ) then
    raise exception 'Successor transition is unavailable' using errcode='55000';
  end if;
  if old.state='FINALIZED' and new is distinct from old then
    raise exception 'Finalized successor event is immutable' using errcode='42501';
  end if;
  if new.state in ('SYNCING','FINALIZED') then
    select * into c from offline_b1_private.closures where event_id=new.id;
    if not found then
      raise exception 'Successor closure requires immutable closure receipt' using errcode='55000';
    end if;
    if new.closed_at is distinct from c.closed_at or new.closed_by is distinct from c.closed_by then
      raise exception 'Successor closure requires immutable closure receipt' using errcode='55000';
    end if;
    if old.state='OPEN' and new.sync_deadline is distinct from c.initial_deadline then
      raise exception 'Successor closure requires initial deadline' using errcode='55000';
    end if;
    if old.state='SYNCING' and new.sync_deadline is distinct from old.sync_deadline
      and not exists (select 1 from offline_b1_private.deadline_extensions x
        where x.event_id=new.id and x.previous_deadline=old.sync_deadline
          and x.new_deadline=new.sync_deadline) then
      raise exception 'Successor deadline requires immutable extension receipt' using errcode='55000';
    end if;
  end if;
  if new.state='FINALIZED' and old.state<>'FINALIZED' then
    select * into f from offline_b1_private.finalizations_v2 x where x.event_id=new.id;
    if not found or new.finalized_at is distinct from f.finalized_at
      or new.finalized_by is distinct from f.finalized_by or auth.uid() is distinct from f.finalized_by
      or new.sync_deadline is distinct from old.sync_deadline
      or not offline_b1_private.ready_v2(new.id)
      or f.winner_count<>(select count(*) from public.attendance_scans s where s.event_id=new.id and s.source='offline_v2')
      or f.record_count<>(select count(*) from public.attendance_records a where a.event_id=new.id) then
      raise exception 'Successor finalization requires complete materialization' using errcode='55000';
    end if;
  end if;
  return new;
end;
$$;
