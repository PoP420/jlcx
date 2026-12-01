-- Keep the loan-level monthly summary in sync with its saved installment plan.
-- For diminishing plans, monthly_interest is the average scheduled interest;
-- each installment remains the source of truth for its exact due amount.
create or replace function public.create_managed_loan_with_interest(
  p_loan jsonb,
  p_installments jsonb,
  p_disburse boolean default false
)
returns uuid
language plpgsql
set search_path = public
as $$
declare
  new_loan_id uuid;
  installment_count integer;
  interest_amount numeric(14,2);
  monthly_principal_amount numeric(14,2);
  monthly_interest_amount numeric(14,2);
begin
  select count(*)::integer,
         coalesce(sum((value ->> 'expected_principal')::numeric), 0)::numeric(14,2),
         coalesce(sum((value ->> 'expected_interest')::numeric), 0)::numeric(14,2)
    into installment_count, monthly_principal_amount, interest_amount
  from jsonb_array_elements(p_installments);

  if installment_count > 0 then
    monthly_principal_amount := round(monthly_principal_amount / installment_count, 2);
    monthly_interest_amount := round(interest_amount / installment_count, 2);
  end if;

  new_loan_id := public.create_managed_loan_with_savings(p_loan, p_installments, p_disburse);
  update public.loans
  set total_interest = interest_amount,
      monthly_principal = case when p_loan ->> 'account_type' = 'in_house' then monthly_principal_amount else null end,
      monthly_interest = case when p_loan ->> 'account_type' = 'in_house' then monthly_interest_amount else null end
  where id = new_loan_id;
  return new_loan_id;
end;
$$;

revoke all on function public.create_managed_loan_with_interest(jsonb, jsonb, boolean) from public, anon;
grant execute on function public.create_managed_loan_with_interest(jsonb, jsonb, boolean) to authenticated;

create or replace function public.update_managed_loan_with_interest(
  p_loan_id uuid,
  p_loan jsonb,
  p_installments jsonb
)
returns void
language plpgsql
set search_path = public
as $$
declare
  installment_count integer;
  interest_amount numeric(14,2);
  monthly_principal_amount numeric(14,2);
  monthly_interest_amount numeric(14,2);
begin
  select count(*)::integer,
         coalesce(sum((value ->> 'expected_principal')::numeric), 0)::numeric(14,2),
         coalesce(sum((value ->> 'expected_interest')::numeric), 0)::numeric(14,2)
    into installment_count, monthly_principal_amount, interest_amount
  from jsonb_array_elements(p_installments);

  if installment_count > 0 then
    monthly_principal_amount := round(monthly_principal_amount / installment_count, 2);
    monthly_interest_amount := round(interest_amount / installment_count, 2);
  end if;

  perform public.update_managed_loan_with_savings(p_loan_id, p_loan, p_installments);
  update public.loans
  set total_interest = interest_amount,
      monthly_principal = case when p_loan ->> 'account_type' = 'in_house' then monthly_principal_amount else null end,
      monthly_interest = case when p_loan ->> 'account_type' = 'in_house' then monthly_interest_amount else null end
  where id = p_loan_id;
end;
$$;

revoke all on function public.update_managed_loan_with_interest(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.update_managed_loan_with_interest(uuid, jsonb, jsonb) to authenticated;
