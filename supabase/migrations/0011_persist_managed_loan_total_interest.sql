alter table public.loans
  add column if not exists total_interest numeric(14, 2);

-- Preserve the existing transactional creation and optional-fee behavior, then
-- persist the calculator's total interest on the loans row in the same call.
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
  interest_amount numeric(14,2);
begin
  interest_amount := coalesce(
    nullif(p_loan ->> 'total_interest', '')::numeric,
    (select sum((value ->> 'expected_interest')::numeric)
      from jsonb_array_elements(p_installments))
  );

  new_loan_id := public.create_managed_loan_with_savings(p_loan, p_installments, p_disburse);
  update public.loans set total_interest = interest_amount where id = new_loan_id;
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
  interest_amount numeric(14,2);
begin
  interest_amount := coalesce(
    nullif(p_loan ->> 'total_interest', '')::numeric,
    (select sum((value ->> 'expected_interest')::numeric)
      from jsonb_array_elements(p_installments))
  );

  perform public.update_managed_loan_with_savings(p_loan_id, p_loan, p_installments);
  update public.loans set total_interest = interest_amount where id = p_loan_id;
end;
$$;

revoke all on function public.update_managed_loan_with_interest(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.update_managed_loan_with_interest(uuid, jsonb, jsonb) to authenticated;
