-- Late and backdated dispatches.
--
-- Transfers used to be checked against the balance at posting time. A dispatch
-- that physically went out last week but was written up today was therefore
-- refused whenever later movements had already reduced the warehouse: the
-- software answered "insufficient stock" about stock that was sitting in the
-- godown on the day the lorry left.
--
-- Validation now happens at the voucher's own business date. That is the rule
-- the paper challan follows: on the 5th you could not issue material you did not
-- hold on the 5th. Same-day vouchers are unaffected, because the balance on
-- today's date is today's balance.
--
-- If a late entry bottoms out a later date, the resulting negative is real and
-- stays visible in stock. It is deliberately not rejected: that negative is the
-- discrepancy the operator is trying to stop hiding.

create or replace function public.wh_balance_asof(_material uuid, _asof date)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(quantity_in - quantity_out), 0)
  from public.raw_material_ledger
  where material_id = _material
    and location_type = 'WAREHOUSE'
    and transaction_date <= _asof
$$;

create or replace function public.jb_balance_asof(_jobber uuid, _material uuid, _asof date)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(quantity_in - quantity_out), 0)
  from public.raw_material_ledger
  where material_id = _material
    and location_type = 'JOBBER'
    and jobber_id = _jobber
    and transaction_date <= _asof
$$;

/*
 * Per-material balances on a date, for the voucher form's Available column.
 *
 * One call returns every material, so changing the voucher date costs a single
 * round trip instead of one per line. Materials with no movement before the
 * date come back as zero rather than missing, so the form can tell "nothing
 * there" apart from "not loaded yet".
 */
create or replace function public.warehouse_stock_asof(_asof date)
returns table (material_id uuid, balance numeric)
language sql stable security definer set search_path = public as $$
  select m.id, coalesce(sum(l.quantity_in - l.quantity_out), 0)
  from public.raw_materials m
  left join public.raw_material_ledger l
    on l.material_id = m.id
   and l.location_type = 'WAREHOUSE'
   and l.transaction_date <= _asof
  group by m.id
$$;

create or replace function public.jobber_stock_asof(_jobber uuid, _asof date)
returns table (material_id uuid, balance numeric)
language sql stable security definer set search_path = public as $$
  select m.id, coalesce(sum(l.quantity_in - l.quantity_out), 0)
  from public.raw_materials m
  left join public.raw_material_ledger l
    on l.material_id = m.id
   and l.location_type = 'JOBBER'
   and l.jobber_id = _jobber
   and l.transaction_date <= _asof
  group by m.id
$$;

create or replace function public.post_jobber_transfer(_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare h record; it record; avail numeric; mname text; src text;
begin
  if not public.can_write() then raise exception 'Not authorized'; end if;
  select * into h from public.jobber_transfer_headers where id = _id for update;
  if h is null then raise exception 'Voucher not found'; end if;
  if h.status <> 'DRAFT' then raise exception 'Only DRAFT vouchers can be posted'; end if;
  if not exists (select 1 from public.jobber_transfer_items where header_id = _id) then
    raise exception 'Add at least one material'; end if;
  if h.from_jobber_id is null then src := 'WAREHOUSE'; else src := 'JOBBER'; end if;
  for it in select * from public.jobber_transfer_items where header_id = _id loop
    -- Balance on the dispatch date, so a late entry is judged by what was
    -- actually held that day rather than by what is left today.
    avail := case when src = 'WAREHOUSE' then public.wh_balance_asof(it.material_id, h.voucher_date)
                  else public.jb_balance_asof(h.from_jobber_id, it.material_id, h.voucher_date) end;
    select name into mname from public.raw_materials where id = it.material_id;
    if it.quantity > avail then
      raise exception 'Insufficient % stock as on %. Balance on that date: % KG, Requested: % KG.',
        mname, to_char(h.voucher_date, 'DD/MM/YYYY'),
        to_char(avail, 'FM999999990.000'), to_char(it.quantity, 'FM999999990.000');
    end if;
    insert into public.raw_material_ledger(transaction_date, transaction_type, voucher_type, voucher_id, voucher_number,
      material_id, location_type, jobber_id, quantity_out, remarks)
    values (h.voucher_date,
      case when src = 'WAREHOUSE' then 'TRANSFER_OUT' else 'JOBBER_TRANSFER_OUT' end,
      'TRANSFER', h.id, h.voucher_number, it.material_id, src,
      case when src='JOBBER' then h.from_jobber_id end, it.quantity, it.remarks);
    insert into public.raw_material_ledger(transaction_date, transaction_type, voucher_type, voucher_id, voucher_number,
      material_id, location_type, jobber_id, quantity_in, remarks)
    values (h.voucher_date, 'TRANSFER_IN', 'TRANSFER', h.id, h.voucher_number, it.material_id, 'JOBBER', h.jobber_id, it.quantity, it.remarks);
  end loop;
  update public.jobber_transfer_headers set status='POSTED', posted_at=now(), posted_by=auth.uid() where id=_id;
  insert into public.audit_logs(entity_type, entity_id, action, performed_by) values ('TRANSFER', _id, 'POSTED', auth.uid());
end $$;

create or replace function public.post_material_return(_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare h record; it record; avail numeric; mname text;
begin
  if not public.can_write() then raise exception 'Not authorized'; end if;
  select * into h from public.material_return_headers where id = _id for update;
  if h is null then raise exception 'Voucher not found'; end if;
  if h.status <> 'DRAFT' then raise exception 'Only DRAFT vouchers can be posted'; end if;
  if not exists (select 1 from public.material_return_items where header_id = _id) then
    raise exception 'Add at least one material'; end if;
  for it in select * from public.material_return_items where header_id = _id loop
    -- A return is the same argument in reverse: the jobber must have held the
    -- material on the date the return was written, not necessarily today.
    avail := public.jb_balance_asof(h.jobber_id, it.material_id, h.voucher_date);
    select name into mname from public.raw_materials where id = it.material_id;
    if it.quantity > avail then
      raise exception 'Return of % exceeds jobber stock as on %. Balance on that date: % KG, Requested: % KG.',
        mname, to_char(h.voucher_date, 'DD/MM/YYYY'),
        to_char(avail, 'FM999999990.000'), to_char(it.quantity, 'FM999999990.000');
    end if;
    insert into public.raw_material_ledger(transaction_date, transaction_type, voucher_type, voucher_id, voucher_number,
      material_id, location_type, jobber_id, quantity_out, remarks)
    values (h.voucher_date, 'RETURN', 'MATERIAL_RETURN', h.id, h.voucher_number, it.material_id, 'JOBBER', h.jobber_id, it.quantity, it.remarks);
    insert into public.raw_material_ledger(transaction_date, transaction_type, voucher_type, voucher_id, voucher_number,
      material_id, location_type, quantity_in, remarks)
    values (h.voucher_date, 'RETURN_IN', 'MATERIAL_RETURN', h.id, h.voucher_number, it.material_id, 'WAREHOUSE', it.quantity, it.remarks);
  end loop;
  update public.material_return_headers set status='POSTED', posted_at=now(), posted_by=auth.uid() where id=_id;
  insert into public.audit_logs(entity_type, entity_id, action, performed_by) values ('MATERIAL_RETURN', _id, 'POSTED', auth.uid());
end $$;

/*
 * These read the whole stock position, so they are scoped like the stock views
 * rather than left open to every role that can reach PostgREST. Supabase grants
 * EXECUTE to PUBLIC by default; narrow it to signed-in staff.
 *
 * The posting functions call them as their owner, so the rules still work.
 */
revoke execute on function public.wh_balance_asof(uuid, date) from public, anon;
revoke execute on function public.jb_balance_asof(uuid, uuid, date) from public, anon;
revoke execute on function public.warehouse_stock_asof(date) from public, anon;
revoke execute on function public.jobber_stock_asof(uuid, date) from public, anon;

grant execute on function public.wh_balance_asof(uuid, date) to authenticated, service_role;
grant execute on function public.jb_balance_asof(uuid, uuid, date) to authenticated, service_role;
grant execute on function public.warehouse_stock_asof(date) to authenticated, service_role;
grant execute on function public.jobber_stock_asof(uuid, date) to authenticated, service_role;
