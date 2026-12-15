-- Ledger-only foundation. Requires a fresh managed Supabase project.
BEGIN;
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
COMMIT;
