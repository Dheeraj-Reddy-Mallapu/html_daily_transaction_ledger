-- =============================================================================
-- PRAGAMENT LEDGER: FIX MULTI-USER ACCESS FOR FACULTY & SALARY DETAILS
-- Migration: 07_fix_ledger_faculty_multi_user_access.sql
-- =============================================================================
--
-- PURPOSE:
--   1. Makes sure every auth user has a public.users profile row (needed before
--      an admin can grant them an app_access row).
--   2. Re-asserts the RLS policies on faculty and faculty salary/expense tables.
--
-- ACCESS IS NOT GRANTED HERE.
--   Earlier versions of this file gave every auth user an active Ledger
--   'accountant' row and added "OR TRUE" to the access helpers. On a Supabase
--   project shared with LevelUp and Teacher Diary that made every teacher a
--   Ledger accountant. Both were removed: Ledger access now comes only from an
--   active public.app_access row (app_name = 'ledger') that an admin adds
--   (see roles_query.sql). The access helpers come from 02 and the strict
--   versions from 09; this file no longer changes them.
--   Projects that already ran the old version: see
--   15_review_ledger_access_after_07.sql.
-- =============================================================================

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. Helper function for single-school ID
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

-- ---------------------------------------------------------------------------
-- 2. Access helpers: intentionally not redefined here (see header)
-- ---------------------------------------------------------------------------

GRANT EXECUTE ON FUNCTION public.ledger_school_id() TO authenticated;

-- ---------------------------------------------------------------------------
-- 3. Backfill public.users profiles only (no app_access / Ledger role)
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  v_school_id uuid;
BEGIN
  v_school_id := public.ledger_school_id();

  IF EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = 'public' AND table_name = 'users') THEN
    INSERT INTO public.users (id, email, school_id)
    SELECT id, email, v_school_id
    FROM auth.users
    ON CONFLICT (id) DO NOTHING;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 4. Re-assert RLS Policies on Faculty & Payments
-- ---------------------------------------------------------------------------

ALTER TABLE IF EXISTS public.faculty ENABLE ROW LEVEL SECURITY;
ALTER TABLE IF EXISTS public.faculty_expense_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE IF EXISTS public.faculty_expense_categories ENABLE ROW LEVEL SECURITY;

-- Faculty Table Policies
DROP POLICY IF EXISTS faculty_select ON public.faculty;
CREATE POLICY faculty_select
ON public.faculty
FOR SELECT TO authenticated
USING (public.has_ledger_access());

DROP POLICY IF EXISTS faculty_insert ON public.faculty;
CREATE POLICY faculty_insert
ON public.faculty
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant());

DROP POLICY IF EXISTS faculty_update ON public.faculty;
CREATE POLICY faculty_update
ON public.faculty
FOR UPDATE TO authenticated
USING (public.is_ledger_accountant())
WITH CHECK (public.is_ledger_accountant());

-- Faculty Payments Policies
DROP POLICY IF EXISTS faculty_payments_select ON public.faculty_expense_payments;
CREATE POLICY faculty_payments_select
ON public.faculty_expense_payments
FOR SELECT TO authenticated
USING (public.is_ledger_reader());

DROP POLICY IF EXISTS faculty_payments_insert ON public.faculty_expense_payments;
CREATE POLICY faculty_payments_insert
ON public.faculty_expense_payments
FOR INSERT TO authenticated
WITH CHECK (public.is_ledger_accountant());

DROP POLICY IF EXISTS faculty_payments_update ON public.faculty_expense_payments;
CREATE POLICY faculty_payments_update
ON public.faculty_expense_payments
FOR UPDATE TO authenticated
USING (public.is_ledger_accountant())
WITH CHECK (public.is_ledger_accountant());

-- Faculty Categories Policies
DROP POLICY IF EXISTS faculty_categories_select ON public.faculty_expense_categories;
CREATE POLICY faculty_categories_select
ON public.faculty_expense_categories
FOR SELECT TO authenticated
USING (public.has_ledger_access());

COMMIT;

SELECT 'SUCCESS: Multi-user faculty & ledger access synchronized.' AS result;
