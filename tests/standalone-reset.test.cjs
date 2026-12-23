const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const {build}=require('../scripts/build_standalone_installer.cjs');
const root=path.join(__dirname,'..');
const reset=()=>build({reset:true});
async function managedDatabase(){
 const db=new PGlite();
 await db.exec(`CREATE ROLE anon; CREATE ROLE authenticated;
 CREATE SCHEMA auth; CREATE SCHEMA storage;
 CREATE TABLE auth.users(id uuid PRIMARY KEY,email text,raw_user_meta_data jsonb DEFAULT '{}');
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('test.uid',true),'')::uuid $$;
 CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT current_user::text $$;
 GRANT USAGE ON SCHEMA auth,storage TO authenticated,anon;
 CREATE TABLE storage.buckets(id text PRIMARY KEY,name text,public boolean);
 CREATE TABLE storage.objects(id uuid DEFAULT gen_random_uuid(),bucket_id text,name text);
 ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
 GRANT SELECT,INSERT,UPDATE,DELETE ON storage.objects TO authenticated,anon;
 CREATE TABLE auth.callback_log(id uuid);
 CREATE FUNCTION auth.managed_callback() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO auth.callback_log VALUES(NEW.id); RETURN NEW; END $$;
 CREATE TRIGGER managed_callback AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION auth.managed_callback();
 INSERT INTO auth.users(id,email) VALUES('11111111-1111-1111-1111-111111111111','admin@example.test');`);
 return db;
}
test('disposable reset installer matches the reviewed sources',()=>{
 assert.equal(fs.readFileSync(path.join(root,'REINSTALL_LEDGER_DISPOSABLE.sql'),'utf8'),reset());
});
test('reset installs over the supplied legacy schema and retains Auth/unrelated data',async t=>{
 const db=await managedDatabase();t.after(()=>db.close());
 await db.exec(`CREATE TABLE public.users(id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
 email text NOT NULL,name text DEFAULT '',avatar_url text DEFAULT '',school_id uuid,
 role text NOT NULL DEFAULT 'teacher' CHECK(role IN ('teacher','principal','vice_principal','hod','admin','super_admin')),
 created_at timestamptz DEFAULT now(),updated_at timestamptz DEFAULT now());
 INSERT INTO public.users(id,email,role) SELECT id,email,'principal' FROM auth.users;
 CREATE TABLE public.students(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),admission_number text UNIQUE NOT NULL,
 phone_number text NOT NULL DEFAULT '',name text NOT NULL,email text,grade_or_class text,created_at timestamptz DEFAULT now());
 INSERT INTO public.students(admission_number,name,phone_number,grade_or_class) VALUES('OLD-001','Fictional Legacy Student','0000000000','7');
 CREATE TABLE public.faculty(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),employee_id text UNIQUE NOT NULL,
 faculty_name text NOT NULL,department text NOT NULL DEFAULT 'General',designation text NOT NULL DEFAULT 'Faculty',
 mobile_number text NOT NULL DEFAULT '',email text,joining_date date NOT NULL DEFAULT CURRENT_DATE,
 salary numeric NOT NULL DEFAULT 0,status text NOT NULL DEFAULT 'active' CHECK(status IN ('active','inactive')),
 created_at timestamptz DEFAULT now(),updated_at timestamptz DEFAULT now());
 CREATE TABLE public.transactions(id integer PRIMARY KEY,type text NOT NULL,date date NOT NULL,amount numeric NOT NULL);
 CREATE TABLE public.categories(id serial PRIMARY KEY,name text);
 CREATE TABLE public.fee_payments(transaction_id integer PRIMARY KEY REFERENCES public.transactions(id),student_admission_number text NOT NULL,
 academic_year text NOT NULL,fee_month text NOT NULL,fee_type text NOT NULL);
 CREATE TABLE public.student_fee_assignments(id serial PRIMARY KEY,student_id text NOT NULL,academic_year text NOT NULL,
 fee_category_id integer REFERENCES public.categories(id),assigned_amount numeric NOT NULL,
 UNIQUE(student_id,academic_year,fee_category_id));
 CREATE TABLE public.books(id integer PRIMARY KEY,title text);
 INSERT INTO public.books VALUES(1,'Unrelated Test Book');
 CREATE TABLE public.teacher_profiles(user_id uuid REFERENCES public.users(id),label text);
 INSERT INTO public.teacher_profiles SELECT id,'Unrelated Profile' FROM public.users;
 CREATE VIEW public.unrelated_student_count AS SELECT count(*) AS n FROM public.students;
 CREATE FUNCTION public.record_faculty_expense(text) RETURNS text LANGUAGE sql AS $$ SELECT 'old-signature'::text $$;
 CREATE FUNCTION public.handle_new_user() RETURNS trigger LANGUAGE plpgsql AS $$
 BEGIN INSERT INTO public.users(id,email) VALUES(NEW.id,NEW.email); RETURN NEW; END $$;
 CREATE TRIGGER old_signup_callback AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();
 CREATE SEQUENCE public.transactions_id_seq;
 INSERT INTO storage.buckets VALUES('receipts','receipts',true);
 INSERT INTO storage.objects(bucket_id,name) VALUES('receipts','legacy.txt');`);
 await db.exec(reset());
 assert.equal((await db.query('SELECT count(*)::int n FROM public.students')).rows[0].n,0);
 assert.equal((await db.query('SELECT count(*)::int n FROM ledger_setup_backup.students')).rows[0].n,1);
 assert.equal((await db.query("SELECT phone_number FROM ledger_setup_backup.students")).rows[0].phone_number,'0000000000');
 assert.equal((await db.query('SELECT n::int FROM public.unrelated_student_count')).rows[0].n,1);
 assert.equal((await db.query('SELECT title FROM public.books')).rows[0].title,'Unrelated Test Book');
 assert.equal((await db.query('SELECT count(*)::int n FROM public.teacher_profiles')).rows[0].n,1);
 assert.equal((await db.query('SELECT count(*)::int n FROM auth.users')).rows[0].n,1);
 assert.equal((await db.query('SELECT count(*)::int n FROM storage.objects')).rows[0].n,1);
 assert.equal((await db.query("SELECT public FROM storage.buckets WHERE id='receipts'")).rows[0].public,false);
 assert.equal((await db.query("SELECT to_regprocedure('public.record_faculty_expense(text)') AS old")).rows[0].old,null);
 assert.ok((await db.query("SELECT to_regprocedure('ledger_setup_backup.record_faculty_expense(text)') AS old")).rows[0].old);
 // Archived external FKs still reference their original table, never the empty new one.
 const fk=(await db.query("SELECT confrelid::regclass::text AS target FROM pg_constraint WHERE conrelid='public.teacher_profiles'::regclass AND contype='f'")).rows[0].target;
 assert.equal(fk,'ledger_setup_backup.users');
 const states=(await db.query("SELECT tgname,tgenabled FROM pg_trigger WHERE tgrelid='auth.users'::regclass AND NOT tgisinternal ORDER BY tgname")).rows;
 assert.equal(states.find(r=>r.tgname==='old_signup_callback').tgenabled,'D');
 assert.equal(states.find(r=>r.tgname==='managed_callback').tgenabled,'O');
 await db.exec("INSERT INTO auth.users(id,email) VALUES('22222222-2222-2222-2222-222222222222','new@example.test')");
 assert.equal((await db.query('SELECT count(*)::int n FROM auth.callback_log')).rows[0].n,2);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.users')).rows[0].n,0);
 let provision=fs.readFileSync(path.join(root,'standalone/PROVISION_USER.sql'),'utf8');
 provision=provision.replace("v_email text := 'REPLACE_WITH_YOUR_AUTH_EMAIL'","v_email text := 'admin@example.test'");
 await db.exec(provision);
 await db.exec("SET ROLE authenticated; SELECT set_config('test.uid','11111111-1111-1111-1111-111111111111',false)");
 assert.equal((await db.query('SELECT public.is_ledger_admin() AS allowed')).rows[0].allowed,true);
 await db.exec("INSERT INTO public.students(admission_number,name) VALUES('NEW-001','Fictional New Student')");
 await assert.rejects(db.query('SELECT * FROM ledger_setup_backup.students'),/permission denied/);
 await db.exec('RESET ROLE');
 await assert.rejects(db.exec(reset()),/ledger_setup_backup already exists/);await db.exec('ROLLBACK');
 assert.equal((await db.query('SELECT count(*)::int n FROM public.students')).rows[0].n,1);
});
test('reset also supports the current installed schema including section enrollment functions',async t=>{
 const db=await managedDatabase();t.after(()=>db.close());
 await db.exec(build());
 await db.exec(reset());
 assert.equal((await db.query('SELECT count(*)::int n FROM public.schools')).rows[0].n,1);
 assert.ok((await db.query("SELECT to_regprocedure('public.save_student_section_enrollment(uuid,uuid,uuid,text,text,text,text,boolean,text)') AS api")).rows[0].api);
 assert.ok((await db.query("SELECT to_regclass('ledger_setup_backup.student_section_enrollments') AS archived")).rows[0].archived);
});
test('a preparation error rolls back archived objects and custom callback changes',async t=>{
 const db=await managedDatabase();t.after(()=>db.close());
 await db.exec(`CREATE TABLE public.users(id uuid PRIMARY KEY,email text);
 CREATE FUNCTION public.old_callback() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
 CREATE TRIGGER old_signup_callback AFTER INSERT ON auth.users FOR EACH ROW EXECUTE FUNCTION public.old_callback();
 CREATE SEQUENCE public.faculty;`);
 await assert.rejects(db.exec(reset()),/Unexpected object type/);await db.exec('ROLLBACK');
 assert.equal((await db.query("SELECT to_regnamespace('ledger_setup_backup') AS backup")).rows[0].backup,null);
 assert.ok((await db.query("SELECT to_regclass('public.users') AS users")).rows[0].users);
 assert.equal((await db.query("SELECT tgenabled FROM pg_trigger WHERE tgname='old_signup_callback'")).rows[0].tgenabled,'O');
});
