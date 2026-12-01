-- Atomic in-house repayment workflow. Posted receipts are immutable; reversals
-- are represented by linked cash-out and repayment rows.
alter table public.loan_installments
  add column if not exists penalty_assessed numeric(14,2) not null default 0 check (penalty_assessed >= 0),
  add column if not exists penalty_paid numeric(14,2) not null default 0 check (penalty_paid >= 0);

alter table public.loan_repayments
  add column if not exists payment_group_id uuid,
  add column if not exists reversal_of uuid references public.loan_repayments(id),
  add column if not exists reversed_at timestamptz,
  add column if not exists reversed_by uuid references public.profiles(id),
  add column if not exists reversal_reason text;
create unique index if not exists loan_repayments_reversal_once
  on public.loan_repayments(reversal_of) where reversal_of is not null;
create index if not exists loan_repayments_group_idx on public.loan_repayments(payment_group_id);

alter table public.cash_ledger
  add column if not exists repayment_group_id uuid,
  add column if not exists reversal_of uuid references public.cash_ledger(id),
  add column if not exists category text;
create unique index if not exists cash_ledger_repayment_group_once
  on public.cash_ledger(repayment_group_id) where repayment_group_id is not null;
create unique index if not exists cash_ledger_reversal_once
  on public.cash_ledger(reversal_of) where reversal_of is not null;

drop policy if exists "staff manage repayments for own loans" on public.loan_repayments;
drop policy if exists "staff read repayments for own loans" on public.loan_repayments;
create policy "staff read repayments for own loans" on public.loan_repayments for select to authenticated
  using (exists (select 1 from public.loans l left join public.collectors c on c.id=l.collector_id
    where l.id=loan_repayments.loan_id and (c.created_by=auth.uid() or public.is_admin())));
revoke insert, update, delete on public.loan_repayments from authenticated;

drop policy if exists "staff manage own ledger entries" on public.cash_ledger;
drop policy if exists "staff read own and linked ledger entries" on public.cash_ledger;
drop policy if exists "staff insert own ledger entries" on public.cash_ledger;
drop policy if exists "staff update own non-repayment ledger entries" on public.cash_ledger;
drop policy if exists "staff delete own non-repayment ledger entries" on public.cash_ledger;
create policy "staff read own and linked ledger entries" on public.cash_ledger for select to authenticated
  using (created_by=auth.uid() or public.is_admin() or (loan_id is not null and exists (
    select 1 from public.loans l join public.collectors c on c.id=l.collector_id
    where l.id=cash_ledger.loan_id and c.created_by=auth.uid())));
create policy "staff insert own ledger entries" on public.cash_ledger for insert to authenticated
  with check ((created_by=auth.uid() or public.is_admin()) and repayment_group_id is null);
create policy "staff update own non-repayment ledger entries" on public.cash_ledger for update to authenticated
  using (repayment_group_id is null and (created_by=auth.uid() or public.is_admin()))
  with check (repayment_group_id is null and (created_by=auth.uid() or public.is_admin()));
create policy "staff delete own non-repayment ledger entries" on public.cash_ledger for delete to authenticated
  using (repayment_group_id is null and (created_by=auth.uid() or public.is_admin()));

create or replace function public.record_loan_repayment(
  p_payment_group_id uuid,
  p_loan_id uuid,
  p_amount numeric,
  p_paid_on date,
  p_reference text,
  p_note text,
  p_allocations jsonb
) returns uuid
language plpgsql security definer set search_path=public
as $$
declare
  actor uuid := auth.uid();
  loan_row public.loans%rowtype;
  allocation jsonb;
  inst public.loan_installments%rowtype;
  p numeric(14,2); i numeric(14,2); pen numeric(14,2);
  allocated numeric(14,2) := 0;
  receipt_id uuid;
  bal numeric(14,2);
begin
  if actor is null then raise exception 'Not signed in.'; end if;
  if p_payment_group_id is null then raise exception 'Payment reference is required.'; end if;
  if p_amount is null or p_amount <= 0 or round(p_amount,2) <> p_amount then raise exception 'Enter a valid payment amount.'; end if;
  if p_paid_on is null or p_paid_on > current_date then raise exception 'Payment date cannot be in the future.'; end if;
  if jsonb_typeof(p_allocations) <> 'array' or jsonb_array_length(p_allocations)=0 then raise exception 'Allocate the full payment to installments.'; end if;

  select * into loan_row from public.loans where id=p_loan_id for update;
  if not found or loan_row.account_type <> 'in_house' or loan_row.status <> 'active'
     or not (public.is_admin() or exists(select 1 from public.collectors c where c.id=loan_row.collector_id and c.created_by=actor)) then
    raise exception 'Active in-house loan not found or not accessible.';
  end if;
  if exists(select 1 from public.cash_ledger where repayment_group_id=p_payment_group_id) then
    if exists(select 1 from public.cash_ledger where repayment_group_id=p_payment_group_id and loan_id=p_loan_id and amount=p_amount and type='collection') then
      return p_payment_group_id;
    end if;
    raise exception 'Payment reference was already used for a different receipt.';
  end if;
  perform 1 from public.loan_installments where loan_id=p_loan_id order by installment_no for update;

  -- Assess one 6% penalty after seven calendar days, based on unpaid scheduled
  -- principal and interest on the assessment date.
  update public.loan_installments set penalty_assessed=round(
    greatest(0, expected_principal-principal_paid)+greatest(0,expected_interest-interest_paid),2)*0.06
    where loan_id=p_loan_id and due_on+7 < p_paid_on and status <> 'waived' and penalty_assessed=0;

  for allocation in select value from jsonb_array_elements(p_allocations) loop
    select * into inst from public.loan_installments where id=(allocation->>'installment_id')::uuid and loan_id=p_loan_id for update;
    if not found or inst.status='waived' then raise exception 'Invalid installment in payment allocation.'; end if;
    p := round(coalesce((allocation->>'principal')::numeric,0),2);
    i := round(coalesce((allocation->>'interest')::numeric,0),2);
    pen := round(coalesce((allocation->>'penalty')::numeric,0),2);
    if p<0 or i<0 or pen<0 or p>inst.expected_principal-inst.principal_paid
       or i>inst.expected_interest-inst.interest_paid or pen>inst.penalty_assessed-inst.penalty_paid then
      raise exception 'Allocation exceeds the installment balance.';
    end if;
    if p+i+pen <= 0 then raise exception 'Payment allocation must be positive.'; end if;
    insert into public.loan_repayments(loan_id,installment_id,amount,principal_amount,interest_amount,penalty_amount,paid_on,reference,note,recorded_by,payment_group_id)
    values(p_loan_id,inst.id,p+i+pen,p,i,pen,p_paid_on,nullif(btrim(p_reference),''),nullif(btrim(p_note),''),actor,p_payment_group_id);
    update public.loan_installments set principal_paid=principal_paid+p, interest_paid=interest_paid+i, penalty_paid=penalty_paid+pen,
      status=case when principal_paid+p >= expected_principal and interest_paid+i >= expected_interest
        and penalty_paid+pen >= penalty_assessed then 'paid'
        when due_on < p_paid_on then 'overdue' when principal_paid+p+interest_paid+i>0 then 'partial' else 'pending' end
      where id=inst.id;
    allocated := allocated+p+i+pen;
  end loop;
  if allocated <> round(p_amount,2) then raise exception 'Allocations must equal the full payment amount.'; end if;
  update public.loans set amount_paid=amount_paid+p_amount where id=p_loan_id;
  select coalesce(sum(greatest(0,expected_principal-principal_paid)+greatest(0,expected_interest-interest_paid)+greatest(0,penalty_assessed-penalty_paid)),0)
    into bal from public.loan_installments where loan_id=p_loan_id and status<>'waived';
  update public.loans set outstanding_balance=bal, status=case when bal=0 then 'closed' else status end where id=p_loan_id;
  insert into public.cash_ledger(collector_id,loan_id,type,amount,category,reference,counterparty,note,occurred_on,created_by,repayment_group_id)
  values(loan_row.collector_id,p_loan_id,'collection',p_amount,'Loan repayment',nullif(btrim(p_reference),''),
    loan_row.borrower_name,nullif(btrim(p_note),''),p_paid_on,actor,p_payment_group_id) returning id into receipt_id;
  return p_payment_group_id;
end;
$$;

create or replace function public.reverse_loan_repayment(p_payment_group_id uuid,p_reason text)
returns uuid language plpgsql security definer set search_path=public
as $$
declare actor uuid:=auth.uid(); original record; r record; loan_row public.loans%rowtype; bal numeric(14,2);
begin
  if actor is null or not public.is_admin() then raise exception 'Only an administrator may reverse a payment.'; end if;
  if nullif(btrim(p_reason),'') is null then raise exception 'A reversal reason is required.'; end if;
  select * into original from public.cash_ledger where repayment_group_id=p_payment_group_id and type='collection' for update;
  if not found then raise exception 'Payment receipt not found.'; end if;
  select * into loan_row from public.loans where id=original.loan_id for update;
  if exists(select 1 from public.loan_repayments where payment_group_id=p_payment_group_id and reversed_at is not null) then raise exception 'Payment was already reversed.'; end if;
  for r in select * from public.loan_repayments where payment_group_id=p_payment_group_id loop
    update public.loan_installments set principal_paid=greatest(0,principal_paid-r.principal_amount),
      interest_paid=greatest(0,interest_paid-r.interest_amount), penalty_paid=greatest(0,penalty_paid-r.penalty_amount) where id=r.installment_id;
    update public.loan_installments set status=case
      when principal_paid>=expected_principal and interest_paid>=expected_interest and penalty_paid>=penalty_assessed then 'paid'
      when due_on<current_date then 'overdue'
      when principal_paid+interest_paid+penalty_paid>0 then 'partial' else 'pending' end where id=r.installment_id;
    update public.loan_repayments set reversed_at=now(),reversed_by=actor,reversal_reason=btrim(p_reason) where id=r.id;
  end loop;
  update public.loans set amount_paid=greatest(0,amount_paid-original.amount) where id=original.loan_id;
  select coalesce(sum(greatest(0,expected_principal-principal_paid)+greatest(0,expected_interest-interest_paid)+greatest(0,penalty_assessed-penalty_paid)),0)
    into bal from public.loan_installments where loan_id=original.loan_id and status<>'waived';
  update public.loans set outstanding_balance=bal,status=case when status='closed' and bal>0 then 'active' else status end where id=original.loan_id;
  insert into public.cash_ledger(collector_id,loan_id,type,amount,category,counterparty,note,occurred_on,created_by,reversal_of)
  values(original.collector_id,original.loan_id,'expense',original.amount,'Repayment reversal',original.counterparty,btrim(p_reason),current_date,actor,original.id);
  return p_payment_group_id;
end;
$$;

create or replace function public.assess_loan_penalties(p_loan_id uuid)
returns void language plpgsql security definer set search_path=public
as $$
declare actor uuid:=auth.uid(); loan_row public.loans%rowtype; bal numeric(14,2);
begin
  if actor is null then raise exception 'Not signed in.'; end if;
  select * into loan_row from public.loans where id=p_loan_id for update;
  if not found or loan_row.account_type<>'in_house' or loan_row.status<>'active'
     or not (public.is_admin() or exists(select 1 from public.collectors c where c.id=loan_row.collector_id and c.created_by=actor)) then
    raise exception 'Active in-house loan not found or not accessible.';
  end if;
  perform 1 from public.loan_installments where loan_id=p_loan_id order by installment_no for update;
  update public.loan_installments set
    penalty_assessed=round((greatest(0,expected_principal-principal_paid)+greatest(0,expected_interest-interest_paid))*0.06,2),
    status=case when status='paid' or status='waived' then status when due_on<current_date then 'overdue' else status end
  where loan_id=p_loan_id and due_on+7<current_date and status<>'waived' and penalty_assessed=0;
  select coalesce(sum(greatest(0,expected_principal-principal_paid)+greatest(0,expected_interest-interest_paid)+greatest(0,penalty_assessed-penalty_paid)),0)
    into bal from public.loan_installments where loan_id=p_loan_id and status<>'waived';
  update public.loans set outstanding_balance=bal where id=p_loan_id;
end;
$$;

revoke all on function public.record_loan_repayment(uuid,uuid,numeric,date,text,text,jsonb) from public,anon;
grant execute on function public.record_loan_repayment(uuid,uuid,numeric,date,text,text,jsonb) to authenticated;
revoke all on function public.reverse_loan_repayment(uuid,text) from public,anon;
grant execute on function public.reverse_loan_repayment(uuid,text) to authenticated;
revoke all on function public.assess_loan_penalties(uuid) from public,anon;
grant execute on function public.assess_loan_penalties(uuid) to authenticated;
