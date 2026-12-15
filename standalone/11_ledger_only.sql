-- Ledger-only replacement for shared migration 11. Run after 09, not shared 10/11.
BEGIN;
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
COMMIT;
