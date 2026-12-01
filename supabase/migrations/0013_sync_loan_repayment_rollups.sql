-- Keep the denormalized totals on loans in sync with posted repayment rows.
-- Imported Jamo accounts already carry historical values, so this migration
-- applies deltas rather than rebuilding totals from new schedule rows only.
alter table public.loans
  add column if not exists principal_paid numeric(14,2),
  add column if not exists interest_paid numeric(14,2),
  add column if not exists principal_balance numeric(14,2),
  add column if not exists total_paid numeric(14,2);

create or replace function public.sync_loan_repayment_rollups()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    update public.loans
    set principal_paid = coalesce(principal_paid, 0) + new.principal_amount,
        interest_paid = coalesce(interest_paid, 0) + new.interest_amount,
        principal_balance = greatest(
          0,
          coalesce(principal_balance, principal) - new.principal_amount
        ),
        total_paid = coalesce(total_paid, amount_paid, 0) + new.amount
    where id = new.loan_id;
    return new;
  end if;

  if tg_op = 'UPDATE'
    and old.reversed_at is null
    and new.reversed_at is not null then
    update public.loans
    set principal_paid = greatest(0, coalesce(principal_paid, 0) - old.principal_amount),
        interest_paid = greatest(0, coalesce(interest_paid, 0) - old.interest_amount),
        principal_balance = coalesce(principal_balance, principal) + old.principal_amount,
        total_paid = greatest(0, coalesce(total_paid, amount_paid, 0) - old.amount)
    where id = old.loan_id;
  end if;
  return new;
end;
$$;

drop trigger if exists loan_repayments_sync_loan_rollups on public.loan_repayments;
create trigger loan_repayments_sync_loan_rollups
after insert or update of reversed_at on public.loan_repayments
for each row execute function public.sync_loan_repayment_rollups();

revoke all on function public.sync_loan_repayment_rollups() from public, anon, authenticated;
