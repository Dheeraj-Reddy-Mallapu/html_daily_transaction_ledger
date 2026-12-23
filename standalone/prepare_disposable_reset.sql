-- INTERNAL SOURCE for REINSTALL_LEDGER_DISPOSABLE.sql; do not run separately.
-- For an unused project whose conflicting Ledger data may be replaced.
-- Move old objects to a private schema; do not drop public or touch managed Auth data.
DO $$ BEGIN
 IF to_regnamespace('ledger_setup_backup') IS NOT NULL THEN
  RAISE EXCEPTION 'ledger_setup_backup already exists. Reset was already attempted/completed; inspect it before another reset.';
 END IF;
END $$;
CREATE SCHEMA ledger_setup_backup;
REVOKE ALL ON SCHEMA ledger_setup_backup FROM PUBLIC,anon,authenticated;
CREATE TABLE ledger_setup_backup.object_manifest (
 kind text NOT NULL, object_name text NOT NULL, definition text,
 archived_at timestamptz NOT NULL DEFAULT now()
);

-- Custom signup callbacks may still insert the old public.users shape, causing
-- new Auth signups to fail after replacement. Disable only user-defined callbacks
-- on auth.users whose function is in public; preserve Auth-owned callbacks.
DO $$ DECLARE r record; BEGIN
 FOR r IN
  SELECT t.tgname,pg_get_triggerdef(t.oid) AS definition,t.tgenabled
  FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
  JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE t.tgrelid='auth.users'::regclass AND NOT t.tgisinternal AND n.nspname='public'
 LOOP
  INSERT INTO ledger_setup_backup.object_manifest(kind,object_name,definition)
  VALUES('disabled_auth_callback',r.tgname,r.definition||' -- prior enabled state: '||r.tgenabled::text);
  EXECUTE format('ALTER TABLE auth.users DISABLE TRIGGER %I',r.tgname);
 END LOOP;
END $$;

-- Explicit allowlist: unrelated tables and their records are not moved or dropped.
-- Foreign keys/views outside this list retain their reference to the archived OID.
DO $$ DECLARE r record; BEGIN
 FOR r IN
  SELECT c.relname,c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relname=ANY(ARRAY[
   'schools','users','app_access','categories','tags','students','transactions',
   'transaction_revisions','activity_history','user_profiles','fee_structures',
   'fee_payments','student_fee_assignments','faculty','faculty_expense_categories',
   'faculty_expense_payments','academic_import_batches','academic_enrollments',
   'academic_import_assessments','academic_historical_payments','academic_import_changes',
   'student_section_enrollments','faculty_salary_register','faculty_monthly_salary_report',
   'faculty_department_expense_report','faculty_dashboard_summary'
  ]) ORDER BY c.relname
 LOOP
  IF r.relkind NOT IN ('r','p','v','m') THEN
   RAISE EXCEPTION 'Unexpected object type for public.%; reset rolled back',r.relname;
  END IF;
  INSERT INTO ledger_setup_backup.object_manifest(kind,object_name) VALUES('relation','public.'||r.relname);
  EXECUTE format('ALTER %s public.%I SET SCHEMA ledger_setup_backup',
   CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' ELSE 'TABLE' END,r.relname);
 END LOOP;
END $$;

-- Table-owned serial sequences move automatically; handle only known orphaned
-- Ledger sequences that could otherwise collide with fresh SERIAL/defaults.
DO $$ DECLARE r record; BEGIN
 FOR r IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind='S' AND c.relname=ANY(ARRAY[
   'transactions_id_seq','categories_id_seq','tags_id_seq','fee_structures_id_seq',
   'student_fee_assignments_id_seq','fee_payments_id_seq','academic_import_changes_change_order_seq'
  ])
 LOOP
  INSERT INTO ledger_setup_backup.object_manifest(kind,object_name) VALUES('sequence','public.'||r.relname);
  EXECUTE format('ALTER SEQUENCE public.%I SET SCHEMA ledger_setup_backup',r.relname);
 END LOOP;
END $$;

-- All overloads of Ledger functions are moved to avoid old return-type conflicts.
DO $$ DECLARE r record; BEGIN
 FOR r IN
  SELECT p.oid,p.proname,pg_get_function_identity_arguments(p.oid) AS arguments,
   pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public' AND p.prokind='f' AND p.proname=ANY(ARRAY[
   'ledger_school_id','has_ledger_access','is_ledger_accountant','is_ledger_principal',
   'is_ledger_admin','is_ledger_reader','set_ledger_context','protect_ledger_activity_history',
   'validate_faculty_payment_context','set_faculty_context','set_faculty_category_context',
   'sync_fee_assignment_student_context','pay_faculty_salary','record_student_fee_payment',
   'record_faculty_expense','import_academic_workbook','import_academic_workbook_core',
   'academic_import_record_key','guard_deleted_academic_import','academic_import_snapshot',
   'list_academic_imports','delete_academic_imports','section_roll_key',
   'student_section_enrollment_fill','student_section_follow_admission','save_student_section_enrollment'
  ]) ORDER BY p.proname,p.oid
 LOOP
  INSERT INTO ledger_setup_backup.object_manifest(kind,object_name,definition)
  VALUES('function','public.'||r.proname||'('||r.arguments||')',r.definition);
  EXECUTE format('ALTER FUNCTION public.%I(%s) SET SCHEMA ledger_setup_backup',r.proname,r.arguments);
 END LOOP;
END $$;

-- Remove policies with names created by this repo so reinstallation can create
-- its private receipts policies. Never delete stored files or bucket records.
DROP POLICY IF EXISTS "Select receipts" ON storage.objects;
DROP POLICY IF EXISTS "Insert receipts" ON storage.objects;
DROP POLICY IF EXISTS "Update receipts" ON storage.objects;
DROP POLICY IF EXISTS "Delete receipts" ON storage.objects;
DROP POLICY IF EXISTS standalone_receipts_read ON storage.objects;
DROP POLICY IF EXISTS standalone_receipts_insert ON storage.objects;
DROP POLICY IF EXISTS standalone_receipts_update ON storage.objects;
DROP POLICY IF EXISTS standalone_receipts_delete ON storage.objects;
-- Any other custom Storage policy is retained and must be reviewed separately.
