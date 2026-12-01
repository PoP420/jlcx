Jamo NH Supabase import bundle

Import order
1. 01_borrowers.csv into public.borrowers
2. Replace REPLACE_WITH_AUTH_USER_UUID in the created_by column with the UUID of the signed-in staff/admin profile, then import borrowers.
3. 02_loans.csv into public.loans. It contains the generated borrower_id values matching 01_borrowers.csv.

The UUID id values are generated and stable for the source rows in this bundle. Keep them during import. Blank source_loan_code means the original row had no source loan code; each loan still has an id and a source_import_key.

The source contains 119 loan snapshots and 113 distinct borrowers. It has aggregate payment fields (amount_paid, total_paid, principal_paid, interest_paid, etc.) but no event-level repayment rows or payment dates. These totals are stored on public.loans. No loan_repayments CSV is created because inventing transactions or dates would corrupt the repayment history. If you have a separate repayment ledger, it can be split into public.loan_repayments with generated IDs after matching each entry to a loan.

Use the Supabase table import on each CSV in the order above. Confirm the borrower import completed before importing loans so every borrower_id foreign key resolves. The borrowers table requires created_by to reference an existing public.profiles.id; replace the marker with that real profile UUID before importing.

Loan CSV data types
02_loans.csv now uses UUID values for id/reference columns, ISO dates (YYYY-MM-DD), two-decimal numeric values, whole-number integer fields, explicit true/false booleans, and blank cells for nullable fields. Required numeric fields use 0.00 where no source value existed. The source had one contract_months value of 5.5 (source row 36); it was rounded to 6 because public.loans.contract_months is an integer. Loan phone values are kept in sync with the borrower CSV.
