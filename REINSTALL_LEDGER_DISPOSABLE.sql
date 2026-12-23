-- GENERATED: node scripts/build_standalone_installer.cjs
-- UNUSED PROJECT RESET: archive conflicting Ledger objects, then install fresh Ledger atomically.
-- Existing public Ledger data is NOT migrated. Auth accounts, files and unrelated tables are retained.
BEGIN;

-- Source: standalone/prepare_disposable_reset.sql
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


-- Source: standalone/00_bootstrap.sql
-- Ledger-only foundation. Requires a fresh managed Supabase project.

DO $$ BEGIN
 IF to_regclass('public.schools') IS NOT NULL OR to_regclass('public.users') IS NOT NULL
    OR to_regclass('public.app_access') IS NOT NULL OR to_regclass('public.transactions') IS NOT NULL
    OR to_regclass('public.students') IS NOT NULL THEN
  RAISE EXCEPTION 'Fresh-project installer only: application tables already exist. No data has been changed.';
 END IF;
END $$;
CREATE TABLE public.schools (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.schools(name) VALUES ('Ledger Development School');
CREATE TABLE public.users (
 id uuid PRIMARY KEY REFERENCES auth.users(id), school_id uuid NOT NULL REFERENCES public.schools(id),
 email text UNIQUE NOT NULL, name text NOT NULL DEFAULT '', role text NOT NULL DEFAULT 'teacher'
 CHECK(role IN ('teacher','accountant','principal','admin','super_admin')),
 created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.app_access (
 user_id uuid NOT NULL REFERENCES public.users(id), school_id uuid NOT NULL REFERENCES public.schools(id),
 app_name text NOT NULL CHECK(app_name = 'ledger'),
 app_role text NOT NULL CHECK(app_role IN ('accountant','principal','admin','super_admin')),
 is_active boolean NOT NULL DEFAULT true, updated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(user_id,school_id,app_name)
);
ALTER TABLE public.schools ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_access ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.schools,public.users,public.app_access FROM PUBLIC,anon,authenticated;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT ON public.schools,public.users,public.app_access TO authenticated;
CREATE POLICY standalone_school_read ON public.schools FOR SELECT TO authenticated
 USING(EXISTS(SELECT 1 FROM public.app_access a WHERE a.user_id=auth.uid() AND a.school_id=schools.id AND a.is_active));
CREATE POLICY standalone_user_self_read ON public.users FOR SELECT TO authenticated USING(id=auth.uid());
CREATE POLICY standalone_access_self_read ON public.app_access FOR SELECT TO authenticated USING(user_id=auth.uid());
-- No public role assignment or automatic signup-to-accountant trigger.


-- Source: migrations.sql
-- 1. Create categories table
CREATE TABLE IF NOT EXISTS categories (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL,
    parent_id INTEGER REFERENCES categories(id) ON DELETE CASCADE,
    type TEXT CHECK (type IN ('income', 'expense', 'all')),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    UNIQUE (name, parent_id)
);

-- 2. Create tags table
CREATE TABLE IF NOT EXISTS tags (
    id SERIAL PRIMARY KEY,
    name TEXT UNIQUE NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 3. Create students table (for CSV import)
CREATE TABLE IF NOT EXISTS students (
    admission_number TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    roll_number TEXT,
    class TEXT,
    section TEXT,
    father_name TEXT,
    phone TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 3.5. Create transactions table
CREATE TABLE IF NOT EXISTS transactions (
    id INTEGER PRIMARY KEY,
    type TEXT NOT NULL CHECK (type IN ('income', 'expense')),
    date DATE NOT NULL,
    reference TEXT,
    particulars TEXT,
    amount NUMERIC NOT NULL,
    head TEXT,
    main_category TEXT,
    sub_category TEXT,
    tags TEXT[] DEFAULT '{}',
    created_by TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_by TEXT,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    deleted_by TEXT,
    is_deleted BOOLEAN DEFAULT FALSE,
    bank_amount NUMERIC DEFAULT 0,
    cheque_count INTEGER DEFAULT 0,
    attachments JSONB DEFAULT '[]'::jsonb
);

-- 4. Alter transactions table (non-destructive)
-- Add columns if they do not exist
ALTER TABLE transactions 
ADD COLUMN IF NOT EXISTS main_category TEXT,
ADD COLUMN IF NOT EXISTS sub_category TEXT,
ADD COLUMN IF NOT EXISTS tags TEXT[] DEFAULT '{}',
ADD COLUMN IF NOT EXISTS created_by TEXT,
ADD COLUMN IF NOT EXISTS created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
ADD COLUMN IF NOT EXISTS updated_by TEXT,
ADD COLUMN IF NOT EXISTS updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
ADD COLUMN IF NOT EXISTS deleted_by TEXT,
ADD COLUMN IF NOT EXISTS is_deleted BOOLEAN DEFAULT FALSE,
ADD COLUMN IF NOT EXISTS bank_amount NUMERIC DEFAULT 0,
ADD COLUMN IF NOT EXISTS cheque_count INTEGER DEFAULT 0,
ADD COLUMN IF NOT EXISTS attachments JSONB DEFAULT '[]'::jsonb;

-- 4.5. Alter students table (non-destructive)
ALTER TABLE students 
ADD COLUMN IF NOT EXISTS class TEXT,
ADD COLUMN IF NOT EXISTS section TEXT,
ADD COLUMN IF NOT EXISTS father_name TEXT,
ADD COLUMN IF NOT EXISTS phone TEXT;

-- 5. Create transaction_revisions table for audit history
CREATE TABLE IF NOT EXISTS transaction_revisions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id INTEGER NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('CREATE', 'UPDATE', 'DELETE', 'RESTORE')),
    old_values JSONB,
    new_values JSONB,
    created_by TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 6. Add indexes for performance
CREATE INDEX IF NOT EXISTS idx_transactions_is_deleted ON transactions(is_deleted);
CREATE INDEX IF NOT EXISTS idx_transactions_main_category ON transactions(main_category);
CREATE INDEX IF NOT EXISTS idx_transactions_sub_category ON transactions(sub_category);
CREATE INDEX IF NOT EXISTS idx_revisions_transaction_id ON transaction_revisions(transaction_id);
CREATE INDEX IF NOT EXISTS idx_students_search ON students(name, admission_number, roll_number);

-- 7. Create activity_history table for audit logs
CREATE TABLE IF NOT EXISTS activity_history (
    id UUID PRIMARY KEY,
    timestamp TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    date DATE NOT NULL,
    time TEXT NOT NULL,
    user_name TEXT,
    user_email TEXT,
    firebase_uid TEXT,
    activity_type TEXT NOT NULL,
    transaction_id INTEGER,
    description TEXT,
    device_status TEXT NOT NULL,
    sync_status TEXT DEFAULT 'synced'
);

CREATE INDEX IF NOT EXISTS idx_activity_timestamp ON activity_history(timestamp);
CREATE INDEX IF NOT EXISTS idx_activity_user_email ON activity_history(user_email);
CREATE INDEX IF NOT EXISTS idx_activity_type ON activity_history(activity_type);

-- 8. Create user_profiles table for user details
CREATE TABLE IF NOT EXISTS user_profiles (
    email TEXT PRIMARY KEY,
    full_name TEXT NOT NULL,
    profession TEXT NOT NULL,
    firebase_uid TEXT,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 9. Setup Storage Bucket and Policies for receipts
INSERT INTO storage.buckets (id, name, public)
VALUES ('receipts', 'receipts', true)
ON CONFLICT (id) DO NOTHING;

-- Drop existing policies to avoid conflicts
DROP POLICY IF EXISTS "Select receipts" ON storage.objects;
DROP POLICY IF EXISTS "Insert receipts" ON storage.objects;
DROP POLICY IF EXISTS "Update receipts" ON storage.objects;
DROP POLICY IF EXISTS "Delete receipts" ON storage.objects;

-- Create policies for anon and authenticated users on receipts bucket
CREATE POLICY "Select receipts" ON storage.objects FOR SELECT TO anon, authenticated USING (bucket_id = 'receipts');
CREATE POLICY "Insert receipts" ON storage.objects FOR INSERT TO anon, authenticated WITH CHECK (bucket_id = 'receipts');
CREATE POLICY "Update receipts" ON storage.objects FOR UPDATE TO anon, authenticated USING (bucket_id = 'receipts') WITH CHECK (bucket_id = 'receipts');
CREATE POLICY "Delete receipts" ON storage.objects FOR DELETE TO anon, authenticated USING (bucket_id = 'receipts');

-- 10. Verification Queries (run these manually to verify setup)
-- SELECT * FROM storage.buckets;
-- SELECT * FROM pg_policies WHERE schemaname = 'storage';

-- 11. Enable Row Level Security (RLS) and set up policies

-- Enable RLS on all tables
ALTER TABLE categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE tags ENABLE ROW LEVEL SECURITY;
ALTER TABLE students ENABLE ROW LEVEL SECURITY;
ALTER TABLE transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE transaction_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE activity_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_profiles ENABLE ROW LEVEL SECURITY;

-- Drop existing policies if any to ensure idempotency
DROP POLICY IF EXISTS "Select categories" ON categories;
DROP POLICY IF EXISTS "Insert categories" ON categories;
DROP POLICY IF EXISTS "Delete categories" ON categories;

DROP POLICY IF EXISTS "Select tags" ON tags;
DROP POLICY IF EXISTS "Insert tags" ON tags;
DROP POLICY IF EXISTS "Delete tags" ON tags;

DROP POLICY IF EXISTS "Select students" ON students;
DROP POLICY IF EXISTS "Insert students" ON students;
DROP POLICY IF EXISTS "Update students" ON students;
DROP POLICY IF EXISTS "Delete students" ON students;

DROP POLICY IF EXISTS "Select transactions" ON transactions;
DROP POLICY IF EXISTS "Insert transactions" ON transactions;
DROP POLICY IF EXISTS "Update transactions" ON transactions;
DROP POLICY IF EXISTS "Delete transactions" ON transactions;

DROP POLICY IF EXISTS "Select revisions" ON transaction_revisions;
DROP POLICY IF EXISTS "Insert revisions" ON transaction_revisions;

DROP POLICY IF EXISTS "Select activities" ON activity_history;
DROP POLICY IF EXISTS "Insert activities" ON activity_history;

DROP POLICY IF EXISTS "Select profiles" ON user_profiles;
DROP POLICY IF EXISTS "Insert profiles" ON user_profiles;
DROP POLICY IF EXISTS "Update profiles" ON user_profiles;

-- Create policies for categories (SELECT, INSERT, DELETE)
CREATE POLICY "Select categories" ON categories FOR SELECT TO anon USING (true);
CREATE POLICY "Insert categories" ON categories FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "Delete categories" ON categories FOR DELETE TO anon USING (true);

-- Create policies for tags (SELECT, INSERT, DELETE)
CREATE POLICY "Select tags" ON tags FOR SELECT TO anon USING (true);
CREATE POLICY "Insert tags" ON tags FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "Delete tags" ON tags FOR DELETE TO anon USING (true);

-- Create policies for students (SELECT, INSERT, UPDATE, DELETE)
CREATE POLICY "Select students" ON students FOR SELECT TO anon USING (true);
CREATE POLICY "Insert students" ON students FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "Update students" ON students FOR UPDATE TO anon USING (true) WITH CHECK (true);
CREATE POLICY "Delete students" ON students FOR DELETE TO anon USING (true);

-- Create policies for transactions (SELECT, INSERT, UPDATE, DELETE)
CREATE POLICY "Select transactions" ON transactions FOR SELECT TO anon USING (true);
CREATE POLICY "Insert transactions" ON transactions FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "Update transactions" ON transactions FOR UPDATE TO anon USING (true) WITH CHECK (true);
CREATE POLICY "Delete transactions" ON transactions FOR DELETE TO anon USING (true);

-- Create policies for transaction_revisions (SELECT, INSERT)
CREATE POLICY "Select revisions" ON transaction_revisions FOR SELECT TO anon USING (true);
CREATE POLICY "Insert revisions" ON transaction_revisions FOR INSERT TO anon WITH CHECK (true);

-- Create policies for activity_history (SELECT, INSERT)
CREATE POLICY "Select activities" ON activity_history FOR SELECT TO anon USING (true);
CREATE POLICY "Insert activities" ON activity_history FOR INSERT TO anon WITH CHECK (true);

-- Create policies for user_profiles (SELECT, INSERT, UPDATE)
CREATE POLICY "Select profiles" ON user_profiles FOR SELECT TO anon USING (true);
CREATE POLICY "Insert profiles" ON user_profiles FOR INSERT TO anon WITH CHECK (true);
CREATE POLICY "Update profiles" ON user_profiles FOR UPDATE TO anon USING (true) WITH CHECK (true);



-- Source: migrations_fees.sql
-- Migration for School Accountant Fee Management Module

-- 1. Create fee_structures table (deprecated, kept for backward compatibility)
CREATE TABLE IF NOT EXISTS fee_structures (
    id SERIAL PRIMARY KEY,
    academic_year TEXT NOT NULL,
    class TEXT NOT NULL,
    fee_type TEXT NOT NULL,
    amount NUMERIC NOT NULL,
    frequency TEXT NOT NULL CHECK (frequency IN ('Monthly', 'Yearly', 'One-Time')),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    UNIQUE (academic_year, class, fee_type)
);

-- 2. Create fee_payments table
CREATE TABLE IF NOT EXISTS fee_payments (
    transaction_id INTEGER PRIMARY KEY REFERENCES transactions(id) ON DELETE CASCADE,
    student_admission_number TEXT NOT NULL REFERENCES students(admission_number) ON DELETE CASCADE,
    academic_year TEXT NOT NULL,
    fee_month TEXT NOT NULL,
    fee_type TEXT NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- 3. Create student_fee_assignments table (new)
CREATE TABLE IF NOT EXISTS student_fee_assignments (
    id SERIAL PRIMARY KEY,
    student_id TEXT NOT NULL REFERENCES students(admission_number) ON DELETE CASCADE,
    academic_year TEXT NOT NULL,
    fee_category_id INTEGER NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
    assigned_amount NUMERIC NOT NULL,
    remarks TEXT DEFAULT '',
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    UNIQUE (student_id, academic_year, fee_category_id)
);

-- 4. Alter categories table to support frequency dynamically
ALTER TABLE categories ADD COLUMN IF NOT EXISTS frequency TEXT DEFAULT 'Yearly' CHECK (frequency IN ('Monthly', 'Yearly', 'One-Time'));

-- 5. Create indexes for quick fee calculation queries
CREATE INDEX IF NOT EXISTS idx_fee_structures_class_year ON fee_structures(class, academic_year);
CREATE INDEX IF NOT EXISTS idx_fee_payments_student_year ON fee_payments(student_admission_number, academic_year);
CREATE INDEX IF NOT EXISTS idx_fee_payments_month ON fee_payments(fee_month);
CREATE INDEX IF NOT EXISTS idx_student_fee_assignments_lookup ON student_fee_assignments(student_id, academic_year);

-- 6. Enable Row Level Security (RLS)
ALTER TABLE fee_structures ENABLE ROW LEVEL SECURITY;
ALTER TABLE fee_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE student_fee_assignments ENABLE ROW LEVEL SECURITY;

-- 7. Drop existing policies if they exist (idempotent setup)
DROP POLICY IF EXISTS "Public fee_structures" ON fee_structures;
DROP POLICY IF EXISTS "Public fee_payments" ON fee_payments;
DROP POLICY IF EXISTS "Public student_fee_assignments" ON student_fee_assignments;

-- 8. Create permissive policies for anonymous access (matches other tables in the project)
CREATE POLICY "Public fee_structures" ON fee_structures FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "Public fee_payments" ON fee_payments FOR ALL TO anon USING (true) WITH CHECK (true);
CREATE POLICY "Public student_fee_assignments" ON student_fee_assignments FOR ALL TO anon USING (true) WITH CHECK (true);


-- Source: 01_phase3_ledger_preflight_single_school.sql
-- =============================================================================
-- PRAGAMENT PHASE 3 PRE-FLIGHT
-- Single school + shared Supabase for Teacher Diary and Ledger
-- =============================================================================
-- PURPOSE
--   Validate the shared Supabase database before applying the Ledger RLS migration.
--
-- DESIGN
--   * One Supabase project
--   * One current school
--   * Diary and Ledger share Auth/users/school/app_access
--   * Ledger authorization is controlled by app_access(app_name='ledger')
--   * No multi-school inference is required
--
-- FAIL-CLOSED:
--   Any violation raises an exception and aborts this script.
-- =============================================================================

DO $$
DECLARE
  v_school_count integer;
  v_ledger_school_count integer;
  v_bad integer;
  v_table text;
  v_required text[] := ARRAY[
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'fee_payments',
    'student_fee_assignments',
    'user_profiles'
  ];
BEGIN
  SELECT count(*) INTO v_school_count FROM public.schools;

  IF v_school_count <> 1 THEN
    RAISE EXCEPTION
      'PREFLIGHT FAILED: expected exactly one school in this shared Supabase project; found %.',
      v_school_count;
  END IF;

  SELECT count(DISTINCT school_id)
  INTO v_ledger_school_count
  FROM public.app_access
  WHERE app_name = 'ledger'
    AND is_active = true
    AND school_id IS NOT NULL;

  IF v_ledger_school_count > 1 THEN
    RAISE EXCEPTION
      'PREFLIGHT FAILED: active Ledger access references more than one school (%).',
      v_ledger_school_count;
  END IF;

  FOREACH v_table IN ARRAY v_required LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM information_schema.tables
      WHERE table_schema = 'public'
        AND table_name = v_table
    ) THEN
      RAISE EXCEPTION 'PREFLIGHT FAILED: required Ledger table public.% is missing.', v_table;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- Legacy schema sanity
-- The migration itself adds school_id where it is missing, so preflight only
-- requires the business tables and validates any already-present ownership data.
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_school uuid;
  v_bad integer;
BEGIN
  SELECT id INTO v_school FROM public.schools LIMIT 1;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='transactions'
      AND column_name='school_id'
  ) THEN
    SELECT count(*) INTO v_bad
    FROM public.transactions
    WHERE school_id IS NULL OR school_id <> v_school;

    IF v_bad > 0 THEN
      RAISE EXCEPTION
        'PREFLIGHT FAILED: existing transactions contain % NULL/wrong school_id values.',
        v_bad;
    END IF;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public'
      AND table_name='fee_payments'
      AND column_name='school_id'
  ) THEN
    SELECT count(*) INTO v_bad
    FROM public.fee_payments
    WHERE school_id IS NULL OR school_id <> v_school;

    IF v_bad > 0 THEN
      RAISE EXCEPTION
        'PREFLIGHT FAILED: existing fee_payments contain % NULL/wrong school_id values.',
        v_bad;
    END IF;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- No permissive legacy policies
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_bad integer;
BEGIN
  SELECT count(*)
  INTO v_bad
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN (
      'transactions',
      'transaction_revisions',
      'categories',
      'tags',
      'activity_history',
      'fee_structures',
      'fee_payments',
      'student_fee_assignments',
      'user_profiles'
    )
    AND (
      lower(coalesce(qual, '')) = 'true'
      OR lower(coalesce(with_check, '')) = 'true'
      OR lower(coalesce(qual, '')) LIKE '%true%'
      OR lower(coalesce(with_check, '')) LIKE '%true%'
      OR lower(coalesce(roles::text, '')) LIKE '%anon%'
      OR lower(coalesce(roles::text, '')) LIKE '%public%'
    );

  IF v_bad > 0 THEN
    RAISE WARNING
      'PREFLIGHT WARNING: % permissive/anon/public Ledger policies detected. The upcoming migration script will DROP these.',
      v_bad;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Existing ownership columns, where already present, must agree with the sole
-- school. Legacy tables without school_id are intentionally handled by migration.
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_school uuid;
  v_table text;
  v_bad integer;
BEGIN
  SELECT id INTO v_school FROM public.schools LIMIT 1;

  FOREACH v_table IN ARRAY ARRAY[
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'fee_payments',
    'student_fee_assignments'
  ] LOOP
    IF EXISTS (
      SELECT 1
      FROM information_schema.columns
      WHERE table_schema='public'
        AND table_name=v_table
        AND column_name='school_id'
    ) THEN
      EXECUTE format(
        'SELECT count(*) FROM public.%I WHERE school_id IS NULL OR school_id <> $1',
        v_table
      ) INTO v_bad USING v_school;

      IF v_bad > 0 THEN
        RAISE EXCEPTION
          'PREFLIGHT FAILED: public.% contains % rows with NULL/wrong school_id.',
          v_table, v_bad;
      END IF;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- Referential sanity
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_bad integer;
BEGIN
  SELECT count(*) INTO v_bad
  FROM public.transaction_revisions r
  LEFT JOIN public.transactions t ON t.id = r.transaction_id
  WHERE t.id IS NULL;

  IF v_bad > 0 THEN
    RAISE EXCEPTION 'PREFLIGHT FAILED: % orphan transaction_revisions.', v_bad;
  END IF;

  SELECT count(*) INTO v_bad
  FROM public.fee_payments p
  LEFT JOIN public.transactions t ON t.id = p.transaction_id
  WHERE t.id IS NULL;

  IF v_bad > 0 THEN
    RAISE EXCEPTION 'PREFLIGHT FAILED: % fee_payments reference missing transactions.', v_bad;
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='transactions' AND column_name='school_id'
  ) AND EXISTS (
    SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='fee_payments' AND column_name='school_id'
  ) THEN
    EXECUTE 'SELECT count(*) FROM public.transactions t JOIN public.fee_payments p ON p.transaction_id = t.id WHERE t.school_id IS DISTINCT FROM p.school_id' INTO v_bad;
    IF v_bad > 0 THEN
      RAISE EXCEPTION
        'PREFLIGHT FAILED: % transaction/fee_payment school ownership conflicts.',
        v_bad;
    END IF;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Active Ledger access must belong to the sole school.
-- Teacher-only access must not be reused as Ledger access.
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_school uuid;
  v_bad integer;
BEGIN
  SELECT id INTO v_school FROM public.schools LIMIT 1;

  SELECT count(*)
  INTO v_bad
  FROM public.app_access
  WHERE app_name = 'ledger'
    AND is_active = true
    AND (
      school_id IS DISTINCT FROM v_school
      OR school_id IS NULL
    );

  IF v_bad > 0 THEN
    RAISE EXCEPTION
      'PREFLIGHT FAILED: % active Ledger access rows are not bound to the sole school.',
      v_bad;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Grants must not expose Ledger tables to anon/public.
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_bad integer;
BEGIN
  SELECT count(*)
  INTO v_bad
  FROM information_schema.role_table_grants
  WHERE table_schema = 'public'
    AND table_name IN (
      'transactions',
      'transaction_revisions',
      'categories',
      'tags',
      'activity_history',
      'fee_structures',
      'fee_payments',
      'student_fee_assignments',
      'user_profiles'
    )
    AND grantee IN ('anon', 'public');

  IF v_bad > 0 THEN
    RAISE WARNING
      'PREFLIGHT WARNING: % anon/public Ledger table grants detected. The upcoming migration script will REVOKE these.',
      v_bad;
  END IF;
END $$;

SELECT 'PREFLIGHT PASSED: one school / shared Supabase Ledger baseline is valid.' AS result;


-- Source: 02_phase3_ledger_migration_single_school.sql
-- =============================================================================
-- PRAGAMENT PHASE 3 LEDGER RLS
-- Single school + shared Supabase with Teacher Diary
-- =============================================================================
-- BUSINESS MODEL
--   Accountant: Ledger operational entry/update; no hard delete.
--   Principal: Ledger supervision/read/audit; no normal operational writes.
--   Teacher-only users: no Ledger access.
--   Inactive Ledger users: no Ledger access.
--
-- IMPORTANT
--   This migration intentionally does NOT implement multi-school inference.
--   school_id is retained for integrity/future expansion, but exactly one school
--   is enforced by this migration.
--
-- NOTE
--   The currently supplied Ledger schema does not expose a faculty-salary table.
--   Salary data should receive the same Accountant-write / Principal-read policy
--   once the real table name/schema is supplied.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Require exactly one school
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF (SELECT count(*) FROM public.schools) <> 1 THEN
    RAISE EXCEPTION
      'LEDGER MIGRATION ABORTED: this shared Supabase project must contain exactly one school.';
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. Authoritative role helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.ledger_school_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT id FROM public.schools LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.has_ledger_access()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.app_access a
    WHERE a.user_id = auth.uid()
      AND a.app_name = 'ledger'
      AND a.is_active = true
      AND a.school_id = public.ledger_school_id()
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_accountant()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.app_access a
    WHERE a.user_id = auth.uid()
      AND a.app_name = 'ledger'
      AND a.app_role IN ('accountant', 'principal')
      AND a.is_active = true
      AND a.school_id = public.ledger_school_id()
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_principal()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.app_access a
    WHERE a.user_id = auth.uid()
      AND a.app_name = 'ledger'
      AND a.app_role = 'principal'
      AND a.is_active = true
      AND a.school_id = public.ledger_school_id()
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.app_access a
    WHERE a.user_id = auth.uid()
      AND a.app_name = 'ledger'
      AND a.app_role IN ('admin', 'super_admin')
      AND a.is_active = true
      AND a.school_id = public.ledger_school_id()
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_reader()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.is_ledger_accountant()
      OR public.is_ledger_principal()
      OR public.is_ledger_admin();
$$;

REVOKE EXECUTE ON FUNCTION public.ledger_school_id() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.has_ledger_access() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.is_ledger_accountant() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.is_ledger_principal() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.is_ledger_admin() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.is_ledger_reader() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.ledger_school_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_ledger_access() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_accountant() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_principal() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_reader() TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Ownership columns
-- ---------------------------------------------------------------------------

ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id);

ALTER TABLE public.transaction_revisions
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id);

ALTER TABLE public.categories
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);

ALTER TABLE public.tags
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);

ALTER TABLE public.activity_history
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id);

ALTER TABLE public.fee_payments
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);

ALTER TABLE public.student_fee_assignments
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);

-- ---------------------------------------------------------------------------
-- 4. Single-school backfill
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_school uuid;
BEGIN
  SELECT id INTO v_school FROM public.schools LIMIT 1;

  UPDATE public.transactions
  SET school_id = v_school
  WHERE school_id IS NULL;

  UPDATE public.transactions t
  SET user_id = u.id
  FROM public.users u
  WHERE t.user_id IS NULL
    AND t.created_by = u.email;

  UPDATE public.categories SET school_id = v_school WHERE school_id IS NULL;
  UPDATE public.tags SET school_id = v_school WHERE school_id IS NULL;

  UPDATE public.transaction_revisions r
  SET school_id = t.school_id
  FROM public.transactions t
  WHERE r.school_id IS NULL
    AND r.transaction_id = t.id;

  UPDATE public.transaction_revisions r
  SET user_id = u.id
  FROM public.users u
  WHERE r.user_id IS NULL
    AND r.created_by = u.email;

  UPDATE public.activity_history a
  SET school_id = t.school_id
  FROM public.transactions t
  WHERE a.school_id IS NULL
    AND a.transaction_id = t.id;

  UPDATE public.activity_history a
  SET school_id = v_school
  WHERE a.school_id IS NULL;

  UPDATE public.activity_history a
  SET user_id = u.id
  FROM public.users u
  WHERE a.user_id IS NULL
    AND a.user_email = u.email;

  UPDATE public.fee_payments
  SET school_id = v_school
  WHERE school_id IS NULL;

  UPDATE public.student_fee_assignments
  SET school_id = v_school
  WHERE school_id IS NULL;
END $$;

-- ---------------------------------------------------------------------------
-- 5. Fail if any ownership value is still unresolved
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_table text;
  v_bad integer;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'fee_payments',
    'student_fee_assignments'
  ] LOOP
    EXECUTE format(
      'SELECT count(*) FROM public.%I WHERE school_id IS NULL OR school_id <> public.ledger_school_id()',
      v_table
    ) INTO v_bad;

    IF v_bad > 0 THEN
      RAISE EXCEPTION
        'LEDGER MIGRATION ABORTED: public.% still contains % NULL/wrong-school rows.',
        v_table, v_bad;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 6. Referential protection
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  ALTER TABLE public.categories
    DROP CONSTRAINT IF EXISTS categories_parent_id_fkey;

  ALTER TABLE public.categories
    ADD CONSTRAINT categories_parent_id_fkey
    FOREIGN KEY (parent_id)
    REFERENCES public.categories(id)
    ON DELETE RESTRICT;

  ALTER TABLE public.transactions
    DROP CONSTRAINT IF EXISTS uq_transactions_id_school;

  ALTER TABLE public.transactions
    ADD CONSTRAINT uq_transactions_id_school UNIQUE (id, school_id);

  ALTER TABLE public.transaction_revisions
    DROP CONSTRAINT IF EXISTS fk_revisions_tx_school;

  ALTER TABLE public.transaction_revisions
    ADD CONSTRAINT fk_revisions_tx_school
    FOREIGN KEY (transaction_id, school_id)
    REFERENCES public.transactions(id, school_id)
    ON DELETE RESTRICT;

  ALTER TABLE public.fee_payments
    DROP CONSTRAINT IF EXISTS fk_fee_payments_tx_school;

  ALTER TABLE public.fee_payments
    ADD CONSTRAINT fk_fee_payments_tx_school
    FOREIGN KEY (transaction_id, school_id)
    REFERENCES public.transactions(id, school_id)
    ON DELETE RESTRICT;
END $$;

ALTER TABLE public.transactions ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.transaction_revisions ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.categories ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.tags ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.activity_history ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.fee_payments ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.student_fee_assignments ALTER COLUMN school_id SET NOT NULL;

-- ---------------------------------------------------------------------------
-- 7. Auto-bind new rows to the sole school and current authenticated user
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_ledger_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Ledger writes require an authenticated user.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: caller has no active Ledger access.';
  END IF;

  IF NEW.school_id IS NULL THEN
    NEW.school_id := public.ledger_school_id();
  ELSIF NEW.school_id <> public.ledger_school_id() THEN
    RAISE EXCEPTION 'LEDGER_SCHOOL_MISMATCH: school_id must belong to the current Ledger school.';
  END IF;

  IF TG_TABLE_NAME IN ('transactions','transaction_revisions','activity_history') THEN
    IF NEW.user_id IS NULL THEN
      NEW.user_id := auth.uid();
    ELSIF NEW.user_id <> auth.uid() AND NOT public.is_ledger_admin() THEN
      RAISE EXCEPTION 'LEDGER_IDENTITY_SPOOFING: user_id cannot be another user.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.set_ledger_context() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_ledger_context() TO authenticated;

DROP TRIGGER IF EXISTS trg_transactions_ledger_context ON public.transactions;
CREATE TRIGGER trg_transactions_ledger_context
BEFORE INSERT OR UPDATE ON public.transactions
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_revisions_ledger_context ON public.transaction_revisions;
CREATE TRIGGER trg_revisions_ledger_context
BEFORE INSERT OR UPDATE ON public.transaction_revisions
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_activity_ledger_context ON public.activity_history;
CREATE TRIGGER trg_activity_ledger_context
BEFORE INSERT ON public.activity_history
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_fee_payments_ledger_context ON public.fee_payments;
CREATE TRIGGER trg_fee_payments_ledger_context
BEFORE INSERT OR UPDATE ON public.fee_payments
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_fee_assignments_ledger_context ON public.student_fee_assignments;
CREATE TRIGGER trg_fee_assignments_ledger_context
BEFORE INSERT OR UPDATE ON public.student_fee_assignments
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_categories_ledger_context ON public.categories;
CREATE TRIGGER trg_categories_ledger_context
BEFORE INSERT OR UPDATE ON public.categories
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

DROP TRIGGER IF EXISTS trg_tags_ledger_context ON public.tags;
CREATE TRIGGER trg_tags_ledger_context
BEFORE INSERT OR UPDATE ON public.tags
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

-- ---------------------------------------------------------------------------
-- 8. Activity history is append-only
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.protect_ledger_activity_history()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION
    'LEDGER_AUDIT_APPEND_ONLY: activity_history cannot be updated or deleted.';
END;
$$;

REVOKE EXECUTE ON FUNCTION public.protect_ledger_activity_history() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.protect_ledger_activity_history() TO authenticated;

DROP TRIGGER IF EXISTS trg_protect_ledger_activity_history ON public.activity_history;
CREATE TRIGGER trg_protect_ledger_activity_history
BEFORE UPDATE OR DELETE ON public.activity_history
FOR EACH ROW EXECUTE FUNCTION public.protect_ledger_activity_history();

-- ---------------------------------------------------------------------------
-- 9. Replace all Ledger RLS policies
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  p record;
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'fee_structures',
    'fee_payments',
    'student_fee_assignments',
    'user_profiles'
  ] LOOP
    IF to_regclass('public.' || t) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
      EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', t);

      FOR p IN
        SELECT policyname
        FROM pg_policies
        WHERE schemaname = 'public' AND tablename = t
      LOOP
        EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', p.policyname, t);
      END LOOP;
    END IF;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 10. Transactions
--     Accountant = read/write
--     Principal = read only
--     Admin = controlled exception
--     Nobody gets normal hard delete
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_transactions_select
ON public.transactions
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

CREATE POLICY ledger_transactions_insert
ON public.transactions
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

CREATE POLICY ledger_transactions_update
ON public.transactions
FOR UPDATE TO authenticated
USING (public.is_ledger_accountant() OR public.is_ledger_admin())
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

-- Deliberately NO DELETE policy.

-- ---------------------------------------------------------------------------
-- 11. Fee payments
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_fee_payments_select
ON public.fee_payments
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

CREATE POLICY ledger_fee_payments_insert
ON public.fee_payments
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

CREATE POLICY ledger_fee_payments_update
ON public.fee_payments
FOR UPDATE TO authenticated
USING (public.is_ledger_accountant() OR public.is_ledger_admin())
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

-- Deliberately NO DELETE policy.

-- ---------------------------------------------------------------------------
-- 12. Student fee assignments
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_fee_assignments_select
ON public.student_fee_assignments
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

CREATE POLICY ledger_fee_assignments_insert
ON public.student_fee_assignments
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

CREATE POLICY ledger_fee_assignments_update
ON public.student_fee_assignments
FOR UPDATE TO authenticated
USING (public.is_ledger_accountant() OR public.is_ledger_admin())
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

-- Deliberately NO DELETE policy.

-- ---------------------------------------------------------------------------
-- 13. Revisions
--     Principal can read history; normal revision creation belongs to the
--     operational/accounting workflow.
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_revisions_select
ON public.transaction_revisions
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

CREATE POLICY ledger_revisions_insert
ON public.transaction_revisions
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant() OR public.is_ledger_admin());

-- Deliberately NO DELETE policy.

-- ---------------------------------------------------------------------------
-- 14. Activity history
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_activity_select
ON public.activity_history
FOR SELECT TO authenticated
USING (public.is_ledger_principal() OR public.is_ledger_admin());

CREATE POLICY ledger_activity_insert
ON public.activity_history
FOR INSERT TO authenticated
WITH CHECK (
  (public.is_ledger_accountant() OR public.is_ledger_admin())
  AND user_id = auth.uid()
);

-- No UPDATE/DELETE policies.

-- ---------------------------------------------------------------------------
-- 15. Categories and tags
--     Read for Ledger users. Master-data mutation is an admin-only exception.
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_categories_select
ON public.categories
FOR SELECT TO authenticated
USING (public.has_ledger_access());

CREATE POLICY ledger_categories_insert
ON public.categories
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_admin());

CREATE POLICY ledger_categories_update
ON public.categories
FOR UPDATE TO authenticated
USING (public.is_ledger_admin())
WITH CHECK (public.is_ledger_admin());

CREATE POLICY ledger_categories_delete
ON public.categories
FOR DELETE TO authenticated
USING (public.is_ledger_admin());

CREATE POLICY ledger_tags_select
ON public.tags
FOR SELECT TO authenticated
USING (public.has_ledger_access());

CREATE POLICY ledger_tags_insert
ON public.tags
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_admin());

CREATE POLICY ledger_tags_update
ON public.tags
FOR UPDATE TO authenticated
USING (public.is_ledger_admin())
WITH CHECK (public.is_ledger_admin());

CREATE POLICY ledger_tags_delete
ON public.tags
FOR DELETE TO authenticated
USING (public.is_ledger_admin());

-- ---------------------------------------------------------------------------
-- 16. Fee structures, if present
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF to_regclass('public.fee_structures') IS NOT NULL THEN
    EXECUTE $p$
      ALTER TABLE public.fee_structures
      ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id)
    $p$;

    EXECUTE $p$
      UPDATE public.fee_structures
      SET school_id = public.ledger_school_id()
      WHERE school_id IS NULL
    $p$;

    EXECUTE $p$
      ALTER TABLE public.fee_structures ALTER COLUMN school_id SET NOT NULL
    $p$;

    EXECUTE $p$
      CREATE POLICY ledger_fee_structures_select
      ON public.fee_structures
      FOR SELECT TO authenticated
      USING (public.is_ledger_reader())
    $p$;

    EXECUTE $p$
      CREATE POLICY ledger_fee_structures_insert
      ON public.fee_structures
      FOR INSERT TO authenticated
      WITH CHECK (public.is_ledger_admin())
    $p$;

    EXECUTE $p$
      CREATE POLICY ledger_fee_structures_update
      ON public.fee_structures
      FOR UPDATE TO authenticated
      USING (public.is_ledger_admin())
      WITH CHECK (public.is_ledger_admin())
    $p$;

    EXECUTE $p$
      CREATE POLICY ledger_fee_structures_delete
      ON public.fee_structures
      FOR DELETE TO authenticated
      USING (public.is_ledger_admin())
    $p$;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 17. User profiles
--     Ledger principal/admin may inspect users belonging to the one school.
--     A user may still read/update their own profile.
-- ---------------------------------------------------------------------------

CREATE POLICY ledger_user_profiles_select
ON public.user_profiles
FOR SELECT TO authenticated
USING (
  email = (SELECT email FROM public.users WHERE id = auth.uid())
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
);

CREATE POLICY ledger_user_profiles_update_self
ON public.user_profiles
FOR UPDATE TO authenticated
USING (email = (SELECT email FROM public.users WHERE id = auth.uid()))
WITH CHECK (email = (SELECT email FROM public.users WHERE id = auth.uid()));

CREATE POLICY ledger_user_profiles_insert_self
ON public.user_profiles
FOR INSERT TO authenticated
WITH CHECK (email = (SELECT email FROM public.users WHERE id = auth.uid()));

-- ---------------------------------------------------------------------------
-- 18. Remove direct anon/public access
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'fee_structures',
    'fee_payments',
    'student_fee_assignments',
    'user_profiles'
  ] LOOP
    IF to_regclass('public.' || t) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM anon', t);
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC', t);
    END IF;
  END LOOP;
END $$;

SELECT 'PHASE 3 LEDGER RLS APPLIED: single school / shared Supabase.' AS result;


-- Source: 05_faculty_directory_salary_expenses.sql
-- =============================================================================
-- PRAGAMENT LEDGER: FACULTY DIRECTORY + FACULTY EXPENSES + SALARY HISTORY
-- Single school / shared Supabase
-- =============================================================================
--
-- PURPOSE
--   Adds first-class faculty management to the existing Ledger application.
--
-- MODEL
--   faculty
--       1 ────────< faculty_expense_payments
--                         |
--                         └──── faculty_expense_categories
--
--   faculty_expense_payments may optionally reference the existing
--   public.transactions table so faculty expenses participate in the same
--   Ledger transaction/audit/reporting workflow.
--
-- IMPORTANT
--   This migration assumes Phase 3 Ledger RLS has already created:
--     public.ledger_school_id()
--     public.has_ledger_access()
--     public.is_ledger_accountant()
--     public.is_ledger_principal()
--     public.is_ledger_admin()
--
--   If those helpers are not present, run the single-school Ledger migration
--   first.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Faculty Directory
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.faculty (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  school_id uuid NOT NULL
    REFERENCES public.schools(id)
    ON DELETE RESTRICT,

  employee_id text NOT NULL,
  faculty_name text NOT NULL,
  department text NOT NULL,
  designation text NOT NULL,
  mobile_number text NOT NULL,
  email text,
  joining_date date NOT NULL,

  -- Current/base salary. Payment history is stored separately.
  salary numeric(14,2) NOT NULL DEFAULT 0
    CHECK (salary >= 0),

  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'inactive')),

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.users(id),
  updated_by uuid REFERENCES public.users(id),

  CONSTRAINT faculty_employee_id_not_blank
    CHECK (btrim(employee_id) <> ''),

  CONSTRAINT faculty_name_not_blank
    CHECK (btrim(faculty_name) <> '')
);

-- Employee ID is the stable business identifier within the school.
CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_school_employee_id
  ON public.faculty (school_id, employee_id);

CREATE INDEX IF NOT EXISTS idx_faculty_school_name
  ON public.faculty (school_id, faculty_name);

CREATE INDEX IF NOT EXISTS idx_faculty_school_department
  ON public.faculty (school_id, department);

CREATE INDEX IF NOT EXISTS idx_faculty_school_status
  ON public.faculty (school_id, status);

-- ---------------------------------------------------------------------------
-- 2. Faculty Expense Categories
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.faculty_expense_categories (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  school_id uuid NOT NULL
    REFERENCES public.schools(id)
    ON DELETE RESTRICT,

  parent_id uuid
    REFERENCES public.faculty_expense_categories(id)
    ON DELETE RESTRICT,

  name text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT faculty_expense_category_name_not_blank
    CHECK (btrim(name) <> '')
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_expense_category_school_parent_name
  ON public.faculty_expense_categories (
    school_id,
    parent_id,
    name
  );

CREATE INDEX IF NOT EXISTS idx_faculty_expense_categories_school
  ON public.faculty_expense_categories(school_id);

-- ---------------------------------------------------------------------------
-- 3. Seed required Faculty Expenses hierarchy
-- ---------------------------------------------------------------------------

DROP TRIGGER IF EXISTS trg_set_faculty_category_context ON public.faculty_expense_categories;

DO $$
DECLARE
  v_school uuid;
  v_parent uuid;
  v_name text;
BEGIN
  SELECT id INTO v_school FROM public.schools LIMIT 1;

  IF v_school IS NULL THEN
    RAISE EXCEPTION 'FACULTY MIGRATION ABORTED: no school exists.';
  END IF;

  INSERT INTO public.faculty_expense_categories
    (school_id, parent_id, name)
  VALUES
    (v_school, NULL, 'Faculty Expenses')
  ON CONFLICT (school_id, parent_id, name) DO UPDATE
    SET is_active = true
  RETURNING id INTO v_parent;

  IF v_parent IS NULL THEN
    SELECT id
    INTO v_parent
    FROM public.faculty_expense_categories
    WHERE school_id = v_school
      AND parent_id IS NULL
      AND name = 'Faculty Expenses'
    LIMIT 1;
  END IF;

  FOREACH v_name IN ARRAY ARRAY[
    'Salary',
    'Advance Salary',
    'Bonus',
    'Incentives',
    'Reimbursements',
    'Other Faculty Expenses'
  ] LOOP
    INSERT INTO public.faculty_expense_categories
      (school_id, parent_id, name)
    VALUES
      (v_school, v_parent, v_name)
    ON CONFLICT (school_id, parent_id, name) DO UPDATE
      SET is_active = true;
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 4. Faculty Expense / Salary Payment History
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.faculty_expense_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),

  school_id uuid NOT NULL
    REFERENCES public.schools(id)
    ON DELETE RESTRICT,

  faculty_id uuid NOT NULL
    REFERENCES public.faculty(id)
    ON DELETE RESTRICT,

  expense_category_id uuid NOT NULL
    REFERENCES public.faculty_expense_categories(id)
    ON DELETE RESTRICT,

  -- Optional link into the existing Ledger transaction table.
  transaction_id integer,

  payment_date date NOT NULL DEFAULT CURRENT_DATE,

  voucher_number text NOT NULL,

  amount numeric(14,2) NOT NULL
    CHECK (amount > 0),

  payment_mode text NOT NULL
    CHECK (
      payment_mode IN (
        'cash',
        'bank_transfer',
        'cheque',
        'upi',
        'other'
      )
    ),

  remarks text,

  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid NOT NULL REFERENCES public.users(id),
  updated_by uuid REFERENCES public.users(id)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_payment_school_voucher
  ON public.faculty_expense_payments(school_id, voucher_number);

CREATE INDEX IF NOT EXISTS idx_faculty_payments_faculty_date
  ON public.faculty_expense_payments(
    school_id,
    faculty_id,
    payment_date DESC
  );

CREATE INDEX IF NOT EXISTS idx_faculty_payments_category
  ON public.faculty_expense_payments(
    school_id,
    expense_category_id,
    payment_date DESC
  );

CREATE INDEX IF NOT EXISTS idx_faculty_payments_date
  ON public.faculty_expense_payments(
    school_id,
    payment_date DESC
  );

-- ---------------------------------------------------------------------------
-- 5. Link faculty payment to existing transaction when the column shape allows
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_max_id integer;
BEGIN
  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'transactions'
      AND column_name = 'id'
  ) THEN
    ALTER TABLE public.faculty_expense_payments
      DROP CONSTRAINT IF EXISTS fk_faculty_payment_transaction;

    ALTER TABLE public.faculty_expense_payments
      ADD CONSTRAINT fk_faculty_payment_transaction
      FOREIGN KEY (transaction_id)
      REFERENCES public.transactions(id)
      ON DELETE RESTRICT;

    -- Ensure transactions.id has an auto-incrementing sequence default
    CREATE SEQUENCE IF NOT EXISTS public.transactions_id_seq;
    SELECT COALESCE(MAX(id), 0) INTO v_max_id FROM public.transactions;
    PERFORM setval('public.transactions_id_seq', GREATEST(v_max_id, 1), true);
    ALTER TABLE public.transactions
      ALTER COLUMN id SET DEFAULT nextval('public.transactions_id_seq');
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 6. Faculty payment must belong to the same school as the faculty member
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.validate_faculty_payment_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_faculty_school uuid;
  v_category_school uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'FACULTY_AUTH_REQUIRED: authenticated Ledger user required.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'FACULTY_LEDGER_ACCESS_DENIED: active Ledger access required.';
  END IF;

  IF NEW.school_id IS NULL THEN
    NEW.school_id := public.ledger_school_id();
  END IF;

  IF NEW.school_id <> public.ledger_school_id() THEN
    RAISE EXCEPTION 'FACULTY_SCHOOL_MISMATCH: invalid school_id.';
  END IF;

  SELECT school_id
  INTO v_faculty_school
  FROM public.faculty
  WHERE id = NEW.faculty_id;

  IF v_faculty_school IS NULL THEN
    RAISE EXCEPTION 'FACULTY_NOT_FOUND: faculty member does not exist.';
  END IF;

  IF v_faculty_school <> NEW.school_id THEN
    RAISE EXCEPTION 'FACULTY_CROSS_SCHOOL_REFERENCE: faculty belongs to another school.';
  END IF;

  SELECT school_id
  INTO v_category_school
  FROM public.faculty_expense_categories
  WHERE id = NEW.expense_category_id
    AND is_active = true;

  IF v_category_school IS NULL THEN
    RAISE EXCEPTION 'FACULTY_EXPENSE_CATEGORY_NOT_FOUND: active expense category required.';
  END IF;

  IF v_category_school <> NEW.school_id THEN
    RAISE EXCEPTION 'FACULTY_CATEGORY_CROSS_SCHOOL_REFERENCE: category belongs to another school.';
  END IF;

  IF NEW.created_by IS NULL THEN
    NEW.created_by := auth.uid();
  END IF;

  IF NEW.created_by <> auth.uid() AND NOT public.is_ledger_admin() THEN
    RAISE EXCEPTION 'FACULTY_IDENTITY_SPOOFING: created_by cannot be another user.';
  END IF;

  NEW.updated_by := auth.uid();

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_faculty_payment_context
  ON public.faculty_expense_payments;

CREATE TRIGGER trg_validate_faculty_payment_context
BEFORE INSERT OR UPDATE
ON public.faculty_expense_payments
FOR EACH ROW
EXECUTE FUNCTION public.validate_faculty_payment_context();

-- ---------------------------------------------------------------------------
-- 7. Faculty directory context
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_faculty_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'FACULTY_AUTH_REQUIRED: authenticated Ledger user required.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'FACULTY_LEDGER_ACCESS_DENIED: active Ledger access required.';
  END IF;

  IF NEW.school_id IS NULL THEN
    NEW.school_id := public.ledger_school_id();
  END IF;

  IF NEW.school_id <> public.ledger_school_id() THEN
    RAISE EXCEPTION 'FACULTY_SCHOOL_MISMATCH: invalid school_id.';
  END IF;

  IF NEW.created_by IS NULL THEN
    NEW.created_by := auth.uid();
  END IF;

  NEW.updated_by := auth.uid();
  NEW.updated_at := now();

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_set_faculty_context ON public.faculty;

CREATE TRIGGER trg_set_faculty_context
BEFORE INSERT OR UPDATE
ON public.faculty
FOR EACH ROW
EXECUTE FUNCTION public.set_faculty_context();

-- ---------------------------------------------------------------------------
-- 8. Faculty category context
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_faculty_category_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_parent_school uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'FACULTY_AUTH_REQUIRED: authenticated Ledger user required.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'FACULTY_LEDGER_ACCESS_DENIED: active Ledger access required.';
  END IF;

  IF NEW.school_id IS NULL THEN
    NEW.school_id := public.ledger_school_id();
  END IF;

  IF NEW.school_id <> public.ledger_school_id() THEN
    RAISE EXCEPTION 'FACULTY_SCHOOL_MISMATCH: invalid school_id.';
  END IF;

  IF NEW.parent_id IS NOT NULL THEN
    SELECT school_id
    INTO v_parent_school
    FROM public.faculty_expense_categories
    WHERE id = NEW.parent_id;

    IF v_parent_school IS NULL THEN
      RAISE EXCEPTION 'FACULTY_CATEGORY_PARENT_NOT_FOUND.';
    END IF;

    IF v_parent_school <> NEW.school_id THEN
      RAISE EXCEPTION 'FACULTY_CATEGORY_CROSS_SCHOOL_PARENT.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_set_faculty_category_context
  ON public.faculty_expense_categories;

CREATE TRIGGER trg_set_faculty_category_context
BEFORE INSERT OR UPDATE
ON public.faculty_expense_categories
FOR EACH ROW
EXECUTE FUNCTION public.set_faculty_category_context();

-- ---------------------------------------------------------------------------
-- 9. RLS
-- ---------------------------------------------------------------------------

ALTER TABLE public.faculty ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.faculty FORCE ROW LEVEL SECURITY;

ALTER TABLE public.faculty_expense_categories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.faculty_expense_categories FORCE ROW LEVEL SECURITY;

ALTER TABLE public.faculty_expense_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.faculty_expense_payments FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS faculty_select ON public.faculty;
DROP POLICY IF EXISTS faculty_insert ON public.faculty;
DROP POLICY IF EXISTS faculty_update ON public.faculty;
DROP POLICY IF EXISTS faculty_delete ON public.faculty;

DROP POLICY IF EXISTS faculty_categories_select
  ON public.faculty_expense_categories;
DROP POLICY IF EXISTS faculty_categories_insert
  ON public.faculty_expense_categories;
DROP POLICY IF EXISTS faculty_categories_update
  ON public.faculty_expense_categories;
DROP POLICY IF EXISTS faculty_categories_delete
  ON public.faculty_expense_categories;

DROP POLICY IF EXISTS faculty_payments_select
  ON public.faculty_expense_payments;
DROP POLICY IF EXISTS faculty_payments_insert
  ON public.faculty_expense_payments;
DROP POLICY IF EXISTS faculty_payments_update
  ON public.faculty_expense_payments;
DROP POLICY IF EXISTS faculty_payments_delete
  ON public.faculty_expense_payments;

-- Faculty directory:
-- Accountant: read/write
-- Principal: read/supervision
-- Admin: controlled write
CREATE POLICY faculty_select
ON public.faculty
FOR SELECT TO authenticated
USING (public.has_ledger_access());

CREATE POLICY faculty_insert
ON public.faculty
FOR INSERT TO authenticated
WITH CHECK (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
);

CREATE POLICY faculty_update
ON public.faculty
FOR UPDATE TO authenticated
USING (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
)
WITH CHECK (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
);

-- No hard delete of faculty records.
-- Set status='inactive' instead.

-- Faculty expense categories:
CREATE POLICY faculty_categories_select
ON public.faculty_expense_categories
FOR SELECT TO authenticated
USING (public.has_ledger_access());

CREATE POLICY faculty_categories_insert
ON public.faculty_expense_categories
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_admin());

CREATE POLICY faculty_categories_update
ON public.faculty_expense_categories
FOR UPDATE TO authenticated
USING (public.is_ledger_admin())
WITH CHECK (public.is_ledger_admin());

CREATE POLICY faculty_categories_delete
ON public.faculty_expense_categories
FOR DELETE TO authenticated
USING (public.is_ledger_admin());

-- Salary/faculty expense history:
-- Accountant: operational entry/update
-- Principal: read/reporting
-- No hard delete.
CREATE POLICY faculty_payments_select
ON public.faculty_expense_payments
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

CREATE POLICY faculty_payments_insert
ON public.faculty_expense_payments
FOR INSERT TO authenticated
WITH CHECK (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
);

CREATE POLICY faculty_payments_update
ON public.faculty_expense_payments
FOR UPDATE TO authenticated
USING (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
)
WITH CHECK (
  public.is_ledger_accountant()
  OR public.is_ledger_principal()
  OR public.is_ledger_admin()
);

-- No DELETE policy.

-- ---------------------------------------------------------------------------
-- 10. No anon/public access
-- ---------------------------------------------------------------------------

REVOKE ALL ON TABLE public.faculty FROM anon;
REVOKE ALL ON TABLE public.faculty FROM PUBLIC;

REVOKE ALL ON TABLE public.faculty_expense_categories FROM anon;
REVOKE ALL ON TABLE public.faculty_expense_categories FROM PUBLIC;

REVOKE ALL ON TABLE public.faculty_expense_payments FROM anon;
REVOKE ALL ON TABLE public.faculty_expense_payments FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 11. Useful reporting views
-- ---------------------------------------------------------------------------

CREATE OR REPLACE VIEW public.faculty_salary_register
WITH (security_invoker = true)
AS
SELECT
  p.id,
  p.school_id,
  f.employee_id,
  f.faculty_name,
  f.department,
  f.designation,
  f.status AS faculty_status,
  p.payment_date,
  p.voucher_number,
  p.amount,
  c.name AS expense_category,
  p.payment_mode,
  p.remarks,
  p.created_at
FROM public.faculty_expense_payments p
JOIN public.faculty f
  ON f.id = p.faculty_id
JOIN public.faculty_expense_categories c
  ON c.id = p.expense_category_id;

CREATE OR REPLACE VIEW public.faculty_monthly_salary_report
WITH (security_invoker = true)
AS
SELECT
  p.school_id,
  date_trunc('month', p.payment_date)::date AS month,
  count(*) AS payment_count,
  sum(p.amount) AS total_amount
FROM public.faculty_expense_payments p
JOIN public.faculty_expense_categories c
  ON c.id = p.expense_category_id
WHERE c.name = 'Salary'
GROUP BY
  p.school_id,
  date_trunc('month', p.payment_date)::date;

CREATE OR REPLACE VIEW public.faculty_department_expense_report
WITH (security_invoker = true)
AS
SELECT
  p.school_id,
  f.department,
  c.name AS expense_category,
  count(*) AS payment_count,
  sum(p.amount) AS total_amount
FROM public.faculty_expense_payments p
JOIN public.faculty f
  ON f.id = p.faculty_id
JOIN public.faculty_expense_categories c
  ON c.id = p.expense_category_id
GROUP BY
  p.school_id,
  f.department,
  c.name;

-- ---------------------------------------------------------------------------
-- 12. Dashboard summary
-- ---------------------------------------------------------------------------

CREATE OR REPLACE VIEW public.faculty_dashboard_summary
WITH (security_invoker = true)
AS
SELECT
  f.school_id,
  count(*) AS total_faculty,
  count(*) FILTER (WHERE f.status = 'active') AS active_faculty,
  coalesce((
    SELECT sum(p.amount)
    FROM public.faculty_expense_payments p
    JOIN public.faculty_expense_categories c
      ON c.id = p.expense_category_id
    WHERE p.school_id = f.school_id
      AND c.name = 'Salary'
      AND date_trunc('month', p.payment_date)
          = date_trunc('month', CURRENT_DATE)
  ), 0)::numeric(14,2) AS monthly_salary_paid,
  coalesce((
    SELECT sum(p.amount)
    FROM public.faculty_expense_payments p
    WHERE p.school_id = f.school_id
  ), 0)::numeric(14,2) AS total_faculty_expenses
FROM public.faculty f
GROUP BY f.school_id;

-- ---------------------------------------------------------------------------
-- 13. Atomic RPC for Faculty Salary / Transaction
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.pay_faculty_salary(
  p_faculty_id uuid,
  p_expense_category_id uuid,
  p_payment_date date,
  p_voucher_number text,
  p_amount numeric,
  p_payment_mode text,
  p_remarks text,
  p_transaction_head text,
  p_transaction_main_category text,
  p_transaction_sub_category text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_school_id uuid;
  v_transaction_id integer;
  v_payment_id uuid;
  v_user_id uuid;
  v_normalized_mode text;
BEGIN
  -- 1. Validate Access
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'Ledger access denied';
  END IF;
  
  -- Check roles
  IF NOT (public.is_ledger_accountant() OR public.is_ledger_principal() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'Insufficient permissions to pay salary';
  END IF;

  v_school_id := public.ledger_school_id();

  -- Normalize payment mode to match check constraint:
  -- ('cash', 'bank_transfer', 'cheque', 'upi', 'other')
  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode IN ('cash') THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  -- 2. Determine next transaction id safely
  -- Tries sequence first if assigned, else falls back to MAX(id) + 1
  SELECT COALESCE(
    CASE 
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL 
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_transaction_id;

  -- 3. Insert into transactions table
  INSERT INTO public.transactions (
    id,
    school_id,
    type,
    date,
    reference,
    particulars,
    amount,
    head,
    main_category,
    sub_category,
    user_id,
    created_by
  ) VALUES (
    v_transaction_id,
    v_school_id,
    'expense',
    p_payment_date,
    p_voucher_number,
    COALESCE(p_remarks, 'Faculty Salary Payment'),
    p_amount,
    COALESCE(p_transaction_head, 'Expenses'),
    COALESCE(p_transaction_main_category, 'Faculty Expenses'),
    COALESCE(p_transaction_sub_category, 'Salary'),
    v_user_id,
    v_user_id::text
  );

  -- 4. Insert into faculty_expense_payments
  INSERT INTO public.faculty_expense_payments (
    school_id,
    faculty_id,
    expense_category_id,
    transaction_id,
    payment_date,
    voucher_number,
    amount,
    payment_mode,
    remarks,
    created_by,
    updated_by
  ) VALUES (
    v_school_id,
    p_faculty_id,
    p_expense_category_id,
    v_transaction_id,
    p_payment_date,
    p_voucher_number,
    p_amount,
    v_normalized_mode,
    p_remarks,
    v_user_id,
    v_user_id
  ) RETURNING id INTO v_payment_id;

  RETURN v_payment_id;
END;
$$;

SELECT
  'FACULTY MODULE CREATED: directory, expense categories, salary/payment history, RLS and reporting views.' AS result;


-- Source: 06_fix_transactions_id_sequence_and_faculty_salary.sql
-- =============================================================================
-- PRAGAMENT LEDGER: FIX TRANSACTIONS ID SEQUENCE AND FACULTY SALARY DISBURSEMENT
-- Migration: 06_fix_transactions_id_sequence_and_faculty_salary.sql
-- =============================================================================
--
-- PURPOSE:
--   1. Ensures public.transactions has an auto-incrementing sequence (transactions_id_seq)
--      set as its column default so that inserts omitting 'id' never trigger
--      "null value in column 'id' of relation 'transactions' violates not-null constraint" (error 23502).
--   2. Updates public.pay_faculty_salary to:
--      a) Explicitly and safely determine the next transaction ID (compatible with or without sequence).
--      b) Normalize payment_mode to comply with check constraint:
--         ('cash', 'bank_transfer', 'cheque', 'upi', 'other')
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Create and attach transactions_id_seq to public.transactions(id)
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_max_id integer;
BEGIN
  IF EXISTS (
    SELECT 1 
    FROM information_schema.columns 
    WHERE table_schema = 'public' 
      AND table_name = 'transactions' 
      AND column_name = 'id'
  ) THEN
    -- Create sequence if it does not already exist
    CREATE SEQUENCE IF NOT EXISTS public.transactions_id_seq;

    -- Synchronize sequence with current maximum transaction ID
    SELECT COALESCE(MAX(id), 0) INTO v_max_id FROM public.transactions;
    PERFORM setval('public.transactions_id_seq', GREATEST(v_max_id, 1), true);

    -- Set sequence as column default if not already configured
    ALTER TABLE public.transactions 
      ALTER COLUMN id SET DEFAULT nextval('public.transactions_id_seq');

    -- Attempt to set sequence ownership
    BEGIN
      ALTER SEQUENCE public.transactions_id_seq OWNED BY public.transactions.id;
    EXCEPTION WHEN OTHERS THEN
      -- In case sequence ownership cannot be set, ignore and proceed
      NULL;
    END;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. Update pay_faculty_salary RPC with robust id generation & mode normalization
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.pay_faculty_salary(
  p_faculty_id uuid,
  p_expense_category_id uuid,
  p_payment_date date,
  p_voucher_number text,
  p_amount numeric,
  p_payment_mode text,
  p_remarks text,
  p_transaction_head text,
  p_transaction_main_category text,
  p_transaction_sub_category text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_school_id uuid;
  v_transaction_id integer;
  v_payment_id uuid;
  v_user_id uuid;
  v_normalized_mode text;
BEGIN
  -- 1. Validate Access
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'Ledger access denied';
  END IF;
  
  -- Check roles
  IF NOT (public.is_ledger_accountant() OR public.is_ledger_principal() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'Insufficient permissions to pay salary';
  END IF;

  v_school_id := public.ledger_school_id();

  -- Normalize payment mode to match check constraint:
  -- ('cash', 'bank_transfer', 'cheque', 'upi', 'other')
  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode IN ('cash') THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  -- 2. Determine next transaction id safely
  -- Tries sequence first if assigned, else falls back to MAX(id) + 1
  SELECT COALESCE(
    CASE 
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL 
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_transaction_id;

  -- 3. Insert into transactions table
  INSERT INTO public.transactions (
    id,
    school_id,
    type,
    date,
    reference,
    particulars,
    amount,
    head,
    main_category,
    sub_category,
    user_id,
    created_by
  ) VALUES (
    v_transaction_id,
    v_school_id,
    'expense',
    p_payment_date,
    p_voucher_number,
    COALESCE(p_remarks, 'Faculty Salary Payment'),
    p_amount,
    COALESCE(p_transaction_head, 'Expenses'),
    COALESCE(p_transaction_main_category, 'Faculty Expenses'),
    COALESCE(p_transaction_sub_category, 'Salary'),
    v_user_id,
    v_user_id::text
  );

  -- 4. Insert into faculty_expense_payments
  INSERT INTO public.faculty_expense_payments (
    school_id,
    faculty_id,
    expense_category_id,
    transaction_id,
    payment_date,
    voucher_number,
    amount,
    payment_mode,
    remarks,
    created_by,
    updated_by
  ) VALUES (
    v_school_id,
    p_faculty_id,
    p_expense_category_id,
    v_transaction_id,
    p_payment_date,
    p_voucher_number,
    p_amount,
    v_normalized_mode,
    p_remarks,
    v_user_id,
    v_user_id
  ) RETURNING id INTO v_payment_id;

  RETURN v_payment_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.pay_faculty_salary TO authenticated;

SELECT 'SUCCESS: transactions_id_seq created/attached and pay_faculty_salary updated.' AS result;


-- Source: 08_fix_student_import_and_fee_assignments_rls.sql
-- =============================================================================
-- PRAGAMENT LEDGER: FIX STUDENT IMPORT & FEE MANAGEMENT RLS & ACCESS (HARDENED)
-- Migration: 08_fix_student_import_and_fee_assignments_rls.sql
-- =============================================================================
--
-- PURPOSE:
--   Resolves authenticated student import & fee management access while
--   enforcing strict authenticated-only Row Level Security (no anon access).
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Schema Normalization & Defaults for Students and Fee Tables
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'students') THEN
    ALTER TABLE public.students ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);
    ALTER TABLE public.students ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();
    UPDATE public.students SET school_id = public.ledger_school_id() WHERE school_id IS NULL;
  END IF;

  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'student_fee_assignments') THEN
    ALTER TABLE public.student_fee_assignments ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);
    ALTER TABLE public.student_fee_assignments ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();
    UPDATE public.student_fee_assignments SET school_id = public.ledger_school_id() WHERE school_id IS NULL;
  END IF;

  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'fee_structures') THEN
    ALTER TABLE public.fee_structures ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);
    ALTER TABLE public.fee_structures ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();
    UPDATE public.fee_structures SET school_id = public.ledger_school_id() WHERE school_id IS NULL;
  END IF;

  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'fee_payments') THEN
    ALTER TABLE public.fee_payments ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);
    ALTER TABLE public.fee_payments ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();
    UPDATE public.fee_payments SET school_id = public.ledger_school_id() WHERE school_id IS NULL;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. Revoke anon/PUBLIC Access & Grant Table Privileges Only to authenticated
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  t text;
  tables text[] := ARRAY[
    'students',
    'student_fee_assignments',
    'fee_structures',
    'fee_payments'
  ];
BEGIN
  FOREACH t IN ARRAY tables LOOP
    IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = t) THEN
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM anon;', t);
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC;', t);
      EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.%I TO authenticated;', t);
    END IF;
  END LOOP;
END $$;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Strict Authenticated RLS Policies: Students
-- ---------------------------------------------------------------------------

ALTER TABLE public.students ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.students FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Select students" ON public.students;
DROP POLICY IF EXISTS "Insert students" ON public.students;
DROP POLICY IF EXISTS "Update students" ON public.students;
DROP POLICY IF EXISTS "Delete students" ON public.students;
DROP POLICY IF EXISTS "Allow all for authenticated on students" ON public.students;
DROP POLICY IF EXISTS "Allow all for anon on students" ON public.students;
DROP POLICY IF EXISTS "Students full access for authenticated" ON public.students;
DROP POLICY IF EXISTS "Students full access for anon" ON public.students;
DROP POLICY IF EXISTS ledger_students_select ON public.students;
DROP POLICY IF EXISTS ledger_students_insert ON public.students;
DROP POLICY IF EXISTS ledger_students_update ON public.students;
DROP POLICY IF EXISTS ledger_students_delete ON public.students;

CREATE POLICY ledger_students_select
ON public.students
FOR SELECT TO authenticated
USING (public.has_ledger_access() AND school_id = public.ledger_school_id());

CREATE POLICY ledger_students_insert
ON public.students
FOR INSERT TO authenticated
WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

CREATE POLICY ledger_students_update
ON public.students
FOR UPDATE TO authenticated
USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

CREATE POLICY ledger_students_delete
ON public.students
FOR DELETE TO authenticated
USING (public.is_ledger_admin() AND school_id = public.ledger_school_id());

-- ---------------------------------------------------------------------------
-- 4. Strict Authenticated RLS Policies: Student Fee Assignments
-- ---------------------------------------------------------------------------

ALTER TABLE public.student_fee_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.student_fee_assignments FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Public student_fee_assignments" ON public.student_fee_assignments;
DROP POLICY IF EXISTS "Allow all for authenticated on student_fee_assignments" ON public.student_fee_assignments;
DROP POLICY IF EXISTS "Allow all for anon on student_fee_assignments" ON public.student_fee_assignments;
DROP POLICY IF EXISTS "Fee assignments full access for authenticated" ON public.student_fee_assignments;
DROP POLICY IF EXISTS "Fee assignments full access for anon" ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_select ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_insert ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_update ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_delete ON public.student_fee_assignments;

CREATE POLICY ledger_fee_assignments_select
ON public.student_fee_assignments
FOR SELECT TO authenticated
USING (public.is_ledger_reader() AND school_id = public.ledger_school_id());

CREATE POLICY ledger_fee_assignments_insert
ON public.student_fee_assignments
FOR INSERT TO authenticated
WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

CREATE POLICY ledger_fee_assignments_update
ON public.student_fee_assignments
FOR UPDATE TO authenticated
USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

-- ---------------------------------------------------------------------------
-- 5. Strict Authenticated RLS Policies: Fee Structures & Fee Payments
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'fee_structures') THEN
    ALTER TABLE public.fee_structures ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.fee_structures FORCE ROW LEVEL SECURITY;

    DROP POLICY IF EXISTS "Public fee_structures" ON public.fee_structures;
    DROP POLICY IF EXISTS "Fee structures full access for authenticated" ON public.fee_structures;
    DROP POLICY IF EXISTS "Fee structures full access for anon" ON public.fee_structures;
    DROP POLICY IF EXISTS ledger_fee_structures_select ON public.fee_structures;
    DROP POLICY IF EXISTS ledger_fee_structures_insert ON public.fee_structures;
    DROP POLICY IF EXISTS ledger_fee_structures_update ON public.fee_structures;
    DROP POLICY IF EXISTS ledger_fee_structures_delete ON public.fee_structures;

    CREATE POLICY ledger_fee_structures_select
    ON public.fee_structures FOR SELECT TO authenticated
    USING (public.is_ledger_reader() AND school_id = public.ledger_school_id());

    CREATE POLICY ledger_fee_structures_insert
    ON public.fee_structures FOR INSERT TO authenticated
    WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

    CREATE POLICY ledger_fee_structures_update
    ON public.fee_structures FOR UPDATE TO authenticated
    USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
    WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

    CREATE POLICY ledger_fee_structures_delete
    ON public.fee_structures FOR DELETE TO authenticated
    USING (public.is_ledger_admin() AND school_id = public.ledger_school_id());
  END IF;

  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'fee_payments') THEN
    ALTER TABLE public.fee_payments ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.fee_payments FORCE ROW LEVEL SECURITY;

    DROP POLICY IF EXISTS "Public fee_payments" ON public.fee_payments;
    DROP POLICY IF EXISTS "Fee payments full access for authenticated" ON public.fee_payments;
    DROP POLICY IF EXISTS "Fee payments full access for anon" ON public.fee_payments;
    DROP POLICY IF EXISTS ledger_fee_payments_select ON public.fee_payments;
    DROP POLICY IF EXISTS ledger_fee_payments_insert ON public.fee_payments;
    DROP POLICY IF EXISTS ledger_fee_payments_update ON public.fee_payments;

    CREATE POLICY ledger_fee_payments_select
    ON public.fee_payments FOR SELECT TO authenticated
    USING (public.is_ledger_reader() AND school_id = public.ledger_school_id());

    CREATE POLICY ledger_fee_payments_insert
    ON public.fee_payments FOR INSERT TO authenticated
    WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

    CREATE POLICY ledger_fee_payments_update
    ON public.fee_payments FOR UPDATE TO authenticated
    USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
    WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());
  END IF;
END $$;

SELECT 'MIGRATION 08 COMPLETE (HARDENED): authenticated-only student & fee RLS active.' AS result;


-- Source: 09_student_fee_faculty_expense_indexing.sql
-- =============================================================================
-- PRAGAMENT LEDGER: STUDENT-INDEXED FEES & FACULTY-INDEXED EXPENSES
-- Migration: 09_student_fee_faculty_expense_indexing.sql
-- =============================================================================
--
-- PURPOSE:
--   1. Restores strict role-based Ledger authorization helpers (no OR TRUE
--      bypass; blocks anon, teacher-only, inactive, and cross-school users).
--   2. Upgrades students table with permanent UUID id, school_id, status, and
--      unique admission_number per school.
--   3. Upgrades student_fee_assignments with student_uuid FK, discount_amount,
--      and due_date with automatic student_uuid <-> admission_number sync.
--   4. Upgrades fee_payments with UUID id, student_id FK, fee_assignment_id FK,
--      fee_category_id FK, amount, payment_date, payment_mode, unique
--      receipt_number per school, reference_number, remarks, status, and audit
--      creator metadata.
--   5. Upgrades transactions with nullable student_id FK, faculty_id FK, and
--      payment_mode for direct person-indexed ledger integration.
--   6. Seeds missing Faculty Expense subcategories (Travel Expense,
--      Gifts / Goodies, Training / Workshop Expenses) without duplicates and
--      extends faculty_expense_payments with reference_number, salary_month,
--      particulars, and status.
--   7. Installs atomic PostgreSQL RPCs:
--      - public.record_student_fee_payment(...) -> jsonb
--      - public.record_faculty_expense(...) -> jsonb
--      - public.pay_faculty_salary(...) -> uuid (delegates cleanly)
--   8. Enforces strict authenticated-only RLS across all Ledger tables and
--      revokes all anon/PUBLIC table access.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Strict Single-School & Role Authorization Helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.ledger_school_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(
    (SELECT id FROM public.schools LIMIT 1),
    '00000000-0000-0000-0000-000000000001'::uuid
  );
$$;

CREATE OR REPLACE FUNCTION public.has_ledger_access()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (
    auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.app_access a
      WHERE a.user_id = auth.uid()
        AND a.app_name = 'ledger'
        AND a.is_active = true
        AND a.school_id = public.ledger_school_id()
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_accountant()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (
    auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.app_access a
      WHERE a.user_id = auth.uid()
        AND a.app_name = 'ledger'
        AND a.app_role IN ('accountant', 'principal', 'admin', 'super_admin')
        AND a.is_active = true
        AND a.school_id = public.ledger_school_id()
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_principal()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (
    auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.app_access a
      WHERE a.user_id = auth.uid()
        AND a.app_name = 'ledger'
        AND a.app_role IN ('principal', 'admin', 'super_admin')
        AND a.is_active = true
        AND a.school_id = public.ledger_school_id()
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (
    auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.app_access a
      WHERE a.user_id = auth.uid()
        AND a.app_name = 'ledger'
        AND a.app_role IN ('admin', 'super_admin')
        AND a.is_active = true
        AND a.school_id = public.ledger_school_id()
    )
  );
$$;

CREATE OR REPLACE FUNCTION public.is_ledger_reader()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.has_ledger_access();
$$;

REVOKE EXECUTE ON FUNCTION public.ledger_school_id() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.has_ledger_access() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_ledger_accountant() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_ledger_principal() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_ledger_admin() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.is_ledger_reader() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.ledger_school_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_ledger_access() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_accountant() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_principal() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_ledger_reader() TO authenticated;

-- ---------------------------------------------------------------------------
-- 2. Strict Ledger Trigger Context (No Unauthenticated / Cross-School Writes)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_ledger_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Ledger writes require an authenticated user.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: caller has no active Ledger access.';
  END IF;

  IF NEW.school_id IS NULL THEN
    NEW.school_id := public.ledger_school_id();
  ELSIF NEW.school_id <> public.ledger_school_id() THEN
    RAISE EXCEPTION 'LEDGER_SCHOOL_MISMATCH: school_id must belong to the current Ledger school.';
  END IF;

  IF TG_TABLE_NAME IN ('transactions', 'transaction_revisions', 'activity_history') THEN
    IF NEW.user_id IS NULL THEN
      NEW.user_id := auth.uid();
    ELSIF NEW.user_id <> auth.uid() AND NOT public.is_ledger_admin() THEN
      RAISE EXCEPTION 'LEDGER_IDENTITY_SPOOFING: user_id cannot be another user.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.set_ledger_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_ledger_context() TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Upgrade Students Table (Stable UUID ID + Status + School Isolation)
-- ---------------------------------------------------------------------------

ALTER TABLE public.students
  ADD COLUMN IF NOT EXISTS id uuid DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'active';

DROP TRIGGER IF EXISTS trg_students_ledger_context ON public.students;

UPDATE public.students SET id = gen_random_uuid() WHERE id IS NULL;
UPDATE public.students SET school_id = public.ledger_school_id() WHERE school_id IS NULL;
UPDATE public.students SET status = 'active' WHERE status IS NULL;

ALTER TABLE public.students ALTER COLUMN id SET NOT NULL;
ALTER TABLE public.students ALTER COLUMN id SET DEFAULT gen_random_uuid();
ALTER TABLE public.students ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.students ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.students'::regclass AND conname = 'students_status_check'
  ) THEN
    ALTER TABLE public.students
      ADD CONSTRAINT students_status_check CHECK (status IN ('active', 'inactive'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.students'::regclass AND conname = 'uq_students_id'
  ) THEN
    ALTER TABLE public.students ADD CONSTRAINT uq_students_id UNIQUE (id);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.students'::regclass AND conname = 'uq_students_school_admission_number'
  ) THEN
    ALTER TABLE public.students ADD CONSTRAINT uq_students_school_admission_number UNIQUE (school_id, admission_number);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_students_school_name ON public.students(school_id, name);
CREATE INDEX IF NOT EXISTS idx_students_school_class_sec ON public.students(school_id, class, section);
CREATE INDEX IF NOT EXISTS idx_students_school_status ON public.students(school_id, status);

DROP TRIGGER IF EXISTS trg_students_ledger_context ON public.students;
CREATE TRIGGER trg_students_ledger_context
BEFORE INSERT OR UPDATE ON public.students
FOR EACH ROW EXECUTE FUNCTION public.set_ledger_context();

-- ---------------------------------------------------------------------------
-- 4. Upgrade Student Fee Assignments (student_uuid FK + discount + due_date)
-- ---------------------------------------------------------------------------

ALTER TABLE public.student_fee_assignments
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS student_uuid uuid REFERENCES public.students(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS discount_amount numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS due_date date;

ALTER TABLE public.student_fee_assignments DISABLE TRIGGER trg_fee_assignments_ledger_context;

UPDATE public.student_fee_assignments
SET school_id = public.ledger_school_id()
WHERE school_id IS NULL;

UPDATE public.student_fee_assignments a
SET student_uuid = s.id
FROM public.students s
WHERE a.student_uuid IS NULL
  AND a.student_id = s.admission_number
  AND (a.school_id IS NULL OR a.school_id = s.school_id);

ALTER TABLE public.student_fee_assignments ENABLE TRIGGER trg_fee_assignments_ledger_context;

ALTER TABLE public.student_fee_assignments
  ALTER COLUMN school_id SET NOT NULL,
  ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.student_fee_assignments'::regclass AND conname = 'student_fee_assignments_discount_check'
  ) THEN
    ALTER TABLE public.student_fee_assignments
      ADD CONSTRAINT student_fee_assignments_discount_check CHECK (discount_amount >= 0);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_fee_assignments_student_uuid_year
  ON public.student_fee_assignments(school_id, student_uuid, academic_year);

CREATE OR REPLACE FUNCTION public.sync_fee_assignment_student_context()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_student_id uuid;
  v_adm text;
  v_school uuid;
BEGIN
  IF NEW.student_uuid IS NOT NULL THEN
    SELECT id, admission_number, school_id
    INTO v_student_id, v_adm, v_school
    FROM public.students
    WHERE id = NEW.student_uuid;

    IF v_student_id IS NULL THEN
      RAISE EXCEPTION 'STUDENT_NOT_FOUND: referenced student_uuid does not exist.';
    END IF;
    IF v_school <> NEW.school_id THEN
      RAISE EXCEPTION 'STUDENT_SCHOOL_MISMATCH: student belongs to another school.';
    END IF;
    NEW.student_id := v_adm;
  ELSIF NEW.student_id IS NOT NULL THEN
    SELECT id, school_id
    INTO v_student_id, v_school
    FROM public.students
    WHERE admission_number = NEW.student_id
      AND school_id = NEW.school_id
    LIMIT 1;

    IF v_student_id IS NULL THEN
      RAISE EXCEPTION 'STUDENT_NOT_FOUND: admission_number % not found in school.', NEW.student_id;
    END IF;
    NEW.student_uuid := v_student_id;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_fee_assignment_student ON public.student_fee_assignments;
CREATE TRIGGER trg_sync_fee_assignment_student
BEFORE INSERT OR UPDATE ON public.student_fee_assignments
FOR EACH ROW EXECUTE FUNCTION public.sync_fee_assignment_student_context();

-- ---------------------------------------------------------------------------
-- 5. Upgrade Fee Payments (UUID id, student_id FK, assignment FK, unique receipt)
-- ---------------------------------------------------------------------------

ALTER TABLE public.fee_payments
  ADD COLUMN IF NOT EXISTS id uuid DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS student_id uuid REFERENCES public.students(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS fee_assignment_id integer REFERENCES public.student_fee_assignments(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS fee_category_id integer REFERENCES public.categories(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS amount numeric(14,2),
  ADD COLUMN IF NOT EXISTS payment_date date,
  ADD COLUMN IF NOT EXISTS payment_mode text,
  ADD COLUMN IF NOT EXISTS receipt_number text,
  ADD COLUMN IF NOT EXISTS reference_number text,
  ADD COLUMN IF NOT EXISTS remarks text,
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'completed',
  ADD COLUMN IF NOT EXISTS created_by uuid REFERENCES public.users(id),
  ADD COLUMN IF NOT EXISTS updated_by uuid REFERENCES public.users(id);

ALTER TABLE public.fee_payments DISABLE TRIGGER trg_fee_payments_ledger_context;

UPDATE public.fee_payments SET id = gen_random_uuid() WHERE id IS NULL;
UPDATE public.fee_payments SET school_id = public.ledger_school_id() WHERE school_id IS NULL;

-- Backfill fee_payments metadata from students, transactions, categories & assignments
UPDATE public.fee_payments fp
SET student_id = s.id
FROM public.students s
WHERE fp.student_id IS NULL
  AND fp.student_admission_number = s.admission_number
  AND fp.school_id = s.school_id;

UPDATE public.fee_payments fp
SET amount = t.amount,
    payment_date = t.date,
    receipt_number = COALESCE(NULLIF(btrim(fp.receipt_number), ''), NULLIF(btrim(t.reference), '')),
    remarks = COALESCE(fp.remarks, t.particulars)
FROM public.transactions t
WHERE fp.transaction_id = t.id
  AND (fp.amount IS NULL OR fp.payment_date IS NULL OR fp.receipt_number IS NULL);

UPDATE public.fee_payments fp
SET fee_category_id = c.id
FROM public.categories c
WHERE fp.fee_category_id IS NULL
  AND lower(c.name) = lower(fp.fee_type)
  AND c.parent_id IS NOT NULL;

UPDATE public.fee_payments fp
SET fee_assignment_id = a.id
FROM public.student_fee_assignments a
WHERE fp.fee_assignment_id IS NULL
  AND fp.student_admission_number = a.student_id
  AND fp.academic_year = a.academic_year
  AND fp.fee_category_id = a.fee_category_id;

ALTER TABLE public.fee_payments ENABLE TRIGGER trg_fee_payments_ledger_context;

ALTER TABLE public.fee_payments ALTER COLUMN id SET NOT NULL;
ALTER TABLE public.fee_payments ALTER COLUMN id SET DEFAULT gen_random_uuid();
ALTER TABLE public.fee_payments ALTER COLUMN school_id SET NOT NULL;
ALTER TABLE public.fee_payments ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fee_payments'::regclass AND conname = 'uq_fee_payments_id'
  ) THEN
    ALTER TABLE public.fee_payments ADD CONSTRAINT uq_fee_payments_id UNIQUE (id);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fee_payments'::regclass AND conname = 'fee_payments_amount_check'
  ) THEN
    ALTER TABLE public.fee_payments ADD CONSTRAINT fee_payments_amount_check CHECK (amount IS NULL OR amount > 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fee_payments'::regclass AND conname = 'fee_payments_mode_check'
  ) THEN
    ALTER TABLE public.fee_payments ADD CONSTRAINT fee_payments_mode_check
      CHECK (payment_mode IS NULL OR payment_mode IN ('cash', 'bank_transfer', 'cheque', 'upi', 'other'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.fee_payments'::regclass AND conname = 'fee_payments_status_check'
  ) THEN
    ALTER TABLE public.fee_payments ADD CONSTRAINT fee_payments_status_check
      CHECK (status IN ('completed', 'reversed'));
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_fee_payments_school_receipt
  ON public.fee_payments (school_id, lower(btrim(receipt_number)))
  WHERE receipt_number IS NOT NULL AND btrim(receipt_number) <> '' AND status = 'completed';

CREATE INDEX IF NOT EXISTS idx_fee_payments_student_id_year
  ON public.fee_payments(school_id, student_id, academic_year);

CREATE INDEX IF NOT EXISTS idx_fee_payments_assignment
  ON public.fee_payments(school_id, fee_assignment_id);

CREATE INDEX IF NOT EXISTS idx_fee_payments_date
  ON public.fee_payments(school_id, payment_date DESC);

-- ---------------------------------------------------------------------------
-- 6. Upgrade Transactions Table (Person-Indexed FKs + Payment Mode)
-- ---------------------------------------------------------------------------

ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS student_id uuid REFERENCES public.students(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS faculty_id uuid REFERENCES public.faculty(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS payment_mode text;

-- Ensure transactions.id sequence default exists
DO $$
DECLARE
  v_max_id integer;
BEGIN
  CREATE SEQUENCE IF NOT EXISTS public.transactions_id_seq;
  SELECT COALESCE(MAX(id), 0) INTO v_max_id FROM public.transactions;
  PERFORM setval('public.transactions_id_seq', GREATEST(v_max_id, 1), true);
  ALTER TABLE public.transactions ALTER COLUMN id SET DEFAULT nextval('public.transactions_id_seq');
END $$;

-- Backfill student_id and faculty_id onto existing transactions
ALTER TABLE public.transactions DISABLE TRIGGER trg_transactions_ledger_context;

UPDATE public.transactions t
SET student_id = fp.student_id
FROM public.fee_payments fp
WHERE t.student_id IS NULL
  AND t.id = fp.transaction_id
  AND fp.student_id IS NOT NULL;

UPDATE public.transactions t
SET faculty_id = fep.faculty_id
FROM public.faculty_expense_payments fep
WHERE t.faculty_id IS NULL
  AND t.id = fep.transaction_id
  AND fep.faculty_id IS NOT NULL;

ALTER TABLE public.transactions ENABLE TRIGGER trg_transactions_ledger_context;

CREATE INDEX IF NOT EXISTS idx_transactions_student_id
  ON public.transactions(school_id, student_id)
  WHERE student_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_transactions_faculty_id
  ON public.transactions(school_id, faculty_id)
  WHERE faculty_id IS NOT NULL;

-- Ensure activity_history & transactions have school_id/user_id columns defensively
ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id);

ALTER TABLE public.transaction_revisions
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id);

ALTER TABLE public.activity_history
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id),
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.users(id),
  ADD COLUMN IF NOT EXISTS auth_user_id uuid;

-- ---------------------------------------------------------------------------
-- 7. Seed Missing Faculty Expense Subcategories & Extend Faculty Payments
-- ---------------------------------------------------------------------------

ALTER TABLE public.faculty_expense_payments
  ADD COLUMN IF NOT EXISTS reference_number text,
  ADD COLUMN IF NOT EXISTS salary_month text,
  ADD COLUMN IF NOT EXISTS particulars text,
  ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'completed';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.faculty_expense_payments'::regclass AND conname = 'faculty_payments_status_check'
  ) THEN
    ALTER TABLE public.faculty_expense_payments
      ADD CONSTRAINT faculty_payments_status_check CHECK (status IN ('completed', 'reversed'));
  END IF;
END $$;

ALTER TABLE public.faculty_expense_categories DISABLE TRIGGER trg_set_faculty_category_context;

DO $$
DECLARE
  v_school uuid;
  v_parent uuid;
  v_name text;
BEGIN
  v_school := public.ledger_school_id();

  SELECT id INTO v_parent
  FROM public.faculty_expense_categories
  WHERE school_id = v_school
    AND parent_id IS NULL
    AND name = 'Faculty Expenses'
  LIMIT 1;

  IF v_parent IS NULL THEN
    INSERT INTO public.faculty_expense_categories (school_id, parent_id, name, is_active)
    VALUES (v_school, NULL, 'Faculty Expenses', true)
    ON CONFLICT (school_id, parent_id, name) DO UPDATE SET is_active = true
    RETURNING id INTO v_parent;
  END IF;

  FOREACH v_name IN ARRAY ARRAY[
    'Salary',
    'Advance Salary',
    'Bonus',
    'Incentives',
    'Travel Expense',
    'Reimbursements',
    'Gifts / Goodies',
    'Training / Workshop Expenses',
    'Other Faculty Expenses'
  ] LOOP
    IF NOT EXISTS (
      SELECT 1 FROM public.faculty_expense_categories
      WHERE school_id = v_school
        AND parent_id = v_parent
        AND lower(btrim(name)) = lower(btrim(v_name))
    ) THEN
      INSERT INTO public.faculty_expense_categories (school_id, parent_id, name, is_active)
      VALUES (v_school, v_parent, v_name, true);
    END IF;
  END LOOP;
END $$;

ALTER TABLE public.faculty_expense_categories ENABLE TRIGGER trg_set_faculty_category_context;

-- Enforce case-insensitive unique voucher numbers per school under concurrent writes
CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_payment_school_voucher_ci
  ON public.faculty_expense_payments(school_id, lower(btrim(voucher_number)));

-- Prevent hard deletion of categories still referenced by payments or assignments
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.student_fee_assignments'::regclass
      AND conname = 'student_fee_assignments_fee_category_id_fkey'
  ) THEN
    ALTER TABLE public.student_fee_assignments
      DROP CONSTRAINT student_fee_assignments_fee_category_id_fkey;
    ALTER TABLE public.student_fee_assignments
      ADD CONSTRAINT student_fee_assignments_fee_category_id_fkey
      FOREIGN KEY (fee_category_id) REFERENCES public.categories(id) ON DELETE RESTRICT;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 8. Atomic RPC: record_student_fee_payment
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.record_student_fee_payment(
  p_student_id uuid,
  p_academic_year text,
  p_fee_assignment_id integer DEFAULT NULL,
  p_fee_category_id integer DEFAULT NULL,
  p_fee_month text DEFAULT '',
  p_payment_date date DEFAULT CURRENT_DATE,
  p_amount numeric DEFAULT NULL,
  p_payment_mode text DEFAULT 'cash',
  p_receipt_number text DEFAULT NULL,
  p_reference_number text DEFAULT NULL,
  p_remarks text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id uuid;
  v_user_email text;
  v_user_name text;
  v_school_id uuid;
  v_student record;
  v_assign record;
  v_fee_type text;
  v_net_assigned numeric(14,2);
  v_already_paid numeric(14,2);
  v_prev_balance numeric(14,2);
  v_rem_balance numeric(14,2);
  v_normalized_mode text;
  v_receipt text;
  v_tx_id integer;
  v_payment_id uuid;
  v_particulars text;
  v_tx_json jsonb;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Please sign in to record fee payments.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: Active Ledger access required.';
  END IF;

  IF NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'LEDGER_PERMISSION_DENIED: Only authorized accountants or admins can record fee payments.';
  END IF;

  v_school_id := public.ledger_school_id();

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Payment amount must be greater than zero.';
  END IF;

  v_receipt := btrim(COALESCE(p_receipt_number, ''));
  IF v_receipt = '' THEN
    RAISE EXCEPTION 'RECEIPT_REQUIRED: Receipt number is required.';
  END IF;

  IF p_academic_year IS NULL OR btrim(p_academic_year) = '' THEN
    RAISE EXCEPTION 'ACADEMIC_YEAR_REQUIRED: Academic year is required.';
  END IF;

  -- Check unique receipt number
  IF EXISTS (
    SELECT 1 FROM public.fee_payments
    WHERE school_id = v_school_id
      AND lower(btrim(receipt_number)) = lower(v_receipt)
      AND status = 'completed'
  ) OR EXISTS (
    SELECT 1 FROM public.transactions
    WHERE school_id = v_school_id
      AND is_deleted = false
      AND type = 'income'
      AND main_category = 'Fees'
      AND lower(btrim(COALESCE(reference, ''))) = lower(v_receipt)
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_RECEIPT: Receipt number "%" already exists.', v_receipt;
  END IF;

  -- Lookup & validate student
  SELECT id, admission_number, name, class, section, status, school_id
  INTO v_student
  FROM public.students
  WHERE id = p_student_id;

  IF v_student.id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_NOT_FOUND: Selected student record does not exist.';
  END IF;

  IF v_student.school_id <> v_school_id THEN
    RAISE EXCEPTION 'STUDENT_SCHOOL_MISMATCH: Student belongs to a different school.';
  END IF;

  IF v_student.status <> 'active' THEN
    RAISE EXCEPTION 'INACTIVE_STUDENT: Cannot collect fees for inactive student % (%).', v_student.name, v_student.admission_number;
  END IF;

  -- Resolve & lock assignment
  IF p_fee_assignment_id IS NOT NULL THEN
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE id = p_fee_assignment_id
      AND school_id = v_school_id
    FOR UPDATE;
  ELSE
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE school_id = v_school_id
      AND (student_uuid = p_student_id OR student_id = v_student.admission_number)
      AND academic_year = p_academic_year
      AND fee_category_id = p_fee_category_id
    FOR UPDATE;
  END IF;

  IF v_assign.id IS NULL THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_NOT_FOUND: Student has no fee assignment for the selected fee head and academic year.';
  END IF;

  IF (v_assign.student_uuid IS NOT NULL AND v_assign.student_uuid <> p_student_id)
     OR (v_assign.student_uuid IS NULL AND v_assign.student_id <> v_student.admission_number) THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_MISMATCH: Fee assignment does not belong to selected student.';
  END IF;

  SELECT name INTO v_fee_type
  FROM public.categories
  WHERE id = v_assign.fee_category_id;

  IF v_fee_type IS NULL THEN
    RAISE EXCEPTION 'FEE_CATEGORY_NOT_FOUND: Fee category does not exist.';
  END IF;

  v_net_assigned := GREATEST(0, COALESCE(v_assign.assigned_amount, 0) - COALESCE(v_assign.discount_amount, 0));

  SELECT COALESCE(SUM(fp.amount), 0)
  INTO v_already_paid
  FROM public.fee_payments fp
  JOIN public.transactions t ON t.id = fp.transaction_id
  WHERE fp.school_id = v_school_id
    AND (fp.fee_assignment_id = v_assign.id OR (
      fp.student_admission_number = v_student.admission_number
      AND fp.academic_year = v_assign.academic_year
      AND fp.fee_category_id = v_assign.fee_category_id
    ))
    AND fp.status = 'completed'
    AND t.is_deleted = false;

  v_prev_balance := GREATEST(0, v_net_assigned - v_already_paid);

  IF p_amount > v_prev_balance THEN
    RAISE EXCEPTION 'OVERPAYMENT_REJECTED: Payment ₹% exceeds outstanding balance ₹% for %.', p_amount, v_prev_balance, v_fee_type;
  END IF;

  v_rem_balance := v_prev_balance - p_amount;

  -- Normalize payment mode
  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode = 'cash' THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  SELECT u.email, COALESCE(up.full_name, u.email)
  INTO v_user_email, v_user_name
  FROM public.users u
  LEFT JOIN public.user_profiles up ON up.email = u.email
  WHERE u.id = v_user_id;

  v_user_email := COALESCE(v_user_email, v_user_id::text);
  v_user_name := COALESCE(v_user_name, v_user_email);

  v_particulars := v_fee_type || ' Fee - ' || v_student.name || ' (' || v_student.admission_number || ')';
  IF COALESCE(btrim(p_fee_month), '') <> '' THEN
    v_particulars := v_particulars || ' [' || btrim(p_fee_month) || ']';
  END IF;
  IF COALESCE(btrim(p_remarks), '') <> '' THEN
    v_particulars := v_particulars || ' - ' || btrim(p_remarks);
  END IF;

  SELECT COALESCE(
    CASE
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_tx_id;

  INSERT INTO public.transactions (
    id, school_id, type, date, reference, particulars, amount, head,
    main_category, sub_category, tags, bank_amount, cheque_count,
    student_id, payment_mode, user_id, created_by, updated_by, is_deleted
  ) VALUES (
    v_tx_id,
    v_school_id,
    'income',
    COALESCE(p_payment_date, CURRENT_DATE),
    v_receipt,
    v_particulars,
    p_amount,
    'Fees',
    'Fees',
    v_fee_type,
    ARRAY[v_normalized_mode],
    CASE WHEN v_normalized_mode IN ('bank_transfer', 'upi', 'cheque') THEN p_amount ELSE 0 END,
    CASE WHEN v_normalized_mode = 'cheque' THEN 1 ELSE 0 END,
    p_student_id,
    v_normalized_mode,
    v_user_id,
    v_user_email,
    v_user_email,
    false
  );

  INSERT INTO public.fee_payments (
    id, transaction_id, school_id, student_id, student_admission_number,
    fee_assignment_id, fee_category_id, academic_year, fee_month, fee_type,
    amount, payment_date, payment_mode, receipt_number, reference_number,
    remarks, status, created_by, updated_by
  ) VALUES (
    gen_random_uuid(),
    v_tx_id,
    v_school_id,
    p_student_id,
    v_student.admission_number,
    v_assign.id,
    v_assign.fee_category_id,
    v_assign.academic_year,
    COALESCE(btrim(p_fee_month), ''),
    v_fee_type,
    p_amount,
    COALESCE(p_payment_date, CURRENT_DATE),
    v_normalized_mode,
    v_receipt,
    NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'completed',
    v_user_id,
    v_user_id
  )
  RETURNING id INTO v_payment_id;

  v_tx_json := jsonb_build_object(
    'id', v_tx_id,
    'type', 'income',
    'date', COALESCE(p_payment_date, CURRENT_DATE),
    'reference', v_receipt,
    'particulars', v_particulars,
    'amount', p_amount,
    'mainCategory', 'Fees',
    'subCategory', v_fee_type,
    'paymentMode', v_normalized_mode,
    'studentId', p_student_id,
    'admissionNumber', v_student.admission_number
  );

  INSERT INTO public.transaction_revisions (
    id, school_id, transaction_id, action, old_values, new_values, user_id, created_by
  ) VALUES (
    gen_random_uuid(), v_school_id, v_tx_id, 'CREATE', NULL, v_tx_json, v_user_id, v_user_email
  );

  INSERT INTO public.activity_history (
    id, school_id, date, time, user_name, user_email, user_id, auth_user_id,
    activity_type, transaction_id, description, device_status, sync_status
  ) VALUES (
    gen_random_uuid(),
    v_school_id,
    COALESCE(p_payment_date, CURRENT_DATE),
    to_char(clock_timestamp(), 'HH12:MI:SS AM'),
    v_user_name,
    v_user_email,
    v_user_id,
    v_user_id,
    'Collect Student Fee',
    v_tx_id,
    'Collected ₹' || p_amount::text || ' (' || v_fee_type || ') from ' || v_student.name || ' [' || v_student.admission_number || '], Receipt #' || v_receipt,
    'Online',
    'synced'
  );

  RETURN jsonb_build_object(
    'payment_id', v_payment_id,
    'transaction_id', v_tx_id,
    'student_id', p_student_id,
    'admission_number', v_student.admission_number,
    'fee_assignment_id', v_assign.id,
    'fee_category_id', v_assign.fee_category_id,
    'fee_type', v_fee_type,
    'academic_year', v_assign.academic_year,
    'fee_month', COALESCE(btrim(p_fee_month), ''),
    'payment_date', COALESCE(p_payment_date, CURRENT_DATE),
    'amount', p_amount,
    'payment_mode', v_normalized_mode,
    'receipt_number', v_receipt,
    'reference_number', NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    'remarks', NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'previous_balance', v_prev_balance,
    'remaining_balance', v_rem_balance,
    'created_by', v_user_email
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.record_student_fee_payment(uuid, text, integer, integer, text, date, numeric, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_student_fee_payment(uuid, text, integer, integer, text, date, numeric, text, text, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 9. Atomic RPC: record_faculty_expense & Unified pay_faculty_salary
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.record_faculty_expense(
  p_faculty_id uuid,
  p_expense_category_id uuid,
  p_payment_date date DEFAULT CURRENT_DATE,
  p_voucher_number text DEFAULT NULL,
  p_amount numeric DEFAULT NULL,
  p_payment_mode text DEFAULT 'cash',
  p_reference_number text DEFAULT NULL,
  p_salary_month text DEFAULT NULL,
  p_particulars text DEFAULT NULL,
  p_remarks text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id uuid;
  v_user_email text;
  v_user_name text;
  v_school_id uuid;
  v_faculty record;
  v_cat record;
  v_voucher text;
  v_normalized_mode text;
  v_tx_id integer;
  v_payment_id uuid;
  v_tx_particulars text;
  v_tx_json jsonb;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Please sign in to record faculty expenses.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: Active Ledger access required.';
  END IF;

  IF NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'LEDGER_PERMISSION_DENIED: Insufficient permissions to record faculty expenses.';
  END IF;

  v_school_id := public.ledger_school_id();

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Expense amount must be greater than zero.';
  END IF;

  v_voucher := btrim(COALESCE(p_voucher_number, ''));
  IF v_voucher = '' THEN
    RAISE EXCEPTION 'VOUCHER_REQUIRED: Voucher number is required.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.faculty_expense_payments
    WHERE school_id = v_school_id
      AND lower(btrim(voucher_number)) = lower(v_voucher)
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_VOUCHER: Voucher number "%" already exists.', v_voucher;
  END IF;

  SELECT id, employee_id, faculty_name, department, designation, status, school_id
  INTO v_faculty
  FROM public.faculty
  WHERE id = p_faculty_id;

  IF v_faculty.id IS NULL THEN
    RAISE EXCEPTION 'FACULTY_NOT_FOUND: Selected faculty member does not exist.';
  END IF;

  IF v_faculty.school_id <> v_school_id THEN
    RAISE EXCEPTION 'FACULTY_SCHOOL_MISMATCH: Faculty belongs to another school.';
  END IF;

  IF v_faculty.status <> 'active' THEN
    RAISE EXCEPTION 'INACTIVE_FACULTY: Cannot record expense for inactive faculty member % (%).', v_faculty.faculty_name, v_faculty.employee_id;
  END IF;

  SELECT id, name, is_active, school_id
  INTO v_cat
  FROM public.faculty_expense_categories
  WHERE id = p_expense_category_id;

  IF v_cat.id IS NULL OR v_cat.is_active = false THEN
    RAISE EXCEPTION 'FACULTY_EXPENSE_CATEGORY_NOT_FOUND: Active faculty expense category is required.';
  END IF;

  IF v_cat.school_id <> v_school_id THEN
    RAISE EXCEPTION 'FACULTY_CATEGORY_SCHOOL_MISMATCH: Expense category belongs to another school.';
  END IF;

  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode = 'cash' THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  SELECT u.email, COALESCE(up.full_name, u.email)
  INTO v_user_email, v_user_name
  FROM public.users u
  LEFT JOIN public.user_profiles up ON up.email = u.email
  WHERE u.id = v_user_id;

  v_user_email := COALESCE(v_user_email, v_user_id::text);
  v_user_name := COALESCE(v_user_name, v_user_email);

  v_tx_particulars := COALESCE(NULLIF(btrim(p_particulars), ''), NULLIF(btrim(p_remarks), ''), v_cat.name || ' - ' || v_faculty.faculty_name || ' (' || v_faculty.employee_id || ')');

  SELECT COALESCE(
    CASE
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_tx_id;

  INSERT INTO public.transactions (
    id, school_id, type, date, reference, particulars, amount, head,
    main_category, sub_category, tags, bank_amount, cheque_count,
    faculty_id, payment_mode, user_id, created_by, updated_by, is_deleted
  ) VALUES (
    v_tx_id,
    v_school_id,
    'expense',
    COALESCE(p_payment_date, CURRENT_DATE),
    v_voucher,
    v_tx_particulars,
    p_amount,
    'Expenses',
    'Faculty Expenses',
    v_cat.name,
    ARRAY[v_normalized_mode],
    CASE WHEN v_normalized_mode IN ('bank_transfer', 'upi', 'cheque') THEN p_amount ELSE 0 END,
    CASE WHEN v_normalized_mode = 'cheque' THEN 1 ELSE 0 END,
    p_faculty_id,
    v_normalized_mode,
    v_user_id,
    v_user_email,
    v_user_email,
    false
  );

  INSERT INTO public.faculty_expense_payments (
    school_id, faculty_id, expense_category_id, transaction_id,
    payment_date, voucher_number, amount, payment_mode,
    reference_number, salary_month, particulars, remarks,
    status, created_by, updated_by
  ) VALUES (
    v_school_id,
    p_faculty_id,
    p_expense_category_id,
    v_tx_id,
    COALESCE(p_payment_date, CURRENT_DATE),
    v_voucher,
    p_amount,
    v_normalized_mode,
    NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    NULLIF(btrim(COALESCE(p_salary_month, '')), ''),
    NULLIF(btrim(COALESCE(p_particulars, '')), ''),
    NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'completed',
    v_user_id,
    v_user_id
  )
  RETURNING id INTO v_payment_id;

  v_tx_json := jsonb_build_object(
    'id', v_tx_id,
    'type', 'expense',
    'date', COALESCE(p_payment_date, CURRENT_DATE),
    'reference', v_voucher,
    'particulars', v_tx_particulars,
    'amount', p_amount,
    'mainCategory', 'Faculty Expenses',
    'subCategory', v_cat.name,
    'paymentMode', v_normalized_mode,
    'facultyId', p_faculty_id,
    'employeeId', v_faculty.employee_id
  );

  INSERT INTO public.transaction_revisions (
    id, school_id, transaction_id, action, old_values, new_values, user_id, created_by
  ) VALUES (
    gen_random_uuid(), v_school_id, v_tx_id, 'CREATE', NULL, v_tx_json, v_user_id, v_user_email
  );

  INSERT INTO public.activity_history (
    id, school_id, date, time, user_name, user_email, user_id, auth_user_id,
    activity_type, transaction_id, description, device_status, sync_status
  ) VALUES (
    gen_random_uuid(),
    v_school_id,
    COALESCE(p_payment_date, CURRENT_DATE),
    to_char(clock_timestamp(), 'HH12:MI:SS AM'),
    v_user_name,
    v_user_email,
    v_user_id,
    v_user_id,
    'Faculty Expense',
    v_tx_id,
    'Recorded ₹' || p_amount::text || ' (' || v_cat.name || ') for ' || v_faculty.faculty_name || ' [' || v_faculty.employee_id || '], Voucher #' || v_voucher,
    'Online',
    'synced'
  );

  RETURN jsonb_build_object(
    'payment_id', v_payment_id,
    'transaction_id', v_tx_id,
    'faculty_id', p_faculty_id,
    'employee_id', v_faculty.employee_id,
    'faculty_name', v_faculty.faculty_name,
    'department', v_faculty.department,
    'designation', v_faculty.designation,
    'expense_category_id', p_expense_category_id,
    'expense_category', v_cat.name,
    'payment_date', COALESCE(p_payment_date, CURRENT_DATE),
    'amount', p_amount,
    'payment_mode', v_normalized_mode,
    'voucher_number', v_voucher,
    'reference_number', NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    'salary_month', NULLIF(btrim(COALESCE(p_salary_month, '')), ''),
    'particulars', v_tx_particulars,
    'remarks', NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'created_by', v_user_email
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.record_faculty_expense(uuid, uuid, date, text, numeric, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_faculty_expense(uuid, uuid, date, text, numeric, text, text, text, text, text) TO authenticated;

-- Update pay_faculty_salary to delegate to record_faculty_expense for complete validation + audit integrity
CREATE OR REPLACE FUNCTION public.pay_faculty_salary(
  p_faculty_id uuid,
  p_expense_category_id uuid,
  p_payment_date date,
  p_voucher_number text,
  p_amount numeric,
  p_payment_mode text,
  p_remarks text,
  p_transaction_head text,
  p_transaction_main_category text,
  p_transaction_sub_category text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_res jsonb;
BEGIN
  v_res := public.record_faculty_expense(
    p_faculty_id => p_faculty_id,
    p_expense_category_id => p_expense_category_id,
    p_payment_date => p_payment_date,
    p_voucher_number => p_voucher_number,
    p_amount => p_amount,
    p_payment_mode => p_payment_mode,
    p_reference_number => NULL,
    p_salary_month => NULL,
    p_particulars => COALESCE(p_remarks, p_transaction_sub_category),
    p_remarks => p_remarks
  );
  RETURN (v_res->>'payment_id')::uuid;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.pay_faculty_salary(uuid, uuid, date, text, numeric, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pay_faculty_salary(uuid, uuid, date, text, numeric, text, text, text, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 10. Re-assert Strict Authenticated-Only RLS & Revoke Anon/Public
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  t text;
  tables text[] := ARRAY[
    'students',
    'student_fee_assignments',
    'fee_structures',
    'fee_payments',
    'transactions',
    'transaction_revisions',
    'categories',
    'tags',
    'activity_history',
    'user_profiles',
    'faculty',
    'faculty_expense_categories',
    'faculty_expense_payments'
  ];
BEGIN
  FOREACH t IN ARRAY tables LOOP
    IF to_regclass('public.' || t) IS NOT NULL THEN
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM anon;', t);
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC;', t);
      EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.%I TO authenticated;', t);
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', t);
      EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', t);
    END IF;
  END LOOP;
END $$;

-- Ensure students & fee tables have strict authenticated policies
DROP POLICY IF EXISTS ledger_students_select ON public.students;
DROP POLICY IF EXISTS ledger_students_insert ON public.students;
DROP POLICY IF EXISTS ledger_students_update ON public.students;
DROP POLICY IF EXISTS ledger_students_delete ON public.students;
CREATE POLICY ledger_students_select ON public.students FOR SELECT TO authenticated
  USING (public.has_ledger_access() AND school_id = public.ledger_school_id());
CREATE POLICY ledger_students_insert ON public.students FOR INSERT TO authenticated
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());
CREATE POLICY ledger_students_update ON public.students FOR UPDATE TO authenticated
  USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());
CREATE POLICY ledger_students_delete ON public.students FOR DELETE TO authenticated
  USING (public.is_ledger_admin() AND school_id = public.ledger_school_id());

DROP POLICY IF EXISTS ledger_fee_payments_select ON public.fee_payments;
DROP POLICY IF EXISTS ledger_fee_payments_insert ON public.fee_payments;
DROP POLICY IF EXISTS ledger_fee_payments_update ON public.fee_payments;
CREATE POLICY ledger_fee_payments_select ON public.fee_payments FOR SELECT TO authenticated
  USING (public.is_ledger_reader() AND school_id = public.ledger_school_id());
CREATE POLICY ledger_fee_payments_insert ON public.fee_payments FOR INSERT TO authenticated
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());
CREATE POLICY ledger_fee_payments_update ON public.fee_payments FOR UPDATE TO authenticated
  USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

DROP POLICY IF EXISTS ledger_fee_assignments_select ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_insert ON public.student_fee_assignments;
DROP POLICY IF EXISTS ledger_fee_assignments_update ON public.student_fee_assignments;
CREATE POLICY ledger_fee_assignments_select ON public.student_fee_assignments FOR SELECT TO authenticated
  USING (public.is_ledger_reader() AND school_id = public.ledger_school_id());
CREATE POLICY ledger_fee_assignments_insert ON public.student_fee_assignments FOR INSERT TO authenticated
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());
CREATE POLICY ledger_fee_assignments_update ON public.student_fee_assignments FOR UPDATE TO authenticated
  USING ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id())
  WITH CHECK ((public.is_ledger_accountant() OR public.is_ledger_admin()) AND school_id = public.ledger_school_id());

-- Ensure faculty_salary_register view appends new columns cleanly without breaking column order
CREATE OR REPLACE VIEW public.faculty_salary_register
WITH (security_invoker = true)
AS
SELECT
  p.id,
  p.school_id,
  f.employee_id,
  f.faculty_name,
  f.department,
  f.designation,
  f.status AS faculty_status,
  p.payment_date,
  p.voucher_number,
  p.amount,
  c.name AS expense_category,
  p.payment_mode,
  p.remarks,
  p.created_at,
  p.transaction_id,
  p.faculty_id,
  p.reference_number,
  p.salary_month,
  p.particulars,
  p.status
FROM public.faculty_expense_payments p
JOIN public.faculty f
  ON f.id = p.faculty_id
JOIN public.faculty_expense_categories c
  ON c.id = p.expense_category_id
WHERE p.status = 'completed';

GRANT SELECT ON public.faculty_salary_register TO authenticated;
GRANT SELECT ON public.faculty_monthly_salary_report TO authenticated;
GRANT SELECT ON public.faculty_department_expense_report TO authenticated;
GRANT SELECT ON public.faculty_dashboard_summary TO authenticated;

-- Salary-only summary view (excludes Travel, Gifts, Reimbursements, Advance Salary, etc.)
CREATE OR REPLACE VIEW public.faculty_monthly_salary_report
WITH (security_invoker = true)
AS
SELECT
  p.school_id,
  date_trunc('month', p.payment_date)::date AS month,
  count(*) AS payment_count,
  sum(p.amount) AS total_amount
FROM public.faculty_expense_payments p
JOIN public.faculty_expense_categories c
  ON c.id = p.expense_category_id
WHERE lower(btrim(c.name)) = 'salary'
  AND p.status = 'completed'
GROUP BY
  p.school_id,
  date_trunc('month', p.payment_date)::date;

SELECT 'MIGRATION 09 COMPLETE: Student-indexed fee payments & faculty-indexed expenses schema, RPCs, and strict RLS active.' AS result;


-- Source: standalone/11_ledger_only.sql
-- Ledger-only replacement for shared migration 11. Run after 09, not shared 10/11.

ALTER TABLE public.faculty_expense_categories DISABLE TRIGGER trg_set_faculty_category_context;

UPDATE public.faculty_expense_categories
SET is_active = false, updated_at = now()
WHERE (id = '57d20317-b377-400e-9146-492a2134eba6'::uuid
   OR parent_id = '57d20317-b377-400e-9146-492a2134eba6'::uuid)
  AND NOT EXISTS (
    SELECT 1 FROM public.faculty_expense_payments p WHERE p.expense_category_id = faculty_expense_categories.id
  );

ALTER TABLE public.faculty_expense_categories ENABLE TRIGGER trg_set_faculty_category_context;

CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_expense_categories_active_name
  ON public.faculty_expense_categories (
    school_id,
    COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid),
    lower(btrim(name))
  )
  WHERE is_active = true;

-- ---------------------------------------------------------------------------
-- 2. Seed DEFAULT_CATEGORIES in public.categories (if missing)
-- ---------------------------------------------------------------------------

ALTER TABLE public.categories
  ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();

ALTER TABLE public.categories DISABLE TRIGGER trg_categories_ledger_context;

INSERT INTO public.categories (id, name, parent_id, type, frequency, school_id)
VALUES
  (1,  'Fees',         NULL, 'all', 'Yearly', public.ledger_school_id()),
  (2,  'Registration', 1,    'all', 'Yearly', public.ledger_school_id()),
  (3,  'Tuition',      1,    'all', 'Yearly', public.ledger_school_id()),
  (4,  'Hostel',       1,    'all', 'Yearly', public.ledger_school_id()),
  (5,  'Transport',    1,    'all', 'Yearly', public.ledger_school_id()),
  (6,  'Exam',         1,    'all', 'Yearly', public.ledger_school_id()),
  (7,  'Operations',   NULL, 'all', 'Yearly', public.ledger_school_id()),
  (8,  'Bank Deposit', 7,    'all', 'Yearly', public.ledger_school_id()),
  (9,  'Refreshment',  7,    'all', 'Yearly', public.ledger_school_id()),
  (10, 'Stationary',   7,    'all', 'Yearly', public.ledger_school_id()),
  (11, 'Equipment',    NULL, 'all', 'Yearly', public.ledger_school_id()),
  (12, 'Event',        NULL, 'all', 'Yearly', public.ledger_school_id()),
  (13, 'Medical',      NULL, 'all', 'Yearly', public.ledger_school_id())
ON CONFLICT (id) DO NOTHING;

SELECT setval(
  pg_get_serial_sequence('public.categories', 'id'),
  GREATEST(COALESCE((SELECT MAX(id) FROM public.categories), 1), 13),
  true
);

ALTER TABLE public.categories ENABLE TRIGGER trg_categories_ledger_context;

-- ---------------------------------------------------------------------------
-- 3. Align public.user_profiles schema & backfill active Ledger users
-- ---------------------------------------------------------------------------

ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS auth_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL;

ALTER TABLE public.user_profiles
  ALTER COLUMN profession SET DEFAULT 'Staff';

ALTER TABLE public.user_profiles
  ALTER COLUMN auth_user_id SET DEFAULT auth.uid();

INSERT INTO public.user_profiles (email, full_name, profession, auth_user_id)
SELECT
  u.email,
  COALESCE(NULLIF(btrim(u.name), ''), split_part(u.email, '@', 1)),
  initcap(a.app_role),
  u.id
FROM public.users u
JOIN public.app_access a
  ON a.user_id = u.id
 AND a.app_name = 'ledger'
 AND a.is_active = true
WHERE NULLIF(btrim(u.email), '') IS NOT NULL
ON CONFLICT (email) DO UPDATE SET
  auth_user_id = COALESCE(public.user_profiles.auth_user_id, EXCLUDED.auth_user_id),
  full_name = COALESCE(NULLIF(btrim(public.user_profiles.full_name), ''), EXCLUDED.full_name),
  profession = COALESCE(NULLIF(btrim(public.user_profiles.profession), ''), EXCLUDED.profession),
  updated_at = now();


-- Trigger functions are not public RPCs.
REVOKE ALL ON FUNCTION public.protect_ledger_activity_history() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.set_faculty_category_context() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.set_faculty_context() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.set_ledger_context() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.sync_fee_assignment_student_context() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.validate_faculty_payment_context() FROM PUBLIC,anon,authenticated;
-- Views must obey the caller's existing underlying table grants and RLS.
ALTER VIEW public.faculty_salary_register SET (security_invoker = true);
ALTER VIEW public.faculty_monthly_salary_report SET (security_invoker = true);
ALTER VIEW public.faculty_department_expense_report SET (security_invoker = true);
ALTER VIEW public.faculty_dashboard_summary SET (security_invoker = true);
-- Replace legacy public receipt access with private, authorized Ledger access.
UPDATE storage.buckets SET public=false WHERE id='receipts';
DROP POLICY IF EXISTS "Select receipts" ON storage.objects;
DROP POLICY IF EXISTS "Insert receipts" ON storage.objects;
DROP POLICY IF EXISTS "Update receipts" ON storage.objects;
DROP POLICY IF EXISTS "Delete receipts" ON storage.objects;
CREATE POLICY standalone_receipts_read ON storage.objects FOR SELECT TO authenticated
 USING(bucket_id='receipts' AND public.has_ledger_access());
CREATE POLICY standalone_receipts_insert ON storage.objects FOR INSERT TO authenticated
 WITH CHECK(bucket_id='receipts' AND public.is_ledger_accountant());
CREATE POLICY standalone_receipts_update ON storage.objects FOR UPDATE TO authenticated
 USING(bucket_id='receipts' AND public.is_ledger_accountant())
 WITH CHECK(bucket_id='receipts' AND public.is_ledger_accountant());
CREATE POLICY standalone_receipts_delete ON storage.objects FOR DELETE TO authenticated
 USING(bucket_id='receipts' AND public.is_ledger_admin());


-- Source: 12_academic_year_import.sql
-- Apply after migrations 01–11. Standard workbook imports are additive and atomic.

CREATE TABLE IF NOT EXISTS public.academic_import_batches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), school_id uuid NOT NULL REFERENCES public.schools(id),
 fingerprint text NOT NULL, filename text NOT NULL, payload jsonb NOT NULL,
 created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(school_id, fingerprint)
);
CREATE TABLE IF NOT EXISTS public.academic_enrollments (
 school_id uuid NOT NULL REFERENCES public.schools(id), student_code text NOT NULL,
 academic_year text NOT NULL CHECK (academic_year ~ '^[0-9]{4}-[0-9]{2}$'),
 details jsonb NOT NULL, batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, student_code, academic_year)
);
CREATE TABLE IF NOT EXISTS public.academic_import_assessments (
 school_id uuid NOT NULL REFERENCES public.schools(id), student_code text NOT NULL,
 academic_year text NOT NULL, fee_head text NOT NULL, details jsonb NOT NULL,
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, student_code, academic_year, fee_head)
);
CREATE TABLE IF NOT EXISTS public.academic_historical_payments (
 school_id uuid NOT NULL REFERENCES public.schools(id), payment_key text NOT NULL,
 student_code text NOT NULL, academic_year text NOT NULL, fee_head text NOT NULL,
 amount numeric NOT NULL CHECK(amount > 0), term text, receipt_number text,
 payment_date date, payment_method text, remarks text,
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 PRIMARY KEY(school_id, payment_key)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['academic_import_batches','academic_enrollments','academic_import_assessments','academic_historical_payments'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
  EXECUTE format('DROP POLICY IF EXISTS academic_import_read ON public.%I', t);
  EXECUTE format('CREATE POLICY academic_import_read ON public.%I FOR SELECT TO authenticated USING (school_id = public.ledger_school_id() AND public.has_ledger_access())', t);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
  EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
 END LOOP;
END $$;

CREATE OR REPLACE FUNCTION public.import_academic_workbook(p_school_id uuid, p_filename text, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
 v_school uuid := public.ledger_school_id(); v_batch uuid; v_existing jsonb;
 v_fingerprint text; r jsonb; v_parent integer; v_cat integer; v_student uuid;
 v_assigned numeric; v_discount numeric; v_gross numeric; v_agreed numeric;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM v_school OR NOT public.has_ledger_access()
    OR NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
  RAISE EXCEPTION 'Not authorized to import for this school';
 END IF;
 IF (p_payload->>'format_version') IS DISTINCT FROM '1'
    OR jsonb_typeof(p_payload->'Students') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_payload->'Fee_Assessments') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_payload->'Payments') IS DISTINCT FROM 'array' THEN
  RAISE EXCEPTION 'Invalid standard import payload';
 END IF;
 IF jsonb_array_length(p_payload->'Students') = 0 OR octet_length(p_payload::text) > 20000000 THEN
  RAISE EXCEPTION 'Empty or oversized workbook';
 END IF;
 -- Serialize imports per school, including differently packaged copies.
 PERFORM pg_advisory_xact_lock(hashtextextended(v_school::text, 0));
 v_fingerprint := md5(p_payload::text);
 SELECT id INTO v_batch FROM public.academic_import_batches WHERE school_id=v_school AND fingerprint=v_fingerprint;
 IF FOUND THEN RETURN jsonb_build_object('id',v_batch,'already_imported',true); END IF;
 INSERT INTO public.academic_import_batches(school_id,fingerprint,filename,payload,created_by)
 VALUES(v_school,v_fingerprint,p_filename,p_payload,auth.uid()) RETURNING id INTO v_batch;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Students') LOOP
  IF nullif(btrim(r->>'student_code'),'') IS NULL OR nullif(btrim(r->>'student_name'),'') IS NULL
     OR nullif(btrim(r->>'class'),'') IS NULL OR coalesce(r->>'status','') NOT IN ('active','inactive') THEN
   RAISE EXCEPTION 'Student code, name, class and valid status are required';
  END IF;
  IF coalesce(r->>'academic_year','') !~ '^[0-9]{4}-[0-9]{2}$'
     OR right(r->>'academic_year',2)::integer <> (left(r->>'academic_year',4)::integer + 1) % 100 THEN
   RAISE EXCEPTION 'Invalid academic year';
  END IF;
  SELECT details INTO v_existing FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year';
  IF FOUND AND v_existing <> r THEN RAISE EXCEPTION 'Conflicting existing enrollment: %',r->>'student_code'; END IF;
  SELECT id INTO v_student FROM public.students WHERE school_id=v_school AND admission_number=r->>'student_code';
  IF FOUND THEN
   IF EXISTS(SELECT 1 FROM public.students WHERE id=v_student AND lower(regexp_replace(btrim(name),'\s+',' ','g')) <> lower(regexp_replace(btrim(r->>'student_name'),'\s+',' ','g'))) THEN
    RAISE EXCEPTION 'Student code belongs to a different name: %',r->>'student_code';
   END IF;
  ELSE
   INSERT INTO public.students(school_id,admission_number,name,class,section,roll_number,father_name,phone,status)
   VALUES(v_school,r->>'student_code',r->>'student_name',r->>'class',r->>'section',r->>'roll_number',r->>'parent_name',r->>'phone',r->>'status') RETURNING id INTO v_student;
  END IF;
  -- Only directory records already managed by this importer follow their newest enrollment.
  IF EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code')
     AND NOT EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year > r->>'academic_year') THEN
   UPDATE public.students SET class=r->>'class', section=r->>'section', roll_number=r->>'roll_number', status=r->>'status' WHERE id=v_student;
  END IF;
  INSERT INTO public.academic_enrollments VALUES(v_school,r->>'student_code',r->>'academic_year',r,v_batch) ON CONFLICT DO NOTHING;
 END LOOP;
 SELECT id INTO v_parent FROM public.categories WHERE school_id=v_school AND lower(name)='fees' AND parent_id IS NULL LIMIT 1;
 IF v_parent IS NULL THEN RAISE EXCEPTION 'Fees parent category is missing'; END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Fee_Assessments') LOOP
  IF NOT EXISTS(SELECT 1 FROM public.academic_enrollments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year')
     OR nullif(btrim(r->>'fee_head'),'') IS NULL OR jsonb_typeof(r->'agreed_amount') IS DISTINCT FROM 'number' THEN
   RAISE EXCEPTION 'Invalid assessment or missing enrollment';
  END IF;
  v_agreed := (r->>'agreed_amount')::numeric;
  IF v_agreed < 0 THEN RAISE EXCEPTION 'Negative agreed fee'; END IF;
  v_gross := nullif(r->>'gross_amount','')::numeric; v_discount := nullif(r->>'discount_amount','')::numeric;
  -- Preserve the agreed fee, even when the source discount arithmetic is inconsistent.
  IF v_gross >= 0 AND v_discount >= 0 AND abs(v_gross-v_discount-v_agreed) <= .01 THEN
   v_assigned := v_gross;
  ELSE v_assigned := v_agreed; v_discount := 0; END IF;
  SELECT details INTO v_existing FROM public.academic_import_assessments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_head=lower(r->>'fee_head');
  IF FOUND AND v_existing <> r THEN RAISE EXCEPTION 'Conflicting existing assessment: %',r->>'student_code'; END IF;
  SELECT id INTO v_cat FROM public.categories WHERE school_id=v_school AND parent_id=v_parent AND lower(name)=lower(r->>'fee_head') LIMIT 1;
  IF v_cat IS NULL THEN
   INSERT INTO public.categories(school_id,name,parent_id,type,frequency) VALUES(v_school,r->>'fee_head',v_parent,'all','Yearly') RETURNING id INTO v_cat;
  END IF;
  IF EXISTS(SELECT 1 FROM public.student_fee_assignments WHERE school_id=v_school AND student_id=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_category_id=v_cat
   AND (abs(assigned_amount-v_assigned)>.01 OR abs(coalesce(discount_amount,0)-coalesce(v_discount,0))>.01)) THEN
   RAISE EXCEPTION 'Existing fee assignment differs; review it before importing';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.student_fee_assignments WHERE school_id=v_school AND student_id=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_category_id=v_cat) THEN
   INSERT INTO public.student_fee_assignments(school_id,student_id,academic_year,fee_category_id,assigned_amount,discount_amount,remarks)
   VALUES(v_school,r->>'student_code',r->>'academic_year',v_cat,v_assigned,coalesce(v_discount,0),coalesce(r->>'remarks',''));
  END IF;
  INSERT INTO public.academic_import_assessments VALUES(v_school,r->>'student_code',r->>'academic_year',lower(r->>'fee_head'),r,v_batch) ON CONFLICT DO NOTHING;
 END LOOP;
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Payments') LOOP
  IF nullif(btrim(r->>'payment_key'),'') IS NULL OR jsonb_typeof(r->'amount') IS DISTINCT FROM 'number'
     OR (r->>'amount')::numeric <= 0 OR coalesce(r->>'term','') NOT IN ('','1','2','3')
     OR NOT EXISTS(SELECT 1 FROM public.academic_import_assessments WHERE school_id=v_school AND student_code=r->>'student_code' AND academic_year=r->>'academic_year' AND fee_head=lower(r->>'fee_head')) THEN
   RAISE EXCEPTION 'Invalid payment or missing assessment';
  END IF;
  IF nullif(r->>'payment_date','') IS NOT NULL AND (r->>'payment_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Use ISO payment dates'; END IF;
  SELECT jsonb_build_object('student_code',student_code,'academic_year',academic_year,'fee_head',fee_head,'amount',amount,'term',coalesce(term,''),'receipt_number',coalesce(receipt_number,''),'payment_date',coalesce(payment_date::text,''),'payment_method',coalesce(payment_method,''),'remarks',coalesce(remarks,''),'payment_key',payment_key)
   INTO v_existing FROM public.academic_historical_payments WHERE school_id=v_school AND payment_key=r->>'payment_key';
  IF FOUND THEN
   IF v_existing <> r THEN RAISE EXCEPTION 'Payment key has conflicting content: %',r->>'payment_key'; END IF;
   CONTINUE;
  END IF;
  -- Never silently double count a receipt that is already in either payment store.
  IF nullif(r->>'receipt_number','') IS NOT NULL AND (
   EXISTS(SELECT 1 FROM public.fee_payments WHERE school_id=v_school AND academic_year=r->>'academic_year' AND lower(fee_type)=lower(r->>'fee_head') AND lower(btrim(receipt_number))=lower(r->>'receipt_number') AND coalesce(status,'completed') NOT IN ('void','reversed')) OR
   EXISTS(SELECT 1 FROM public.transactions WHERE school_id=v_school AND type='income' AND main_category='Fees' AND coalesce(is_deleted,false)=false AND lower(sub_category)=lower(r->>'fee_head') AND lower(btrim(reference))=lower(r->>'receipt_number')) OR
   EXISTS(SELECT 1 FROM public.academic_historical_payments WHERE school_id=v_school AND academic_year=r->>'academic_year' AND lower(fee_head)=lower(r->>'fee_head') AND lower(btrim(receipt_number))=lower(r->>'receipt_number'))) THEN
   RAISE EXCEPTION 'Receipt already exists; resolve duplicate: %',r->>'receipt_number';
  END IF;
  INSERT INTO public.academic_historical_payments(school_id,payment_key,student_code,academic_year,fee_head,amount,term,receipt_number,payment_date,payment_method,remarks,batch_id)
   VALUES(v_school,r->>'payment_key',r->>'student_code',r->>'academic_year',r->>'fee_head',(r->>'amount')::numeric,r->>'term',r->>'receipt_number',nullif(r->>'payment_date','')::date,r->>'payment_method',r->>'remarks',v_batch);
 END LOOP;
 RETURN jsonb_build_object('id',v_batch,'already_imported',false);
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook(uuid,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_academic_workbook(uuid,text,jsonb) TO authenticated;
-- Preserve the migration-09 posting contract while including historical balances
-- in backend overpayment/receipt checks. Same school lock serializes with imports.
CREATE OR REPLACE FUNCTION public.record_student_fee_payment(
  p_student_id uuid,
  p_academic_year text,
  p_fee_assignment_id integer DEFAULT NULL,
  p_fee_category_id integer DEFAULT NULL,
  p_fee_month text DEFAULT '',
  p_payment_date date DEFAULT CURRENT_DATE,
  p_amount numeric DEFAULT NULL,
  p_payment_mode text DEFAULT 'cash',
  p_receipt_number text DEFAULT NULL,
  p_reference_number text DEFAULT NULL,
  p_remarks text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_user_id uuid;
  v_user_email text;
  v_user_name text;
  v_school_id uuid;
  v_student record;
  v_assign record;
  v_fee_type text;
  v_net_assigned numeric(14,2);
  v_already_paid numeric(14,2);
  v_prev_balance numeric(14,2);
  v_rem_balance numeric(14,2);
  v_normalized_mode text;
  v_receipt text;
  v_tx_id integer;
  v_payment_id uuid;
  v_particulars text;
  v_tx_json jsonb;
BEGIN
  v_user_id := auth.uid();
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'LEDGER_AUTH_REQUIRED: Please sign in to record fee payments.';
  END IF;

  IF NOT public.has_ledger_access() THEN
    RAISE EXCEPTION 'LEDGER_ACCESS_DENIED: Active Ledger access required.';
  END IF;

  IF NOT (public.is_ledger_accountant() OR public.is_ledger_admin()) THEN
    RAISE EXCEPTION 'LEDGER_PERMISSION_DENIED: Only authorized accountants or admins can record fee payments.';
  END IF;

  v_school_id := public.ledger_school_id();
  PERFORM pg_advisory_xact_lock(hashtextextended(v_school_id::text, 0));

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT: Payment amount must be greater than zero.';
  END IF;

  v_receipt := btrim(COALESCE(p_receipt_number, ''));
  IF v_receipt = '' THEN
    RAISE EXCEPTION 'RECEIPT_REQUIRED: Receipt number is required.';
  END IF;

  IF p_academic_year IS NULL OR btrim(p_academic_year) = '' THEN
    RAISE EXCEPTION 'ACADEMIC_YEAR_REQUIRED: Academic year is required.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.academic_historical_payments
    WHERE school_id = v_school_id AND lower(btrim(receipt_number)) = lower(v_receipt)) THEN
    RAISE EXCEPTION 'DUPLICATE_RECEIPT: Historical receipt already exists: %', v_receipt;
  END IF;

  -- Check unique receipt number
  IF EXISTS (
    SELECT 1 FROM public.fee_payments
    WHERE school_id = v_school_id
      AND lower(btrim(receipt_number)) = lower(v_receipt)
      AND status = 'completed'
  ) OR EXISTS (
    SELECT 1 FROM public.transactions
    WHERE school_id = v_school_id
      AND is_deleted = false
      AND type = 'income'
      AND main_category = 'Fees'
      AND lower(btrim(COALESCE(reference, ''))) = lower(v_receipt)
  ) THEN
    RAISE EXCEPTION 'DUPLICATE_RECEIPT: Receipt number "%" already exists.', v_receipt;
  END IF;

  -- Lookup & validate student
  SELECT id, admission_number, name, class, section, status, school_id
  INTO v_student
  FROM public.students
  WHERE id = p_student_id;

  IF v_student.id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_NOT_FOUND: Selected student record does not exist.';
  END IF;

  IF v_student.school_id <> v_school_id THEN
    RAISE EXCEPTION 'STUDENT_SCHOOL_MISMATCH: Student belongs to a different school.';
  END IF;

  IF v_student.status <> 'active' THEN
    RAISE EXCEPTION 'INACTIVE_STUDENT: Cannot collect fees for inactive student % (%).', v_student.name, v_student.admission_number;
  END IF;

  -- Resolve & lock assignment
  IF p_fee_assignment_id IS NOT NULL THEN
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE id = p_fee_assignment_id
      AND school_id = v_school_id
    FOR UPDATE;
  ELSE
    SELECT *
    INTO v_assign
    FROM public.student_fee_assignments
    WHERE school_id = v_school_id
      AND (student_uuid = p_student_id OR student_id = v_student.admission_number)
      AND academic_year = p_academic_year
      AND fee_category_id = p_fee_category_id
    FOR UPDATE;
  END IF;

  IF v_assign.id IS NULL THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_NOT_FOUND: Student has no fee assignment for the selected fee head and academic year.';
  END IF;

  IF (v_assign.student_uuid IS NOT NULL AND v_assign.student_uuid <> p_student_id)
     OR (v_assign.student_uuid IS NULL AND v_assign.student_id <> v_student.admission_number) THEN
    RAISE EXCEPTION 'FEE_ASSIGNMENT_MISMATCH: Fee assignment does not belong to selected student.';
  END IF;

  SELECT name INTO v_fee_type
  FROM public.categories
  WHERE id = v_assign.fee_category_id;

  IF v_fee_type IS NULL THEN
    RAISE EXCEPTION 'FEE_CATEGORY_NOT_FOUND: Fee category does not exist.';
  END IF;

  v_net_assigned := GREATEST(0, COALESCE(v_assign.assigned_amount, 0) - COALESCE(v_assign.discount_amount, 0));

  SELECT COALESCE(SUM(fp.amount), 0)
  INTO v_already_paid
  FROM public.fee_payments fp
  JOIN public.transactions t ON t.id = fp.transaction_id
  WHERE fp.school_id = v_school_id
    AND (fp.fee_assignment_id = v_assign.id OR (
      fp.student_admission_number = v_student.admission_number
      AND fp.academic_year = v_assign.academic_year
      AND fp.fee_category_id = v_assign.fee_category_id
    ))
    AND fp.status = 'completed'
    AND t.is_deleted = false;

  SELECT v_already_paid + COALESCE(SUM(amount), 0) INTO v_already_paid
  FROM public.academic_historical_payments
  WHERE school_id = v_school_id AND student_code = v_student.admission_number
    AND academic_year = v_assign.academic_year AND lower(fee_head) = lower(v_fee_type);

  v_prev_balance := GREATEST(0, v_net_assigned - v_already_paid);

  IF p_amount > v_prev_balance THEN
    RAISE EXCEPTION 'OVERPAYMENT_REJECTED: Payment ₹% exceeds outstanding balance ₹% for %.', p_amount, v_prev_balance, v_fee_type;
  END IF;

  v_rem_balance := v_prev_balance - p_amount;

  -- Normalize payment mode
  v_normalized_mode := lower(trim(COALESCE(p_payment_mode, 'cash')));
  IF v_normalized_mode IN ('bank', 'bank_transfer', 'bank transfer', 'neft', 'rtgs', 'imps') THEN
    v_normalized_mode := 'bank_transfer';
  ELSIF v_normalized_mode IN ('cheque', 'check') THEN
    v_normalized_mode := 'cheque';
  ELSIF v_normalized_mode IN ('upi', 'qr') THEN
    v_normalized_mode := 'upi';
  ELSIF v_normalized_mode = 'cash' THEN
    v_normalized_mode := 'cash';
  ELSE
    v_normalized_mode := 'other';
  END IF;

  SELECT u.email, COALESCE(up.full_name, u.email)
  INTO v_user_email, v_user_name
  FROM public.users u
  LEFT JOIN public.user_profiles up ON up.email = u.email
  WHERE u.id = v_user_id;

  v_user_email := COALESCE(v_user_email, v_user_id::text);
  v_user_name := COALESCE(v_user_name, v_user_email);

  v_particulars := v_fee_type || ' Fee - ' || v_student.name || ' (' || v_student.admission_number || ')';
  IF COALESCE(btrim(p_fee_month), '') <> '' THEN
    v_particulars := v_particulars || ' [' || btrim(p_fee_month) || ']';
  END IF;
  IF COALESCE(btrim(p_remarks), '') <> '' THEN
    v_particulars := v_particulars || ' - ' || btrim(p_remarks);
  END IF;

  SELECT COALESCE(
    CASE
      WHEN pg_get_serial_sequence('public.transactions', 'id') IS NOT NULL
      THEN nextval(pg_get_serial_sequence('public.transactions', 'id'))
      ELSE (SELECT COALESCE(MAX(id), 0) + 1 FROM public.transactions)
    END,
    1
  ) INTO v_tx_id;

  INSERT INTO public.transactions (
    id, school_id, type, date, reference, particulars, amount, head,
    main_category, sub_category, tags, bank_amount, cheque_count,
    student_id, payment_mode, user_id, created_by, updated_by, is_deleted
  ) VALUES (
    v_tx_id,
    v_school_id,
    'income',
    COALESCE(p_payment_date, CURRENT_DATE),
    v_receipt,
    v_particulars,
    p_amount,
    'Fees',
    'Fees',
    v_fee_type,
    ARRAY[v_normalized_mode],
    CASE WHEN v_normalized_mode IN ('bank_transfer', 'upi', 'cheque') THEN p_amount ELSE 0 END,
    CASE WHEN v_normalized_mode = 'cheque' THEN 1 ELSE 0 END,
    p_student_id,
    v_normalized_mode,
    v_user_id,
    v_user_email,
    v_user_email,
    false
  );

  INSERT INTO public.fee_payments (
    id, transaction_id, school_id, student_id, student_admission_number,
    fee_assignment_id, fee_category_id, academic_year, fee_month, fee_type,
    amount, payment_date, payment_mode, receipt_number, reference_number,
    remarks, status, created_by, updated_by
  ) VALUES (
    gen_random_uuid(),
    v_tx_id,
    v_school_id,
    p_student_id,
    v_student.admission_number,
    v_assign.id,
    v_assign.fee_category_id,
    v_assign.academic_year,
    COALESCE(btrim(p_fee_month), ''),
    v_fee_type,
    p_amount,
    COALESCE(p_payment_date, CURRENT_DATE),
    v_normalized_mode,
    v_receipt,
    NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'completed',
    v_user_id,
    v_user_id
  )
  RETURNING id INTO v_payment_id;

  v_tx_json := jsonb_build_object(
    'id', v_tx_id,
    'type', 'income',
    'date', COALESCE(p_payment_date, CURRENT_DATE),
    'reference', v_receipt,
    'particulars', v_particulars,
    'amount', p_amount,
    'mainCategory', 'Fees',
    'subCategory', v_fee_type,
    'paymentMode', v_normalized_mode,
    'studentId', p_student_id,
    'admissionNumber', v_student.admission_number
  );

  INSERT INTO public.transaction_revisions (
    id, school_id, transaction_id, action, old_values, new_values, user_id, created_by
  ) VALUES (
    gen_random_uuid(), v_school_id, v_tx_id, 'CREATE', NULL, v_tx_json, v_user_id, v_user_email
  );

  INSERT INTO public.activity_history (
    id, school_id, date, time, user_name, user_email, user_id, auth_user_id,
    activity_type, transaction_id, description, device_status, sync_status
  ) VALUES (
    gen_random_uuid(),
    v_school_id,
    COALESCE(p_payment_date, CURRENT_DATE),
    to_char(clock_timestamp(), 'HH12:MI:SS AM'),
    v_user_name,
    v_user_email,
    v_user_id,
    v_user_id,
    'Collect Student Fee',
    v_tx_id,
    'Collected ₹' || p_amount::text || ' (' || v_fee_type || ') from ' || v_student.name || ' [' || v_student.admission_number || '], Receipt #' || v_receipt,
    'Online',
    'synced'
  );

  RETURN jsonb_build_object(
    'payment_id', v_payment_id,
    'transaction_id', v_tx_id,
    'student_id', p_student_id,
    'admission_number', v_student.admission_number,
    'fee_assignment_id', v_assign.id,
    'fee_category_id', v_assign.fee_category_id,
    'fee_type', v_fee_type,
    'academic_year', v_assign.academic_year,
    'fee_month', COALESCE(btrim(p_fee_month), ''),
    'payment_date', COALESCE(p_payment_date, CURRENT_DATE),
    'amount', p_amount,
    'payment_mode', v_normalized_mode,
    'receipt_number', v_receipt,
    'reference_number', NULLIF(btrim(COALESCE(p_reference_number, '')), ''),
    'remarks', NULLIF(btrim(COALESCE(p_remarks, '')), ''),
    'previous_balance', v_prev_balance,
    'remaining_balance', v_rem_balance,
    'created_by', v_user_email
  );
END;
$$;
REVOKE ALL ON FUNCTION public.record_student_fee_payment(uuid,text,integer,integer,text,date,numeric,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_student_fee_payment(uuid,text,integer,integer,text,date,numeric,text,text,text,text) TO authenticated;


-- Source: 13_academic_import_tags_and_cleanup.sql
-- Apply after 12. Tags and ownership journals support reviewed bulk cleanup.

ALTER TABLE public.academic_import_batches
 ADD COLUMN IF NOT EXISTS import_tag text,
 ADD COLUMN IF NOT EXISTS tag_prefix text,
 ADD COLUMN IF NOT EXISTS tag_date date,
 ADD COLUMN IF NOT EXISTS cleanup_supported boolean NOT NULL DEFAULT false,
 ADD COLUMN IF NOT EXISTS deleted_at timestamptz,
 ADD COLUMN IF NOT EXISTS deleted_by uuid;
UPDATE public.academic_import_batches
 SET import_tag='Legacy-'||created_at::date::text, tag_prefix='Legacy', tag_date=created_at::date
 WHERE import_tag IS NULL;
ALTER TABLE public.academic_import_batches DROP CONSTRAINT IF EXISTS academic_import_batches_school_id_fingerprint_key;
CREATE UNIQUE INDEX IF NOT EXISTS academic_import_batches_active_fingerprint
 ON public.academic_import_batches(school_id,fingerprint) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS academic_import_batches_tag ON public.academic_import_batches(school_id,import_tag) WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS public.academic_import_changes (
 batch_id uuid NOT NULL REFERENCES public.academic_import_batches(id),
 school_id uuid NOT NULL REFERENCES public.schools(id),
 entity text NOT NULL CHECK(entity IN ('students','categories','student_fee_assignments')),
 record_id text NOT NULL, before_row jsonb, after_row jsonb NOT NULL,
 change_order bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
 PRIMARY KEY(batch_id,entity,record_id)
);
ALTER TABLE public.academic_import_changes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.academic_import_changes FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.academic_import_changes TO authenticated;
DROP POLICY IF EXISTS academic_import_changes_read ON public.academic_import_changes;
CREATE POLICY academic_import_changes_read ON public.academic_import_changes FOR SELECT TO authenticated
 USING(school_id=public.ledger_school_id() AND public.has_ledger_access());

CREATE OR REPLACE FUNCTION public.academic_import_record_key(p_entity text,p_row jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path=public,pg_temp AS $$
 SELECT CASE p_entity
 WHEN 'students' THEN jsonb_build_array(p_row->>'school_id',p_row->>'admission_number')
 WHEN 'categories' THEN jsonb_build_array(p_row->>'school_id',lower(p_row->>'name'),p_row->>'parent_id')
 WHEN 'student_fee_assignments' THEN jsonb_build_array(p_row->>'school_id',p_row->>'student_id',p_row->>'academic_year',p_row->>'fee_category_id') END;
$$;
REVOKE ALL ON FUNCTION public.academic_import_record_key(text,jsonb) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_deleted_academic_import()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_key jsonb;
BEGIN
 IF current_setting('ledger.academic_import_write',true)='on' THEN RETURN NEW; END IF;
 v_key:=public.academic_import_record_key(TG_TABLE_NAME,to_jsonb(NEW));
 IF EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE b.deleted_at IS NOT NULL AND c.before_row IS NULL AND c.entity=TG_TABLE_NAME AND public.academic_import_record_key(c.entity,c.after_row)=v_key)
   AND NOT EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE b.deleted_at IS NULL AND c.before_row IS NULL AND c.entity=TG_TABLE_NAME AND public.academic_import_record_key(c.entity,c.after_row)=v_key) THEN
  RAISE EXCEPTION 'Deleted import record cannot be restored by stale sync. Reimport it through the tagged workbook importer.';
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_deleted_academic_import() FROM PUBLIC,anon,authenticated;
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['students','categories','student_fee_assignments'] LOOP
  EXECUTE format('DROP TRIGGER IF EXISTS guard_deleted_academic_import ON public.%I',t);
  EXECUTE format('CREATE TRIGGER guard_deleted_academic_import BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.guard_deleted_academic_import()',t);
 END LOOP;
END $$;

-- Snapshot only rows touched by a payload. Helpers cannot be called by clients.
CREATE OR REPLACE FUNCTION public.academic_import_snapshot(p_school uuid,p_payload jsonb)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=public,pg_temp AS $$
 SELECT jsonb_build_object(
 'students',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM public.students s WHERE s.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Students') r WHERE r->>'student_code'=s.admission_number)),'[]'::jsonb),
 'categories',coalesce((SELECT jsonb_agg(to_jsonb(c)) FROM public.categories c WHERE c.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Fee_Assessments') r WHERE lower(r->>'fee_head')=lower(c.name))),'[]'::jsonb),
 'student_fee_assignments',coalesce((SELECT jsonb_agg(to_jsonb(a)) FROM public.student_fee_assignments a
   JOIN public.categories c ON c.id=a.fee_category_id WHERE a.school_id=p_school
   AND EXISTS(SELECT 1 FROM jsonb_array_elements(p_payload->'Fee_Assessments') r
     WHERE r->>'student_code'=a.student_id AND r->>'academic_year'=a.academic_year AND lower(r->>'fee_head')=lower(c.name))),'[]'::jsonb));
$$;
REVOKE ALL ON FUNCTION public.academic_import_snapshot(uuid,jsonb) FROM PUBLIC,anon,authenticated;

DO $$ DECLARE definition text; BEGIN
 IF to_regprocedure('public.import_academic_workbook_core(uuid,text,jsonb)') IS NULL THEN
  ALTER FUNCTION public.import_academic_workbook(uuid,text,jsonb) RENAME TO import_academic_workbook_core;
 ELSIF to_regprocedure('public.import_academic_workbook(uuid,text,jsonb)') IS NOT NULL THEN
  -- Migration 12 may have been reapplied. Keep only the tagged public overload;
  -- its defaults also support legacy three-argument callers.
  DROP FUNCTION public.import_academic_workbook(uuid,text,jsonb);
 END IF;
 SELECT pg_get_functiondef('public.import_academic_workbook_core(uuid,text,jsonb)'::regprocedure) INTO definition;
 definition:=replace(definition,'WHERE school_id=v_school AND fingerprint=v_fingerprint;',
   'WHERE school_id=v_school AND fingerprint=v_fingerprint AND deleted_at IS NULL;');
 IF position('fingerprint=v_fingerprint AND deleted_at IS NULL' IN definition)=0 THEN
  RAISE EXCEPTION 'Unexpected migration 12 importer definition; install the current migration 12 before migration 13'; END IF;
 EXECUTE definition;
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook_core(uuid,text,jsonb) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.import_academic_workbook(
 p_school_id uuid,p_filename text,p_payload jsonb,p_tag_prefix text DEFAULT 'Import',p_tag_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_before jsonb; v_after jsonb; v_result jsonb; v_batch uuid; v_entity text; v_tag text; v_previous_setting text;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to import for this school'; END IF;
 IF p_tag_prefix IS NULL OR length(btrim(p_tag_prefix)) NOT BETWEEN 1 AND 80 OR p_tag_prefix ~ '[[:cntrl:]]' OR p_tag_date IS NULL THEN
  RAISE EXCEPTION 'Enter an import tag prefix (1–80 characters) and date'; END IF;
 v_tag:=btrim(p_tag_prefix)||'-'||to_char(p_tag_date,'YYYY-MM-DD');
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 v_before:=public.academic_import_snapshot(p_school_id,p_payload);
 v_previous_setting:=current_setting('ledger.academic_import_write',true);
 PERFORM set_config('ledger.academic_import_write','on',true);
 v_result:=public.import_academic_workbook_core(p_school_id,p_filename,p_payload);
 PERFORM set_config('ledger.academic_import_write',coalesce(v_previous_setting,''),true);
 v_batch:=(v_result->>'id')::uuid;
 IF NOT (v_result->>'already_imported')::boolean THEN
  v_after:=public.academic_import_snapshot(p_school_id,p_payload);
  FOREACH v_entity IN ARRAY ARRAY['students','categories','student_fee_assignments'] LOOP
   INSERT INTO public.academic_import_changes(batch_id,school_id,entity,record_id,before_row,after_row)
   SELECT v_batch,p_school_id,v_entity,a->>'id',b,a
   FROM jsonb_array_elements(v_after->v_entity) a
   LEFT JOIN LATERAL (SELECT value b FROM jsonb_array_elements(v_before->v_entity) WHERE value->>'id'=a->>'id') previous ON true
   WHERE b IS NULL OR b-'updated_at' IS DISTINCT FROM a-'updated_at';
  END LOOP;
  UPDATE public.academic_import_batches SET import_tag=v_tag,tag_prefix=btrim(p_tag_prefix),tag_date=p_tag_date,cleanup_supported=true,created_at=clock_timestamp() WHERE id=v_batch;
 END IF;
 RETURN v_result||jsonb_build_object('import_tag',(SELECT import_tag FROM public.academic_import_batches WHERE id=v_batch));
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) TO authenticated;

CREATE OR REPLACE FUNCTION public.list_academic_imports(p_school_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access() THEN RAISE EXCEPTION 'Not authorized for this school'; END IF;
 RETURN coalesce((SELECT jsonb_agg(row_to_json(r) ORDER BY r.created_at DESC,r.id) FROM (
  SELECT b.id,b.import_tag,b.filename,b.created_at,b.cleanup_supported,
   (SELECT count(*) FROM public.academic_enrollments e WHERE e.batch_id=b.id) enrollments,
   (SELECT count(*) FROM public.academic_import_assessments a WHERE a.batch_id=b.id) assessments,
   (SELECT count(*) FROM public.academic_historical_payments p WHERE p.batch_id=b.id) payments,
   (SELECT count(*) FROM public.academic_import_changes c WHERE c.batch_id=b.id AND c.entity='students' AND c.before_row IS NULL) new_students
  FROM public.academic_import_batches b WHERE b.school_id=p_school_id AND b.deleted_at IS NULL
 ) r),'[]'::jsonb);
END $$;
REVOKE ALL ON FUNCTION public.list_academic_imports(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_academic_imports(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_academic_imports(p_school_id uuid,p_batch_ids uuid[],p_preview boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE
 v_ids uuid[]; v_blockers jsonb:='[]'; v_counts jsonb; v_current jsonb; v_row record; v_fk record;
 v_condition text; v_skip text; v_exists boolean; v_before jsonb; v_after jsonb;
 v_student public.students%ROWTYPE; v_result jsonb; v_count integer;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
   OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to delete imports for this school'; END IF;
 IF p_preview IS NULL OR p_batch_ids IS NULL OR cardinality(p_batch_ids) NOT BETWEEN 1 AND 100 OR array_position(p_batch_ids,NULL) IS NOT NULL THEN
  RAISE EXCEPTION 'Select 1–100 imports'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 IF NOT p_preview THEN LOCK TABLE public.fee_payments,public.transactions IN SHARE MODE; END IF;
 SELECT array_agg(DISTINCT id) INTO v_ids FROM public.academic_import_batches WHERE school_id=p_school_id AND id=ANY(p_batch_ids);
 IF cardinality(v_ids) IS DISTINCT FROM (SELECT count(DISTINCT x)::int FROM unnest(p_batch_ids) x) THEN RAISE EXCEPTION 'Import not found in this school'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NULL) THEN
  RETURN jsonb_build_object('already_deleted',true,'can_delete',false,'blockers','[]'::jsonb,'counts','{}'::jsonb); END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NOT NULL) THEN RAISE EXCEPTION 'Selection includes an already deleted import; refresh the list'; END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND NOT cleanup_supported) THEN
  v_blockers:=v_blockers||jsonb_build_array('An older import has no ownership journal. It requires manual reconciliation.'); END IF;
 -- Compare current records against the newest selected change. Ignore sync-only timestamps.
 FOR v_row IN SELECT DISTINCT ON(c.entity,c.record_id) c.* FROM public.academic_import_changes c
  JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY c.entity,c.record_id,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN
   v_blockers:=v_blockers||jsonb_build_array(format('%s record %s changed after import; it will not be removed.',v_row.entity,v_row.record_id));
  END IF;
 END LOOP;
 -- The importer also owns its academic snapshots: detect edits before deleting them.
 FOR v_row IN SELECT e.*,b.payload FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id WHERE e.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Students') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported enrollment was modified after import.'); END IF;
 END LOOP;
 FOR v_row IN SELECT a.*,b.payload FROM public.academic_import_assessments a JOIN public.academic_import_batches b ON b.id=a.batch_id WHERE a.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Fee_Assessments') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported assessment was modified after import.'); END IF;
  IF EXISTS(SELECT 1 FROM public.academic_historical_payments p WHERE p.school_id=p_school_id AND p.student_code=v_row.student_code AND p.academic_year=v_row.academic_year AND lower(p.fee_head)=v_row.fee_head AND NOT(p.batch_id=ANY(v_ids))) THEN
   v_blockers:=v_blockers||jsonb_build_array('Another import has payments against a selected assessment. Select that import too.'); END IF;
 END LOOP;
 FOR v_row IN SELECT p.*,b.payload FROM public.academic_historical_payments p JOIN public.academic_import_batches b ON b.id=p.batch_id WHERE p.batch_id=ANY(v_ids) LOOP
  v_after:=jsonb_build_object('payment_key',v_row.payment_key,'student_code',v_row.student_code,'academic_year',v_row.academic_year,'fee_head',v_row.fee_head,'amount',v_row.amount,
   'term',coalesce(v_row.term,''),'receipt_number',coalesce(v_row.receipt_number,''),'payment_date',coalesce(v_row.payment_date::text,''),'payment_method',coalesce(v_row.payment_method,''),'remarks',coalesce(v_row.remarks,''));
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Payments') r WHERE r=v_after) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported historical payment was modified after import.'); END IF;
 END LOOP;
 -- Check actual FK references, including shared-app tables with ON DELETE CASCADE.
 -- References to other selected, import-created rows are the only ones ignored.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.before_row IS NULL LOOP
  FOR v_fk IN SELECT co.conrelid,co.conkey,co.confkey,co.confrelid,ns.nspname child_schema,cl.relname child_table
    FROM pg_constraint co JOIN pg_class cl ON cl.oid=co.conrelid JOIN pg_namespace ns ON ns.oid=cl.relnamespace
    WHERE co.contype='f' AND co.confrelid=format('public.%I',v_row.entity)::regclass LOOP
   SELECT string_agg(format('to_jsonb(child)->>%L = $1->>%L',ca.attname,pa.attname),' AND ')
    INTO v_condition FROM unnest(v_fk.conkey,v_fk.confkey) keys(child_key,parent_key)
    JOIN pg_attribute ca ON ca.attrelid=v_fk.conrelid AND ca.attnum=keys.child_key
    JOIN pg_attribute pa ON pa.attrelid=v_fk.confrelid AND pa.attnum=keys.parent_key;
   v_skip:='';
   IF v_fk.child_schema='public' AND v_fk.child_table IN ('students','categories','student_fee_assignments') THEN
    v_skip:=format(' AND NOT EXISTS(SELECT 1 FROM public.academic_import_changes owned WHERE owned.batch_id=ANY($2) AND owned.entity=%L AND owned.before_row IS NULL AND owned.record_id=to_jsonb(child)->>''id'')',v_fk.child_table);
   END IF;
   EXECUTE format('SELECT EXISTS(SELECT 1 FROM %I.%I child WHERE %s%s)',v_fk.child_schema,v_fk.child_table,v_condition,v_skip) INTO v_exists USING v_row.after_row,v_ids;
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array(format('%s record %s is used by %s. Resolve the dependent records first.',v_row.entity,v_row.record_id,v_fk.child_table)); END IF;
  END LOOP;
 END LOOP;
 -- Some legacy financial tables reference category names rather than foreign keys.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='categories' AND c.before_row IS NULL LOOP
  IF EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND lower(t.main_category)='fees' AND lower(t.sub_category)=lower(v_row.after_row->>'name')) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by ledger transactions.'); END IF;
  IF to_regclass('public.fee_structures') IS NOT NULL THEN
   EXECUTE 'SELECT EXISTS(SELECT 1 FROM public.fee_structures WHERE school_id=$1 AND lower(fee_type)=lower($2))' INTO v_exists USING p_school_id,v_row.after_row->>'name';
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by a fee structure.'); END IF;
  END IF;
 END LOOP;
 -- Also cover legacy references when a deployment lacks foreign keys.
 IF EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.student_fee_assignments a ON a.id::text=c.record_id
   JOIN public.fee_payments p ON p.school_id=a.school_id AND (p.fee_assignment_id=a.id OR (p.student_admission_number=a.student_id AND p.academic_year=a.academic_year AND p.fee_category_id=a.fee_category_id))
   WHERE c.batch_id=ANY(v_ids) AND c.entity='student_fee_assignments') THEN
  v_blockers:=v_blockers||jsonb_build_array('A selected fee assignment has live payment history; reverse/reconcile it before cleanup.'); END IF;
 FOR v_row IN SELECT c.*,b.created_at FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE c.batch_id=ANY(v_ids) AND c.entity='students' LOOP
  IF EXISTS(SELECT 1 FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id
    WHERE e.school_id=p_school_id AND e.student_code=v_row.after_row->>'admission_number' AND NOT(e.batch_id=ANY(v_ids))
     AND (v_row.before_row IS NULL OR b.created_at>v_row.created_at)) THEN
   v_blockers:=v_blockers||jsonb_build_array('A student is used by another later import. Select that import too.'); END IF;
  IF v_row.before_row IS NULL AND (EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND t.student_id::text=v_row.record_id)
     OR EXISTS(SELECT 1 FROM public.fee_payments p WHERE p.school_id=p_school_id AND (p.student_id::text=v_row.record_id OR p.student_admission_number=v_row.after_row->>'admission_number'))) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created student has ledger/payment history and cannot be deleted.'); END IF;
 END LOOP;
 SELECT jsonb_build_object('batches',cardinality(v_ids),
  'enrollments',(SELECT count(*) FROM public.academic_enrollments WHERE batch_id=ANY(v_ids)),
  'assessments',(SELECT count(*) FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids)),
  'historical_payments',(SELECT count(*) FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids)),
  'new_students',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),
  'student_updates',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NOT NULL),
  'new_fee_assignments',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),
  'new_categories',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL)) INTO v_counts;
 v_result:=jsonb_build_object('can_delete',jsonb_array_length(v_blockers)=0,'counts',v_counts,'blockers',v_blockers);
 IF p_preview THEN RETURN v_result; END IF;
 IF jsonb_array_length(v_blockers)>0 THEN RAISE EXCEPTION 'Cleanup blocked: %',v_blockers; END IF;
 v_result:=v_result||jsonb_build_object(
  'removed_student_codes',coalesce((SELECT jsonb_agg(after_row->>'admission_number') FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),'[]'::jsonb),
  'removed_assignment_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),'[]'::jsonb),
  'removed_category_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL),'[]'::jsonb));
 DELETE FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_enrollments WHERE batch_id=ANY(v_ids);
 -- Reverse changes in dependency order and, for the same record, newest first.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY CASE c.entity WHEN 'student_fee_assignments' THEN 1 WHEN 'students' THEN 2 ELSE 3 END,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN RAISE EXCEPTION 'Record changed during cleanup; nothing was deleted'; END IF;
  IF v_row.before_row IS NULL THEN
   EXECUTE format('DELETE FROM public.%I WHERE id::text=$1 AND school_id=$2',v_row.entity) USING v_row.record_id,p_school_id;
  ELSIF v_row.entity='students' THEN
   SELECT * INTO v_student FROM jsonb_populate_record(NULL::public.students,v_row.before_row);
   UPDATE public.students SET class=v_student.class,section=v_student.section,roll_number=v_student.roll_number,status=v_student.status WHERE id=v_student.id AND school_id=p_school_id;
  ELSE RAISE EXCEPTION 'Unsupported restoration; nothing was deleted'; END IF;
 END LOOP;
 UPDATE public.academic_import_batches SET deleted_at=clock_timestamp(),deleted_by=auth.uid() WHERE id=ANY(v_ids);
 RETURN v_result||jsonb_build_object('deleted',true,'restored_students',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM public.students s
  WHERE s.school_id=p_school_id AND EXISTS(SELECT 1 FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='students' AND c.before_row IS NOT NULL AND c.record_id=s.id::text)),'[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) TO authenticated;
NOTIFY pgrst, 'reload schema';


-- Source: 14_student_section_enrollments.sql
-- Apply after 12 and 13. One transaction, re-runnable.
-- Nikhil Sir's rule: class, section and roll number change every academic year, and a student can
-- be in several sections in one year with a different roll number in each. Some schools or tests
-- use a special section where the roll number is the admission number (roll_from_admission).
-- Writes go only through import_academic_workbook and save_student_section_enrollment.

CREATE TABLE IF NOT EXISTS public.student_section_enrollments (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 school_id uuid NOT NULL REFERENCES public.schools(id),
 student_id uuid NOT NULL REFERENCES public.students(id),
 academic_year text NOT NULL CHECK (academic_year ~ '^[0-9]{4}-[0-9]{2}$'),
 class text NOT NULL CHECK (btrim(class) <> ''),
 section text NOT NULL DEFAULT '',
 roll_number text NOT NULL CHECK (btrim(roll_number) <> '' AND roll_number !~ '[[:cntrl:]]'),
 roll_from_admission boolean NOT NULL DEFAULT false,
 status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','left')),
 batch_id uuid REFERENCES public.academic_import_batches(id),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
-- Roll numbers are compared without leading zeros (0012 = 12), the same way OMR import matches them.
CREATE OR REPLACE FUNCTION public.section_roll_key(p_roll text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog AS $$ SELECT coalesce(nullif(ltrim(btrim(p_roll),'0'),''),CASE WHEN btrim(p_roll)<>'' THEN '0' END) $$;
CREATE UNIQUE INDEX IF NOT EXISTS student_section_enrollments_active_roll
 ON public.student_section_enrollments(school_id,academic_year,class,section,public.section_roll_key(roll_number)) WHERE status='active';
CREATE UNIQUE INDEX IF NOT EXISTS student_section_enrollments_student
 ON public.student_section_enrollments(school_id,academic_year,class,section,student_id);
CREATE INDEX IF NOT EXISTS student_section_enrollments_student_id ON public.student_section_enrollments(student_id);
CREATE INDEX IF NOT EXISTS student_section_enrollments_batch ON public.student_section_enrollments(batch_id) WHERE batch_id IS NOT NULL;
ALTER TABLE public.student_section_enrollments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.student_section_enrollments FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.student_section_enrollments TO authenticated;
DROP POLICY IF EXISTS student_section_enrollments_read ON public.student_section_enrollments;
CREATE POLICY student_section_enrollments_read ON public.student_section_enrollments FOR SELECT TO authenticated
 USING (school_id=public.ledger_school_id() AND public.has_ledger_access());

-- Keep rows valid: the student belongs to the school; special-section rolls are the admission number.
CREATE OR REPLACE FUNCTION public.student_section_enrollment_fill()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_admission text;
BEGIN
 SELECT admission_number INTO v_admission FROM public.students WHERE id=NEW.student_id AND school_id=NEW.school_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Student is not in this school'; END IF;
 NEW.class:=btrim(NEW.class); NEW.section:=btrim(coalesce(NEW.section,''));
 IF NEW.roll_from_admission THEN
  IF nullif(btrim(v_admission),'') IS NULL THEN RAISE EXCEPTION 'Student has no admission number for a roll-from-admission section'; END IF;
  NEW.roll_number:=btrim(v_admission);
 ELSE NEW.roll_number:=btrim(coalesce(NEW.roll_number,'')); END IF;
 IF NEW.roll_number='' THEN RAISE EXCEPTION 'Roll number is required'; END IF;
 NEW.updated_at:=now();
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.student_section_enrollment_fill() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS student_section_enrollment_fill ON public.student_section_enrollments;
CREATE TRIGGER student_section_enrollment_fill BEFORE INSERT OR UPDATE ON public.student_section_enrollments
 FOR EACH ROW EXECUTE FUNCTION public.student_section_enrollment_fill();

-- When an admission number changes, special-section roll numbers follow it.
CREATE OR REPLACE FUNCTION public.student_section_follow_admission()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
BEGIN
 UPDATE public.student_section_enrollments SET roll_number=NEW.admission_number
  WHERE student_id=NEW.id AND roll_from_admission;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.student_section_follow_admission() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS student_section_follow_admission ON public.students;
CREATE TRIGGER student_section_follow_admission AFTER UPDATE OF admission_number ON public.students
 FOR EACH ROW WHEN (OLD.admission_number IS DISTINCT FROM NEW.admission_number)
 EXECUTE FUNCTION public.student_section_follow_admission();

-- Existing academic import rows already carry a year and the original roll.
-- Leave conflicting roll numbers for the Ledger administrator to resolve.
WITH historical AS (
 SELECT e.school_id, s.id AS student_id, e.academic_year,
  btrim(e.details->>'class') AS class, btrim(coalesce(e.details->>'section','')) AS section,
  btrim(e.details->>'roll_number') AS roll_number, e.batch_id,
  CASE WHEN e.details->>'status'='inactive' THEN 'left' ELSE 'active' END AS status
 FROM public.academic_enrollments e
 JOIN public.students s ON s.school_id=e.school_id AND s.admission_number=e.student_code
 WHERE nullif(btrim(e.details->>'class'),'') IS NOT NULL
   AND nullif(btrim(e.details->>'roll_number'),'') IS NOT NULL
   AND e.details->>'roll_number' !~ '[[:cntrl:]]'
), counted AS (
 SELECT historical.*,
   count(*) FILTER (WHERE status='active') OVER (
    PARTITION BY school_id,academic_year,class,section,public.section_roll_key(roll_number)
   ) AS active_count
 FROM historical
)
INSERT INTO public.student_section_enrollments
 (school_id,student_id,academic_year,class,section,roll_number,batch_id,status)
SELECT school_id,student_id,academic_year,class,section,roll_number,batch_id,status
FROM counted WHERE status='left' OR active_count=1
ON CONFLICT DO NOTHING;

-- Admin form: add a section row (p_id null), or move / renumber / mark left an existing one.
CREATE OR REPLACE FUNCTION public.save_student_section_enrollment(
 p_school_id uuid,p_id uuid,p_student_id uuid,p_academic_year text,p_class text,p_section text,
 p_roll_number text,p_roll_from_admission boolean DEFAULT false,p_status text DEFAULT 'active')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_row public.student_section_enrollments;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT public.is_ledger_admin() THEN RAISE EXCEPTION 'Only a Ledger admin can change section enrollments'; END IF;
 IF coalesce(p_academic_year,'') !~ '^[0-9]{4}-[0-9]{2}$'
    OR right(p_academic_year,2)::integer <> (left(p_academic_year,4)::integer + 1) % 100 THEN
  RAISE EXCEPTION 'Invalid academic year'; END IF;
 IF nullif(btrim(p_class),'') IS NULL THEN RAISE EXCEPTION 'Class is required'; END IF;
 IF coalesce(p_status,'') NOT IN ('active','left') THEN RAISE EXCEPTION 'Status must be active or left'; END IF;
 BEGIN
  IF p_id IS NULL THEN
   INSERT INTO public.student_section_enrollments(school_id,student_id,academic_year,class,section,roll_number,roll_from_admission,status)
   VALUES(p_school_id,p_student_id,p_academic_year,p_class,coalesce(p_section,''),coalesce(p_roll_number,''),coalesce(p_roll_from_admission,false),p_status)
   RETURNING * INTO v_row;
  ELSE
   UPDATE public.student_section_enrollments SET academic_year=p_academic_year,class=p_class,section=coalesce(p_section,''),
    roll_number=coalesce(p_roll_number,''),roll_from_admission=coalesce(p_roll_from_admission,false),status=p_status
   WHERE id=p_id AND school_id=p_school_id AND student_id=p_student_id RETURNING * INTO v_row;
   IF NOT FOUND THEN RAISE EXCEPTION 'Section enrollment not found'; END IF;
  END IF;
 EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'That roll number, or this student, is already in class % section % for %',p_class,coalesce(p_section,''),p_academic_year;
 END;
 RETURN to_jsonb(v_row);
END $$;
REVOKE ALL ON FUNCTION public.save_student_section_enrollment(uuid,uuid,uuid,text,text,text,text,boolean,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_student_section_enrollment(uuid,uuid,uuid,text,text,text,text,boolean,text) TO authenticated;

-- Workbook import (replaces 13's wrapper): several sections per student and year.
CREATE OR REPLACE FUNCTION public.import_academic_workbook(
 p_school_id uuid,p_filename text,p_payload jsonb,p_tag_prefix text DEFAULT 'Import',p_tag_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE v_payload jsonb; v_main jsonb:='[]'; v_extra jsonb:='[]'; v_names jsonb:='{}'; v_sections text[]:='{}'; r jsonb; v_key text; v_skey text;
 v_student uuid; v_roll text; v_from_adm boolean; v_existing public.student_section_enrollments; v_before jsonb; v_after jsonb; v_result jsonb; v_batch uuid; v_entity text; v_tag text; v_previous_setting text;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
    OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to import for this school'; END IF;
 IF p_tag_prefix IS NULL OR length(btrim(p_tag_prefix)) NOT BETWEEN 1 AND 80 OR p_tag_prefix ~ '[[:cntrl:]]' OR p_tag_date IS NULL THEN
  RAISE EXCEPTION 'Enter an import tag prefix (1–80 characters) and date'; END IF;
 IF jsonb_typeof(p_payload->'Students') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Invalid standard import payload'; END IF;
 -- A student may have several Students rows in one year (one per section). The first row is the
 -- main one (students.class/section/roll_number and academic_enrollments); every row gets a
 -- student_section_enrollments row. An exact repeat of student, year, class and section is refused.
 FOR r IN SELECT value FROM jsonb_array_elements(p_payload->'Students') LOOP
  v_key:=coalesce(r->>'student_code','')||chr(31)||coalesce(r->>'academic_year','');
  v_skey:=v_key||chr(31)||lower(btrim(coalesce(r->>'class','')))||chr(31)||lower(btrim(coalesce(r->>'section','')));
  IF v_skey=ANY(v_sections) THEN RAISE EXCEPTION 'Duplicate Students row for the same student, year and section: %',r->>'student_code'; END IF;
  v_sections:=v_sections||v_skey;
  IF lower(btrim(coalesce(r->>'roll_from_admission',''))) IN ('true','yes','y','1') THEN
   r:=jsonb_set(r,'{roll_number}',to_jsonb(r->>'student_code'));
  END IF;
  IF v_names ? v_key THEN
   IF v_names->>v_key IS DISTINCT FROM lower(regexp_replace(btrim(coalesce(r->>'student_name','')),'\s+',' ','g')) THEN
    RAISE EXCEPTION 'Student code has conflicting names: %',r->>'student_code'; END IF;
   v_extra:=v_extra||jsonb_build_array(r);
  ELSE
   v_names:=v_names||jsonb_build_object(v_key,lower(regexp_replace(btrim(coalesce(r->>'student_name','')),'\s+',' ','g')));
   v_main:=v_main||jsonb_build_array(r);
  END IF;
 END LOOP;
 v_payload:=jsonb_set(p_payload-'Section_Rows','{Students}',v_main);
 IF jsonb_array_length(v_extra)>0 THEN v_payload:=v_payload||jsonb_build_object('Section_Rows',v_extra); END IF;
 v_tag:=btrim(p_tag_prefix)||'-'||to_char(p_tag_date,'YYYY-MM-DD');
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 v_before:=public.academic_import_snapshot(p_school_id,v_payload);
 v_previous_setting:=current_setting('ledger.academic_import_write',true);
 PERFORM set_config('ledger.academic_import_write','on',true);
 v_result:=public.import_academic_workbook_core(p_school_id,p_filename,v_payload);
 PERFORM set_config('ledger.academic_import_write',coalesce(v_previous_setting,''),true);
 v_batch:=(v_result->>'id')::uuid;
 IF NOT (v_result->>'already_imported')::boolean THEN
  FOR r IN SELECT value FROM jsonb_array_elements(v_main||v_extra) LOOP
   v_from_adm:=lower(btrim(coalesce(r->>'roll_from_admission',''))) IN ('true','yes','y','1');
   v_roll:=nullif(btrim(coalesce(r->>'roll_number','')),'');
   CONTINUE WHEN v_roll IS NULL AND NOT v_from_adm;
   SELECT id INTO v_student FROM public.students WHERE school_id=p_school_id AND admission_number=r->>'student_code';
   SELECT * INTO v_existing FROM public.student_section_enrollments WHERE school_id=p_school_id AND academic_year=r->>'academic_year'
     AND class=btrim(r->>'class') AND section=btrim(coalesce(r->>'section','')) AND student_id=v_student;
   IF FOUND THEN
    IF v_existing.roll_from_admission IS DISTINCT FROM v_from_adm OR (NOT v_from_adm AND v_existing.roll_number IS DISTINCT FROM v_roll) THEN
     RAISE EXCEPTION 'Conflicting existing section enrollment: % in class % section %',r->>'student_code',r->>'class',coalesce(r->>'section','');
    END IF;
    CONTINUE;
   END IF;
   BEGIN
    INSERT INTO public.student_section_enrollments(school_id,student_id,academic_year,class,section,roll_number,roll_from_admission,status,batch_id)
    VALUES(p_school_id,v_student,r->>'academic_year',btrim(r->>'class'),btrim(coalesce(r->>'section','')),coalesce(v_roll,''),v_from_adm,
     CASE WHEN r->>'status'='inactive' THEN 'left' ELSE 'active' END,v_batch);
   EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Roll number % is already used in class % section % (%)',coalesce(v_roll,'(admission number)'),r->>'class',coalesce(r->>'section',''),r->>'academic_year';
   END;
  END LOOP;
  v_after:=public.academic_import_snapshot(p_school_id,v_payload);
  FOREACH v_entity IN ARRAY ARRAY['students','categories','student_fee_assignments'] LOOP
   INSERT INTO public.academic_import_changes(batch_id,school_id,entity,record_id,before_row,after_row)
   SELECT v_batch,p_school_id,v_entity,a->>'id',b,a
   FROM jsonb_array_elements(v_after->v_entity) a
   LEFT JOIN LATERAL (SELECT value b FROM jsonb_array_elements(v_before->v_entity) WHERE value->>'id'=a->>'id') previous ON true
   WHERE b IS NULL OR b-'updated_at' IS DISTINCT FROM a-'updated_at';
  END LOOP;
  UPDATE public.academic_import_batches SET import_tag=v_tag,tag_prefix=btrim(p_tag_prefix),tag_date=p_tag_date,cleanup_supported=true,created_at=clock_timestamp() WHERE id=v_batch;
 END IF;
 RETURN v_result||jsonb_build_object('import_tag',(SELECT import_tag FROM public.academic_import_batches WHERE id=v_batch));
END $$;
REVOKE ALL ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.import_academic_workbook(uuid,text,jsonb,text,date) TO authenticated;

-- Cleanup (replaces 13's): section rows of the deleted imports go with them.
CREATE OR REPLACE FUNCTION public.delete_academic_imports(p_school_id uuid,p_batch_ids uuid[],p_preview boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public,pg_temp AS $$
DECLARE
 v_ids uuid[]; v_blockers jsonb:='[]'; v_counts jsonb; v_current jsonb; v_row record; v_fk record;
 v_condition text; v_skip text; v_exists boolean; v_before jsonb; v_after jsonb;
 v_student public.students%ROWTYPE; v_result jsonb; v_count integer;
BEGIN
 IF auth.uid() IS NULL OR p_school_id IS DISTINCT FROM public.ledger_school_id() OR NOT public.has_ledger_access()
   OR NOT(public.is_ledger_accountant() OR public.is_ledger_admin()) THEN RAISE EXCEPTION 'Not authorized to delete imports for this school'; END IF;
 IF p_preview IS NULL OR p_batch_ids IS NULL OR cardinality(p_batch_ids) NOT BETWEEN 1 AND 100 OR array_position(p_batch_ids,NULL) IS NOT NULL THEN
  RAISE EXCEPTION 'Select 1–100 imports'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_school_id::text,0));
 IF NOT p_preview THEN LOCK TABLE public.fee_payments,public.transactions IN SHARE MODE; END IF;
 SELECT array_agg(DISTINCT id) INTO v_ids FROM public.academic_import_batches WHERE school_id=p_school_id AND id=ANY(p_batch_ids);
 IF cardinality(v_ids) IS DISTINCT FROM (SELECT count(DISTINCT x)::int FROM unnest(p_batch_ids) x) THEN RAISE EXCEPTION 'Import not found in this school'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NULL) THEN
  RETURN jsonb_build_object('already_deleted',true,'can_delete',false,'blockers','[]'::jsonb,'counts','{}'::jsonb); END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND deleted_at IS NOT NULL) THEN RAISE EXCEPTION 'Selection includes an already deleted import; refresh the list'; END IF;
 IF EXISTS(SELECT 1 FROM public.academic_import_batches WHERE id=ANY(v_ids) AND NOT cleanup_supported) THEN
  v_blockers:=v_blockers||jsonb_build_array('An older import has no ownership journal. It requires manual reconciliation.'); END IF;
 -- Compare current records against the newest selected change. Ignore sync-only timestamps.
 FOR v_row IN SELECT DISTINCT ON(c.entity,c.record_id) c.* FROM public.academic_import_changes c
  JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY c.entity,c.record_id,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN
   v_blockers:=v_blockers||jsonb_build_array(format('%s record %s changed after import; it will not be removed.',v_row.entity,v_row.record_id));
  END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM public.student_section_enrollments e WHERE e.batch_id=ANY(v_ids)
    AND e.updated_at IS DISTINCT FROM e.created_at) THEN
  v_blockers:=v_blockers||jsonb_build_array('An imported section enrollment was edited after import.');
 END IF;
 -- The importer also owns its academic snapshots: detect edits before deleting them.
 FOR v_row IN SELECT e.*,b.payload FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id WHERE e.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Students') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported enrollment was modified after import.'); END IF;
 END LOOP;
 FOR v_row IN SELECT a.*,b.payload FROM public.academic_import_assessments a JOIN public.academic_import_batches b ON b.id=a.batch_id WHERE a.batch_id=ANY(v_ids) LOOP
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Fee_Assessments') r WHERE r=v_row.details) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported assessment was modified after import.'); END IF;
  IF EXISTS(SELECT 1 FROM public.academic_historical_payments p WHERE p.school_id=p_school_id AND p.student_code=v_row.student_code AND p.academic_year=v_row.academic_year AND lower(p.fee_head)=v_row.fee_head AND NOT(p.batch_id=ANY(v_ids))) THEN
   v_blockers:=v_blockers||jsonb_build_array('Another import has payments against a selected assessment. Select that import too.'); END IF;
 END LOOP;
 FOR v_row IN SELECT p.*,b.payload FROM public.academic_historical_payments p JOIN public.academic_import_batches b ON b.id=p.batch_id WHERE p.batch_id=ANY(v_ids) LOOP
  v_after:=jsonb_build_object('payment_key',v_row.payment_key,'student_code',v_row.student_code,'academic_year',v_row.academic_year,'fee_head',v_row.fee_head,'amount',v_row.amount,
   'term',coalesce(v_row.term,''),'receipt_number',coalesce(v_row.receipt_number,''),'payment_date',coalesce(v_row.payment_date::text,''),'payment_method',coalesce(v_row.payment_method,''),'remarks',coalesce(v_row.remarks,''));
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_row.payload->'Payments') r WHERE r=v_after) THEN
   v_blockers:=v_blockers||jsonb_build_array('An imported historical payment was modified after import.'); END IF;
 END LOOP;
 -- Check actual FK references, including shared-app tables with ON DELETE CASCADE.
 -- References to other selected, import-created rows are the only ones ignored.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.before_row IS NULL LOOP
  FOR v_fk IN SELECT co.conrelid,co.conkey,co.confkey,co.confrelid,ns.nspname child_schema,cl.relname child_table
    FROM pg_constraint co JOIN pg_class cl ON cl.oid=co.conrelid JOIN pg_namespace ns ON ns.oid=cl.relnamespace
    WHERE co.contype='f' AND co.confrelid=format('public.%I',v_row.entity)::regclass LOOP
   SELECT string_agg(format('to_jsonb(child)->>%L = $1->>%L',ca.attname,pa.attname),' AND ')
    INTO v_condition FROM unnest(v_fk.conkey,v_fk.confkey) keys(child_key,parent_key)
    JOIN pg_attribute ca ON ca.attrelid=v_fk.conrelid AND ca.attnum=keys.child_key
    JOIN pg_attribute pa ON pa.attrelid=v_fk.confrelid AND pa.attnum=keys.parent_key;
   v_skip:='';
   -- Section rows written by the selected imports are removed with them.
   IF v_fk.child_schema='public' AND v_fk.child_table='student_section_enrollments' THEN
    v_skip:=' AND NOT coalesce((to_jsonb(child)->>''batch_id'')::uuid=ANY($2),false)';
   END IF;
   IF v_fk.child_schema='public' AND v_fk.child_table IN ('students','categories','student_fee_assignments') THEN
    v_skip:=format(' AND NOT EXISTS(SELECT 1 FROM public.academic_import_changes owned WHERE owned.batch_id=ANY($2) AND owned.entity=%L AND owned.before_row IS NULL AND owned.record_id=to_jsonb(child)->>''id'')',v_fk.child_table);
   END IF;
   EXECUTE format('SELECT EXISTS(SELECT 1 FROM %I.%I child WHERE %s%s)',v_fk.child_schema,v_fk.child_table,v_condition,v_skip) INTO v_exists USING v_row.after_row,v_ids;
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array(format('%s record %s is used by %s. Resolve the dependent records first.',v_row.entity,v_row.record_id,v_fk.child_table)); END IF;
  END LOOP;
 END LOOP;
 -- Some legacy financial tables reference category names rather than foreign keys.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='categories' AND c.before_row IS NULL LOOP
  IF EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND lower(t.main_category)='fees' AND lower(t.sub_category)=lower(v_row.after_row->>'name')) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by ledger transactions.'); END IF;
  IF to_regclass('public.fee_structures') IS NOT NULL THEN
   EXECUTE 'SELECT EXISTS(SELECT 1 FROM public.fee_structures WHERE school_id=$1 AND lower(fee_type)=lower($2))' INTO v_exists USING p_school_id,v_row.after_row->>'name';
   IF v_exists THEN v_blockers:=v_blockers||jsonb_build_array('An import-created fee category is used by a fee structure.'); END IF;
  END IF;
 END LOOP;
 -- Also cover legacy references when a deployment lacks foreign keys.
 IF EXISTS(SELECT 1 FROM public.academic_import_changes c JOIN public.student_fee_assignments a ON a.id::text=c.record_id
   JOIN public.fee_payments p ON p.school_id=a.school_id AND (p.fee_assignment_id=a.id OR (p.student_admission_number=a.student_id AND p.academic_year=a.academic_year AND p.fee_category_id=a.fee_category_id))
   WHERE c.batch_id=ANY(v_ids) AND c.entity='student_fee_assignments') THEN
  v_blockers:=v_blockers||jsonb_build_array('A selected fee assignment has live payment history; reverse/reconcile it before cleanup.'); END IF;
 FOR v_row IN SELECT c.*,b.created_at FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id
   WHERE c.batch_id=ANY(v_ids) AND c.entity='students' LOOP
  IF EXISTS(SELECT 1 FROM public.academic_enrollments e JOIN public.academic_import_batches b ON b.id=e.batch_id
    WHERE e.school_id=p_school_id AND e.student_code=v_row.after_row->>'admission_number' AND NOT(e.batch_id=ANY(v_ids))
     AND (v_row.before_row IS NULL OR b.created_at>v_row.created_at)) THEN
   v_blockers:=v_blockers||jsonb_build_array('A student is used by another later import. Select that import too.'); END IF;
  IF v_row.before_row IS NULL AND (EXISTS(SELECT 1 FROM public.transactions t WHERE t.school_id=p_school_id AND t.student_id::text=v_row.record_id)
     OR EXISTS(SELECT 1 FROM public.fee_payments p WHERE p.school_id=p_school_id AND (p.student_id::text=v_row.record_id OR p.student_admission_number=v_row.after_row->>'admission_number'))) THEN
   v_blockers:=v_blockers||jsonb_build_array('An import-created student has ledger/payment history and cannot be deleted.'); END IF;
 END LOOP;
 SELECT jsonb_build_object('batches',cardinality(v_ids),
  'enrollments',(SELECT count(*) FROM public.academic_enrollments WHERE batch_id=ANY(v_ids)),
  'section_enrollments',(SELECT count(*) FROM public.student_section_enrollments WHERE batch_id=ANY(v_ids)),
  'assessments',(SELECT count(*) FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids)),
  'historical_payments',(SELECT count(*) FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids)),
  'new_students',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),
  'student_updates',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NOT NULL),
  'new_fee_assignments',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),
  'new_categories',(SELECT count(*) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL)) INTO v_counts;
 v_result:=jsonb_build_object('can_delete',jsonb_array_length(v_blockers)=0,'counts',v_counts,'blockers',v_blockers);
 IF p_preview THEN RETURN v_result; END IF;
 IF jsonb_array_length(v_blockers)>0 THEN RAISE EXCEPTION 'Cleanup blocked: %',v_blockers; END IF;
 v_result:=v_result||jsonb_build_object(
  'removed_student_codes',coalesce((SELECT jsonb_agg(after_row->>'admission_number') FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='students' AND before_row IS NULL),'[]'::jsonb),
  'removed_assignment_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='student_fee_assignments' AND before_row IS NULL),'[]'::jsonb),
  'removed_category_ids',coalesce((SELECT jsonb_agg(record_id) FROM public.academic_import_changes WHERE batch_id=ANY(v_ids) AND entity='categories' AND before_row IS NULL),'[]'::jsonb));
 DELETE FROM public.academic_historical_payments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_import_assessments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.academic_enrollments WHERE batch_id=ANY(v_ids);
 DELETE FROM public.student_section_enrollments WHERE batch_id=ANY(v_ids);
 -- Reverse changes in dependency order and, for the same record, newest first.
 FOR v_row IN SELECT c.* FROM public.academic_import_changes c JOIN public.academic_import_batches b ON b.id=c.batch_id WHERE c.batch_id=ANY(v_ids)
  ORDER BY CASE c.entity WHEN 'student_fee_assignments' THEN 1 WHEN 'students' THEN 2 ELSE 3 END,c.change_order DESC LOOP
  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id::text=$1 AND school_id=$2 FOR UPDATE',v_row.entity) INTO v_current USING v_row.record_id,p_school_id;
  IF v_current IS NULL OR v_current-'updated_at' IS DISTINCT FROM v_row.after_row-'updated_at' THEN RAISE EXCEPTION 'Record changed during cleanup; nothing was deleted'; END IF;
  IF v_row.before_row IS NULL THEN
   EXECUTE format('DELETE FROM public.%I WHERE id::text=$1 AND school_id=$2',v_row.entity) USING v_row.record_id,p_school_id;
  ELSIF v_row.entity='students' THEN
   SELECT * INTO v_student FROM jsonb_populate_record(NULL::public.students,v_row.before_row);
   UPDATE public.students SET class=v_student.class,section=v_student.section,roll_number=v_student.roll_number,status=v_student.status WHERE id=v_student.id AND school_id=p_school_id;
  ELSE RAISE EXCEPTION 'Unsupported restoration; nothing was deleted'; END IF;
 END LOOP;
 UPDATE public.academic_import_batches SET deleted_at=clock_timestamp(),deleted_by=auth.uid() WHERE id=ANY(v_ids);
 RETURN v_result||jsonb_build_object('deleted',true,'restored_students',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM public.students s
  WHERE s.school_id=p_school_id AND EXISTS(SELECT 1 FROM public.academic_import_changes c WHERE c.batch_id=ANY(v_ids) AND c.entity='students' AND c.before_row IS NOT NULL AND c.record_id=s.id::text)),'[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.delete_academic_imports(uuid,uuid[],boolean) TO authenticated;
NOTIFY pgrst, 'reload schema';

DO $$ BEGIN
 IF (SELECT count(*) FROM public.schools) <> 1
 OR to_regprocedure('public.import_academic_workbook(uuid,text,jsonb,text,date)') IS NULL
 OR to_regprocedure('public.list_academic_imports(uuid)') IS NULL
 OR to_regprocedure('public.delete_academic_imports(uuid,uuid[],boolean)') IS NULL THEN
  RAISE EXCEPTION 'Standalone installation verification failed';
 END IF;
END $$;
NOTIFY pgrst, 'reload schema';
COMMIT;
SELECT 'Ledger installed. Create an Auth user, then run standalone/PROVISION_USER.sql.' AS result;
