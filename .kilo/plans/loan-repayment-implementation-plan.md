# Loan Repayment Module — Implementation Plan

## Goal

Add a borrower-linked repayment workflow for in-house loans first. Staff should be able to see monthly installments, record a partial or full payment, allocate it to the existing installment schedule, and have repayment history, loan balances, and cash-on-hand stay in sync. Daily accounts and daily-loan penalties are out of scope for this release.

## Existing schema and system behavior

Build on these tables and columns already in the repository:

- `public.loans`: borrower, product (`daily` / `in_house`), assigned collector, status, principal, `total_interest`, `amount_paid`, `outstanding_balance`, issue/maturity dates, and fee/calculation fields.
- `public.loan_installments`: one row per scheduled payment with expected principal/interest, principal/interest paid, due date, and status (`pending`, `partial`, `paid`, `overdue`, `waived`). This release uses the monthly rows for in-house accounts only.
- `public.loan_repayments`: immutable payment facts by loan and optional installment, including paid amount, principal, interest, penalty, payment date, reference, note, and `recorded_by`.
- `public.cash_ledger`: cash movements used by Cash Count. General collections are currently recorded here without a loan link; loan payments need to link to their loan and be part of this ledger so cash totals reconcile.

The authenticated loan pages already show installments and repayment history, and the authenticated-user ownership rule follows loan collector ownership or admin access. Existing `recordCashCollection()` is for an unassigned/general collection and writes only `cash_ledger`; it does not update loan balances or installments.

## Proposed staff workflow

1. **Find a loan** from the Loans portfolio by borrower, product, status, collector, due date, or overdue state.
2. **Open the loan account** and review principal, persisted total interest, current balance, due installments, prior payments, and net release.
3. **Record payment** from the account detail. Show borrower/loan identity and the assigned collector; capture amount, paid date, receipt/reference, optional note, and selected installment(s).
4. **Allocate payment** against due installments in due-date order. Let staff review the proposed principal, interest, and penalty allocation before posting. Support partial installments. Do not accept an unapplied remainder silently.
5. **Confirm and post once.** A single transactional action records the repayment allocation(s), updates installment paid amounts/status, updates `loans.amount_paid` and `loans.outstanding_balance`, and records one linked cash receipt.
6. **Show receipt and updated account.** Return a receipt/confirmation reference and refresh installment statuses, loan balances, repayment history, and the Cash Count ledger.
7. **Correct mistakes with an audited reversal.** Posted payments are not edited or hard-deleted. An authorized reversal creates linked correcting records and recalculates balances; then the corrected payment can be posted.

## Payment and accounting rules

Use installment values stored in `loan_installments` as the contractual schedule. Do not recalculate or replace a schedule during repayment.

The schema stores payment components as principal, interest, and penalty, and requires their sum not to exceed `loan_repayments.amount`. The repayment flow should validate that the allocations account for the full received amount; if an advance or unapplied payment is allowed, define and persist that state explicitly before implementation.

### In-house late penalty policy

- Apply penalties to in-house monthly installments only. Do not assess penalties on daily accounts in this release.
- Give each monthly due date a seven-calendar-day grace period. No penalty is due during those seven days; apply the penalty starting on day eight overdue.
- Jamo's rate is 6% of the unpaid scheduled installment amount (scheduled principal plus interest). The existing amortization documentation and calculator use `scheduled installment total × 6%` for an overdue month.
- Assess the 6% once per unpaid installment after the grace period; do not accrue it daily or compound it. Reduce or remove the assessment if the installment is paid before the grace period ends.
- Persist assessed and paid penalty amounts per installment (the current `loan_installments` schema has no penalty balance fields). The outstanding balance includes unpaid scheduled principal and interest plus assessed unpaid penalties. Repayment rows continue to record the penalty portion actually collected.

Keep the terms clear in the account: `total_interest` is the original scheduled interest; paid interest is tracked separately in installment and repayment rows. `amount_paid` is cumulative receipts. Define `outstanding_balance` as the sum of remaining scheduled principal and interest plus any assessed unpaid penalties, then use the same definition in the UI, service layer, RPC, and dashboard.

## CRUD and history safeguards

- **Read:** searchable portfolio, loan detail, due schedule, receipt history, and daily/weekly collection views.
- **Create:** record new payments and allocations through the transactional RPC only.
- **Update:** do not edit posted financial amounts or allocations. Allow staff to add a note only if audit policy supports it; otherwise use a reversal and repost.
- **Delete:** no hard delete for posted repayment or linked cash movement. Reversal is the supported correction path.
- Enforce amount, date, loan status, installment, ownership, and duplicate-submission checks in the database, not only in React.

## Schema and RPC changes

Add a forward migration (leave previously applied migrations intact) for the smallest set of changes needed:

1. Add a `payment_group_id` UUID to `loan_repayments` so one receipt can allocate across multiple installment rows.
2. Add a matching `repayment_group_id` to `cash_ledger`, with a unique partial index, to connect the single cash receipt to its allocation rows and prevent duplicate receipts on retry.
3. Add reversal linkage/metadata (for example `reversal_of`, `reversed_at`, and `reversed_by`) with a uniqueness rule so the same original payment cannot be reversed twice.
4. Add an RPC such as `public.record_loan_repayment(...)` that validates access and allocations, locks the loan and affected installments, writes repayment allocation rows, updates installment paid fields/status, updates loan totals, and inserts the linked `cash_ledger` collection in one transaction.
5. Add a corresponding reversal RPC that locks the same records, writes a cash-out correction (`cash_ledger.type = 'expense'` with a repayment-reversal category), marks the original payment reversed, and restores/recomputes installment and loan balances without deleting history.
6. Keep RPC execution restricted to `authenticated`; use `auth.uid()` for `recorded_by` and validate the loan is owned through the assigned collector or the actor is an admin.

If business policy chooses one installment per receipt and no split allocations, the grouping columns may be omitted; the proposed multi-installment flow needs the group link to remain auditable and idempotent.

## Implementation phases

### 1. Lock the remaining business rules

- Confirm whether one receipt may cover multiple installments and whether excess money can be treated as an advance.
- Confirm allocation order for principal vs interest on partial payments.
- Confirm who may reverse a posted payment and whether reversals require a reason/approval.
- Confirm whether the seven-day grace period counts calendar days, including weekends and holidays; the plan assumes calendar days.
- Confirm whether partial payments during the grace period reduce the 6% basis proportionally; the plan assumes the penalty is 6% of the unpaid scheduled installment balance on assessment day.
- Daily-account penalties remain disabled and out of scope.
- Confirm whether a closed loan can receive a late/corrective payment and how a written-off loan behaves.

### 2. Database transaction and permissions

- Add the forward migration, idempotency/group keys, and transactional record/reversal RPCs.
- Lock the loan and schedule rows during posting to avoid two concurrent payments both consuming the same remaining installment amount.
- Extend cash-ledger RLS to let the authorized loan/collector owner read linked repayment receipts, while preserving admin and creator access.
- Align repayment `SELECT`/`INSERT`/`UPDATE`/`DELETE` policies with loan ownership. Ordinary users should not directly mutate posted repayment rows.
- Ensure the RPC updates `amount_paid`, `outstanding_balance`, installment payment columns, and statuses together or rolls all of them back.

### 3. Service layer

Add repayment types/functions alongside `borrowerLoanService.ts` or in a focused `repaymentService.ts`:

- Fetch a loan's schedule, repayment groups, paid totals, and due/overdue state.
- Preview a proposed allocation using explicit approved rules.
- `recordLoanRepayment(...)` and `reverseLoanRepayment(...)` call the database RPCs and return the receipt/group id.
- Keep Supabase errors visible; make retries reuse the same idempotency/group id.

### 4. Repayment user interface

- Add a prominent `Record payment` action on the loan detail page.
- Provide a focused payment drawer/wizard with amount, paid date, reference, note, installment selection/allocation, and a review step.
- Show due installments first, then future installments, with partial/paid/overdue status and remaining principal/interest.
- Preview allocation and updated balance before final confirmation.
- Add receipt view/print and an activity timeline, including reversal records.
- Add accessible labels, PHP/date formatting, loading/saving states, field validation, no-schedule/no-due states, and a clear insufficient/overpayment error.

### 5. Cash Count integration and reporting

- Keep general collections available for non-loan receipts.
- In the loan payment flow, record one cash ledger `collection` linked to the loan and repayment group, using the loan's assigned collector and actual receipt date.
- Refresh Cash Count totals and ledger immediately after posting or reversal.
- Add filters/reports for collections by date, collector, product, borrower, loan, and payment status; avoid double-counting both the cash ledger and repayment allocation rows.

### 6. Acceptance checks

- Full, partial, and split-across-installments payment flows update the same totals in loan detail, repayment history, installments, and Cash Count.
- Duplicate submit/retry cannot create a second cash receipt or double-apply an installment.
- Concurrent payments cannot over-allocate a schedule row.
- Invalid amounts, mismatched allocation totals, inaccessible loans, and unauthorized reversals are rejected server-side.
- Reversal restores the correct balances and leaves an auditable cash-out and repayment history.
- In-house repayments use the saved monthly schedule; no repayment action rewrites loan terms or installments.
- No in-house penalty is assessed through the seventh day after the due date; after that, one 6% charge is assessed against the unpaid scheduled installment balance, without daily accrual or compounding.
- Daily accounts receive no penalty from this module.

## Scope boundaries

- Do not apply this in-house penalty policy to daily accounts.
- Do not change loan creation, calculator formulas, imports, or historical loan schedules as part of repayment posting.
- Do not use the generic collection form for a loan repayment unless it is updated to call the same atomic repayment workflow.
