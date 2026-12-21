-- Let public.app_access hold Library Tracker rows: app 'library', roles 'librarian' and 'admin'.
-- Run on a shared school project (Ledger + Teacher Diary + Library). One transaction, re-runnable.
-- Changes only the two check constraints: the old lists plus 'library' and 'librarian'.
-- No data changes, no grants, no helper changes. Every Ledger helper still requires app_name = 'ledger',
-- so a library row never gives Ledger access.
-- Not for INSTALL_LEDGER_STANDALONE.sql projects: their checks allow only 'ledger' on purpose.
BEGIN;
ALTER TABLE public.app_access
 DROP CONSTRAINT IF EXISTS app_access_app_name_check,
 ADD CONSTRAINT app_access_app_name_check
  CHECK (app_name = ANY (ARRAY['ledger','diary','teacher','teacher_diary','library']));
ALTER TABLE public.app_access
 DROP CONSTRAINT IF EXISTS app_access_app_role_check,
 ADD CONSTRAINT app_access_app_role_check
  CHECK (app_role = ANY (ARRAY['teacher','accountant','principal','admin','super_admin','librarian']));
COMMIT;
