const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {PGlite}=require('@electric-sql/pglite');
const {build}=require('../scripts/build_standalone_installer.cjs');
test('standalone installer matches its migration sources',()=>{
 assert.equal(fs.readFileSync(path.join(__dirname,'../INSTALL_LEDGER_STANDALONE.sql'),'utf8'),build());
});
test('fresh Ledger installs without Diary and enforces authorized database access',async t=>{
 const db=new PGlite(); t.after(()=>db.close());
 // Only managed Supabase facilities are mocked, not application prerequisites.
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
 `);
 await db.exec(build());
 assert.equal((await db.query('SELECT count(*)::int n FROM public.schools')).rows[0].n,1);
 assert.equal((await db.query("SELECT public FROM storage.buckets WHERE id='receipts'")).rows[0].public,false);
 assert.equal((await db.query("SELECT to_regclass('public.slow_learner_entries') AS diary")).rows[0].diary,null);
 await assert.rejects(db.exec(build()),/Fresh-project installer only/); await db.exec('ROLLBACK');
 // No auto-provisioning. Only explicitly provisioned users receive access.
 await db.exec(`INSERT INTO auth.users(id,email) VALUES
 ('11111111-1111-1111-1111-111111111111','intern@example.test'),
 ('22222222-2222-2222-2222-222222222222','outsider@example.test');`);
 const provision=fs.readFileSync(path.join(__dirname,'../standalone/PROVISION_USER.sql'),'utf8').replaceAll('REPLACE_WITH_YOUR_AUTH_EMAIL','intern@example.test').replace("IF v_email='intern@example.test'", "IF v_email='REPLACE_WITH_YOUR_AUTH_EMAIL'");
 await db.exec(provision);
 await db.exec(`SET ROLE authenticated; SELECT set_config('test.uid','11111111-1111-1111-1111-111111111111',false);`);
 assert.equal((await db.query('SELECT public.has_ledger_access() AS allowed')).rows[0].allowed,true);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.app_access')).rows[0].n,1);
 await db.exec(`INSERT INTO public.students(admission_number,name,phone) VALUES('00123','Fictional Student','');
 INSERT INTO storage.objects(bucket_id,name) VALUES('receipts','test.txt');`);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.students')).rows[0].n,1);
 const student=(await db.query("SELECT id FROM public.students WHERE admission_number='00123'")).rows[0].id;
 await db.exec(`INSERT INTO public.student_fee_assignments(student_id,academic_year,fee_category_id,assigned_amount)
 VALUES('00123','2026-27',3,1000);`);
 await db.query(`SELECT public.record_student_fee_payment(p_student_id=>$1,p_academic_year=>'2026-27',
 p_fee_category_id=>3,p_payment_date=>'2026-12-15',p_amount=>100,p_receipt_number=>'TEST-RECEIPT')`,[student]);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.fee_payments')).rows[0].n,1);
 await db.exec(`INSERT INTO public.faculty(employee_id,faculty_name,department,designation,mobile_number,joining_date)
 VALUES('TEST-STAFF','Fictional Faculty','Test','Teacher','0000000000','2026-01-01');`);
 const faculty=(await db.query('SELECT id FROM public.faculty')).rows[0].id;
 const category=(await db.query('SELECT id FROM public.faculty_expense_categories WHERE parent_id IS NOT NULL AND is_active LIMIT 1')).rows[0].id;
 await db.query(`SELECT public.record_faculty_expense(p_faculty_id=>$1,p_expense_category_id=>$2,
 p_payment_date=>'2026-12-15',p_amount=>50,p_voucher_number=>'TEST-VOUCHER')`,[faculty,category]);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.faculty_expense_payments')).rows[0].n,1);
 const school=(await db.query('SELECT id FROM public.schools')).rows[0].id;
 const payload={format_version:1,Students:[{student_code:'IMPORT-001',student_name:'Fictional Import',class:'1',section:'A',status:'active',academic_year:'2026-27'}],Fee_Assessments:[],Payments:[]};
 await db.query(`SELECT public.import_academic_workbook($1,'synthetic.json',$2::jsonb,'Test','2026-12-15')`,[school,JSON.stringify(payload)]);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.academic_import_batches')).rows[0].n,1);

 await assert.rejects(db.exec("UPDATE public.app_access SET app_role='super_admin'"),/permission denied/);
 await db.exec("SELECT set_config('test.uid','22222222-2222-2222-2222-222222222222',false)");
 assert.equal((await db.query('SELECT public.has_ledger_access() AS allowed')).rows[0].allowed,false);
 assert.equal((await db.query('SELECT count(*)::int n FROM public.students')).rows[0].n,0);
 assert.equal((await db.query('SELECT count(*)::int n FROM storage.objects')).rows[0].n,0);
 await assert.rejects(db.exec("INSERT INTO public.students(admission_number,name) VALUES('bad','Denied')"));
 await db.exec('RESET ROLE; SET ROLE anon');
 await assert.rejects(db.query('SELECT * FROM public.students'),/permission denied/);
});
