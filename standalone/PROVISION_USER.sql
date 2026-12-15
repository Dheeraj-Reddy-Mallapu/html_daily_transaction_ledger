-- SQL Editor/admin only. First create an email/password user in Supabase Authentication.
-- Change the email below to that user's email. Choose admin for full configuration access.
BEGIN;
DO $$
DECLARE
 v_email text := 'REPLACE_WITH_YOUR_AUTH_EMAIL';
 v_role text := 'admin';
 v_user uuid; v_school uuid;
BEGIN
 IF v_email='REPLACE_WITH_YOUR_AUTH_EMAIL' THEN RAISE EXCEPTION 'Replace the Auth email in this script first.'; END IF;
 IF v_role NOT IN ('admin','accountant','principal','super_admin') THEN RAISE EXCEPTION 'Unsupported Ledger role'; END IF;
 IF (SELECT count(*) FROM public.schools) <> 1 THEN RAISE EXCEPTION 'Exactly one school required'; END IF;
 SELECT id INTO STRICT v_school FROM public.schools;
 SELECT id INTO STRICT v_user FROM auth.users WHERE lower(email)=lower(v_email);
 INSERT INTO public.users(id,school_id,email,name,role)
 SELECT id,v_school,email,coalesce(raw_user_meta_data->>'full_name',split_part(email,'@',1)),v_role
 FROM auth.users WHERE id=v_user
 ON CONFLICT(id) DO UPDATE SET school_id=excluded.school_id,email=excluded.email,role=excluded.role,updated_at=now();
 INSERT INTO public.app_access(user_id,school_id,app_name,app_role,is_active)
 VALUES(v_user,v_school,'ledger',v_role,true)
 ON CONFLICT(user_id,school_id,app_name) DO UPDATE SET app_role=excluded.app_role,is_active=true,updated_at=now();
 INSERT INTO public.user_profiles(email,full_name,profession,auth_user_id)
 SELECT email,name,'Staff',id FROM public.users WHERE id=v_user
 ON CONFLICT(email) DO UPDATE SET auth_user_id=excluded.auth_user_id;
END $$;
COMMIT;
SELECT u.email,a.app_role,a.is_active,s.name AS school
FROM public.users u JOIN public.app_access a ON a.user_id=u.id JOIN public.schools s ON s.id=a.school_id;
