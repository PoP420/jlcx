-- Assess one-time 6% penalties for eligible in-house installments after the
-- seven-calendar-day grace period. Daily accounts are intentionally excluded.
create or replace function public.run_daily_inhouse_penalty_assessment()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  business_date date := (now() at time zone 'Asia/Manila')::date;
  assessed_count integer := 0;
begin
  update public.loan_installments i
  set penalty_assessed = round((
        greatest(0, i.expected_principal - i.principal_paid)
        + greatest(0, i.expected_interest - i.interest_paid)
      ) * 0.06, 2),
      status = case
        when i.status in ('paid', 'waived') then i.status
        else 'overdue'
      end
  from public.loans l
  where l.id = i.loan_id
    and l.account_type = 'in_house'
    and l.status = 'active'
    and i.status <> 'waived'
    and i.due_on + 7 < business_date
    and i.penalty_assessed = 0
    and (i.expected_principal - i.principal_paid)
        + (i.expected_interest - i.interest_paid) > 0;

  get diagnostics assessed_count = row_count;

  update public.loan_installments i
  set status = 'overdue'
  from public.loans l
  where l.id = i.loan_id
    and l.account_type = 'in_house'
    and l.status = 'active'
    and i.status not in ('paid', 'waived')
    and i.due_on < business_date;

  update public.loans l
  set outstanding_balance = coalesce((
    select sum(
      greatest(0, i.expected_principal - i.principal_paid)
      + greatest(0, i.expected_interest - i.interest_paid)
      + greatest(0, i.penalty_assessed - i.penalty_paid)
    )
    from public.loan_installments i
    where i.loan_id = l.id and i.status <> 'waived'
  ), 0)
  where l.account_type = 'in_house'
    and l.status = 'active'
    and exists (select 1 from public.loan_installments i where i.loan_id = l.id);

  return assessed_count;
end;
$$;

revoke all on function public.run_daily_inhouse_penalty_assessment() from public, anon, authenticated;
grant execute on function public.run_daily_inhouse_penalty_assessment() to postgres;

-- Keep the account-detail on-demand check aligned with Manila's calendar date.
create or replace function public.assess_loan_penalties(p_loan_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  actor uuid := auth.uid();
  business_date date := (now() at time zone 'Asia/Manila')::date;
  loan_row public.loans%rowtype;
  bal numeric(14,2);
begin
  if actor is null then raise exception 'Not signed in.'; end if;
  select * into loan_row from public.loans where id = p_loan_id for update;
  if not found or loan_row.account_type <> 'in_house' or loan_row.status <> 'active'
     or not (public.is_admin() or exists (
       select 1 from public.collectors c
       where c.id = loan_row.collector_id and c.created_by = actor
     )) then
    raise exception 'Active in-house loan not found or not accessible.';
  end if;

  perform 1 from public.loan_installments
  where loan_id = p_loan_id order by installment_no for update;

  update public.loan_installments
  set penalty_assessed = round((
        greatest(0, expected_principal - principal_paid)
        + greatest(0, expected_interest - interest_paid)
      ) * 0.06, 2),
      status = case when status in ('paid', 'waived') then status else 'overdue' end
  where loan_id = p_loan_id
    and due_on + 7 < business_date
    and status <> 'waived'
    and penalty_assessed = 0
    and (expected_principal - principal_paid)
        + (expected_interest - interest_paid) > 0;

  update public.loan_installments
  set status = 'overdue'
  where loan_id = p_loan_id
    and due_on < business_date
    and status not in ('paid', 'waived');

  select coalesce(sum(
    greatest(0, expected_principal - principal_paid)
    + greatest(0, expected_interest - interest_paid)
    + greatest(0, penalty_assessed - penalty_paid)
  ), 0)
  into bal
  from public.loan_installments
  where loan_id = p_loan_id and status <> 'waived';

  update public.loans set outstanding_balance = bal where id = p_loan_id;
end;
$$;

revoke all on function public.assess_loan_penalties(uuid) from public, anon;
grant execute on function public.assess_loan_penalties(uuid) to authenticated;
