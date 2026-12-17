const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { PGlite } = require('@electric-sql/pglite');
const api = require('../academic-import');
const { syntheticAcademicImport } = require('./fixtures/academic-import.cjs');
const SCHOOL = '00000000-0000-0000-0000-000000000001';

test('academic import transaction, isolation, replay and live-payment balance checks', async t => {
    const db = new PGlite();
    t.after(() => db.close());
    await db.exec(`
      CREATE ROLE anon; CREATE ROLE authenticated;
      CREATE SCHEMA auth;
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql AS $$ SELECT coalesce(nullif(current_setting('test.uid',true),''),'00000000-0000-0000-0000-000000000002')::uuid $$;
      CREATE FUNCTION ledger_school_id() RETURNS uuid LANGUAGE sql AS $$ SELECT '${SCHOOL}'::uuid $$;
      CREATE FUNCTION has_ledger_access() RETURNS boolean LANGUAGE sql AS $$ SELECT current_setting('test.role',true) IS DISTINCT FROM 'denied' $$;
      CREATE FUNCTION is_ledger_accountant() RETURNS boolean LANGUAGE sql AS $$ SELECT coalesce(current_setting('test.role',true),'accountant') = 'accountant' $$;
      CREATE FUNCTION is_ledger_admin() RETURNS boolean LANGUAGE sql AS $$ SELECT current_setting('test.role',true) = 'admin' $$;
      CREATE TABLE schools(id uuid PRIMARY KEY);
      INSERT INTO schools VALUES('${SCHOOL}'),('00000000-0000-0000-0000-000000000009');
      CREATE TABLE users(id uuid PRIMARY KEY,email text);
      INSERT INTO users VALUES('00000000-0000-0000-0000-000000000002','accountant@test');
      CREATE TABLE user_profiles(email text, full_name text);
      CREATE TABLE students(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),school_id uuid,admission_number text,name text,class text,section text,roll_number text,father_name text,phone text,status text,UNIQUE(school_id,admission_number));
      CREATE TABLE categories(id serial PRIMARY KEY,school_id uuid,name text,parent_id integer,type text,frequency text);
      INSERT INTO categories(school_id,name) VALUES('${SCHOOL}','Fees');
      CREATE TABLE student_fee_assignments(id serial PRIMARY KEY,school_id uuid,student_id text,student_uuid uuid,academic_year text,fee_category_id integer,assigned_amount numeric,discount_amount numeric,remarks text);
      CREATE TABLE transactions(id serial PRIMARY KEY, school_id uuid,type text,date date,reference text,particulars text,amount numeric,head text,main_category text,sub_category text,tags text[],bank_amount numeric,cheque_count integer,student_id uuid,payment_mode text,user_id uuid,created_by text,updated_by text,is_deleted boolean);
      CREATE TABLE fee_payments(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),transaction_id integer,school_id uuid,student_id uuid,student_admission_number text,fee_assignment_id integer,fee_category_id integer,academic_year text,fee_month text,fee_type text,amount numeric,payment_date date,payment_mode text,receipt_number text,reference_number text,remarks text,status text,created_by uuid,updated_by uuid);
      CREATE TABLE transaction_revisions(id uuid,school_id uuid,transaction_id integer,action text,old_values jsonb,new_values jsonb,user_id uuid,created_by text);
      CREATE TABLE activity_history(id uuid,school_id uuid,date date,time text,user_name text,user_email text,user_id uuid,auth_user_id uuid,activity_type text,transaction_id integer,description text,device_status text,sync_status text);
    `);
    const migration = fs.readFileSync(`${__dirname}/../12_academic_year_import.sql`, 'utf8');
    await db.exec(migration);
    await db.exec(migration); // migration is rerunnable
    const taggingMigration = fs.readFileSync(`${__dirname}/../13_academic_import_tags_and_cleanup.sql`, 'utf8');
    await db.exec(taggingMigration);
    await db.exec(taggingMigration);
    const payload = () => api.normalize(api.template());
    const commit = async (data, school = SCHOOL) => (await db.query('SELECT import_academic_workbook($1::uuid,$2,$3::jsonb) AS result', [school, 'sample.xlsx', JSON.stringify(data)])).rows[0].result;
    const counts = async () => (await db.query(`SELECT (SELECT count(*)::int FROM academic_import_batches) batches,(SELECT count(*)::int FROM students) students,(SELECT count(*)::int FROM academic_historical_payments) payments,(SELECT count(*)::int FROM transactions) transactions`)).rows[0];
    await t.test('first import stores historical balance without ledger income', async () => {
        const result = await commit(payload());
        assert.equal(result.already_imported, false);
        assert.deepEqual(await counts(), { batches: 1, students: 1, payments: 1, transactions: 0 });
        assert.equal((await db.query('SELECT assigned_amount,discount_amount FROM student_fee_assignments')).rows[0].assigned_amount, '30000');
    });
    await t.test('identical replay and repackaged rows do not duplicate payments', async () => {
        assert.equal((await commit(payload())).already_imported, true);
        const modified = payload(); modified.Review_Issues.push({ issue: 'Reviewed' });
        await commit(modified);
        assert.equal((await counts()).payments, 1);
    });
    await t.test('conflict after new student insertion rolls back the entire batch', async () => {
        const before = await counts();
        const modified = payload();
        modified.Students.unshift({ ...modified.Students[0], student_code: 'NEW' });
        modified.Fee_Assessments[0].agreed_amount = 5;
        await assert.rejects(commit(modified), /Conflicting existing assessment/);
        assert.deepEqual(await counts(), before);
    });
    await t.test('school mismatch, reader and denied roles cannot import', async () => {
        await assert.rejects(commit(payload(), '00000000-0000-0000-0000-000000000009'), /Not authorized/);
        await db.exec("SET test.role = 'reader'");
        await assert.rejects(commit(payload()), /Not authorized/);
        await db.exec("SET test.role = 'denied'");
        await assert.rejects(commit(payload()), /Not authorized/);
        await db.exec("SET test.role = 'accountant'");
    });
    await t.test('newer enrollment changes class; importing older year does not regress it', async () => {
        const newer = payload(); newer.Students[0].academic_year = '2027-28'; newer.Students[0].class = '6'; newer.Fee_Assessments = []; newer.Payments = [];
        await commit(newer);
        const older = payload(); older.Students[0].academic_year = '2024-25'; older.Students[0].class = '3'; older.Fee_Assessments = []; older.Payments = [];
        await commit(older);
        assert.equal((await db.query('SELECT class FROM students')).rows[0].class, '6');
    });
    await t.test('database rejects duplicate receipts and changed payment keys atomically', async () => {
        const modified = payload(); modified.Payments[0].payment_key = 'different-key';
        await assert.rejects(commit(modified), /Receipt already exists/);
        modified.Payments[0].payment_key = payload().Payments[0].payment_key; modified.Payments[0].amount = 1;
        await assert.rejects(commit(modified), /Payment key has conflicting content/);
        assert.equal((await counts()).payments, 1);
    });
    await t.test('backend live collections include historical amounts in overpayment checks and balances', async () => {
        const student = (await db.query('SELECT id FROM students')).rows[0];
        const assignment = (await db.query('SELECT id FROM student_fee_assignments')).rows[0];
        const collect = amount => db.query(`SELECT record_student_fee_payment(p_student_id:=$1::uuid,p_academic_year:='2026-27',p_fee_assignment_id:=$2::int,p_amount:=$3::numeric,p_receipt_number:='NEW-R1') AS result`, [student.id, assignment.id, amount]);
        await assert.rejects(collect(15001), /OVERPAYMENT_REJECTED/);
        const result = (await collect(5000)).rows[0].result;
        assert.equal(result.previous_balance, 15000);
        assert.equal(result.remaining_balance, 10000);
        assert.equal((await counts()).transactions, 1);
        await assert.rejects(db.query(`SELECT record_student_fee_payment(p_student_id:=$1::uuid,p_academic_year:='2026-27',p_fee_assignment_id:=$2::int,p_amount:=1,p_receipt_number:='R001')`, [student.id, assignment.id]), /DUPLICATE_RECEIPT/);
    });
    await t.test('authenticated users cannot write import tables directly; read policy scopes school', async () => {
        await db.exec(`INSERT INTO academic_import_batches(school_id,fingerprint,filename,payload,created_by) VALUES('00000000-0000-0000-0000-000000000009','other','other','{}',auth.uid()); SET ROLE authenticated;`);
        const rows = await db.query('SELECT DISTINCT school_id FROM academic_import_batches');
        assert.deepEqual(rows.rows.map(r => r.school_id), [SCHOOL]);
        await assert.rejects(db.query('DELETE FROM academic_historical_payments'), /permission denied/);
        await db.exec('RESET ROLE');
    });
    await t.test('large synthetic workbooks import after repeated receipt groups are excluded', async () => {
        for (const year of ['2025-26', '2026-27']) {
            const data = api.normalize(syntheticAcademicImport(year));
            const receiptCounts = new Map();
            const receiptKey = p => `${p.academic_year}|${p.fee_head}|${p.receipt_number}`;
            for (const p of data.Payments) if (p.receipt_number) receiptCounts.set(receiptKey(p), (receiptCounts.get(receiptKey(p)) || 0) + 1);
            data.Payments = data.Payments.filter(p => !p.receipt_number || receiptCounts.get(receiptKey(p)) === 1);
            await commit(data);
            const result = (await db.query(`SELECT count(*)::int count,coalesce(sum(amount),0)::numeric paid FROM academic_historical_payments WHERE academic_year=$1 AND student_code <> 'S001'`, [year])).rows[0];
            assert.equal(result.count, data.Payments.length);
            assert.equal(Number(result.paid), data.Payments.reduce((sum, p) => sum + p.amount, 0));
        }
        assert.equal((await db.query("SELECT count(*)::int count FROM academic_enrollments WHERE student_code <> 'S001'")).rows[0].count, 1200);
        // Only the live test collection above created a transaction.
        assert.equal((await counts()).transactions, 1);
    });
    // Use real CASCADE relationships to verify cleanup never cascades into unrelated data.
    await db.exec(`ALTER TABLE student_fee_assignments ADD FOREIGN KEY(school_id,student_id) REFERENCES students(school_id,admission_number) ON DELETE CASCADE;
      ALTER TABLE student_fee_assignments ADD FOREIGN KEY(fee_category_id) REFERENCES categories(id) ON DELETE CASCADE;
      ALTER TABLE fee_payments ADD FOREIGN KEY(fee_assignment_id) REFERENCES student_fee_assignments(id) ON DELETE CASCADE;
      CREATE TABLE diary_test_records(id serial PRIMARY KEY,student_id uuid REFERENCES students(id) ON DELETE CASCADE);`);
    function cleanPayload(code, head = 'Tuition', year = '2026-27', className = '5') {
        const d = payload();
        d.Students[0].student_code = code; d.Students[0].admission_number = code; d.Students[0].student_name = 'Cleanup ' + code; d.Students[0].academic_year = year; d.Students[0].class = className;
        for (const sheet of ['Fee_Assessments','Payments']) for (const r of d[sheet]) { r.student_code = code; r.academic_year = year; r.fee_head = head; }
        d.Payments[0].payment_key = 'payment-' + code + '-' + year; d.Payments[0].receipt_number = 'receipt-' + code + '-' + year;
        return d;
    }
    const tagged = async (d, prefix = 'DPSS') => (await db.query(`SELECT import_academic_workbook($1::uuid,'tagged.xlsx',$2::jsonb,$3,'2026-12-06'::date) result`, [SCHOOL, JSON.stringify(d), prefix])).rows[0].result;
    const cleanup = async (ids, preview = true, school = SCHOOL) => (await db.query('SELECT delete_academic_imports($1::uuid,$2::uuid[],$3::boolean) result', [school, ids, preview])).rows[0].result;
    await t.test('editable prefix is persisted with supplied local date; replay keeps original tag', async () => {
        const d = cleanPayload('CLEAN-TAG');
        const first = await tagged(d, 'DPSS test');
        assert.equal(first.import_tag, 'DPSS test-2026-12-06');
        const again = await tagged(d, 'different-prefix');
        assert.equal(again.id, first.id); assert.equal(again.import_tag, first.import_tag);
        const list = (await db.query('SELECT list_academic_imports($1::uuid) result', [SCHOOL])).rows[0].result;
        assert.equal(list.find(b => b.id === first.id).new_students, 1);
        assert.equal(list.find(b => b.id === first.id).cleanup_supported, true);
        await assert.rejects(tagged(cleanPayload('CLEAN-BAD'), '  '), /tag prefix/);
        await cleanup([first.id], false);
    });
    await t.test('bulk tag cleanup previews without mutation, removes only owned data, keeps audits, permits reimport', async () => {
        const a = await tagged(cleanPayload('CLEAN-A', 'Cleanup Unique Head'), 'Fix');
        const b = await tagged(cleanPayload('CLEAN-B', 'Cleanup Unique Head'), 'Fix');
        const before = await counts();
        const blocked = await cleanup([a.id]);
        assert.equal(blocked.can_delete, false); // category is still used by B
        const preview = await cleanup([a.id, b.id]);
        assert.equal(preview.can_delete, true);
        assert.equal(preview.counts.new_students, 2); assert.equal(preview.counts.new_categories, 1);
        assert.deepEqual(await counts(), before);
        const result = await cleanup([a.id, b.id], false);
        assert.equal(result.deleted, true);
        assert.equal((await db.query("SELECT count(*)::int n FROM students WHERE admission_number IN ('CLEAN-A','CLEAN-B')")).rows[0].n, 0);
        assert.equal((await db.query("SELECT count(*)::int n FROM categories WHERE name='Cleanup Unique Head'")).rows[0].n, 0);
        assert.equal((await db.query('SELECT count(*)::int n FROM academic_import_batches WHERE id=ANY($1::uuid[]) AND deleted_at IS NOT NULL', [[a.id,b.id]])).rows[0].n, 2);
        assert.equal((await cleanup([a.id,b.id], false)).already_deleted, true);
        await assert.rejects(db.query(`INSERT INTO students(school_id,admission_number,name,class,status) VALUES($1,'CLEAN-A','Cleanup CLEAN-A','5','active')`, [SCHOOL]), /stale sync/);
        const retry = await tagged(cleanPayload('CLEAN-A', 'Cleanup Unique Head'), 'Fixed');
        assert.equal(retry.already_imported, false); assert.notEqual(retry.id, a.id);
        await cleanup([retry.id], false);
    });
    await t.test('shared student is kept when later import depends on it; selecting both reverses class changes', async () => {
        const a = await tagged(cleanPayload('CLEAN-SHARED', 'Tuition', '2025-26', '4'));
        const b = await tagged(cleanPayload('CLEAN-SHARED', 'Tuition', '2026-27', '5'));
        assert.equal((await cleanup([a.id])).can_delete, false);
        assert.equal((await cleanup([a.id,b.id])).can_delete, true);
        await cleanup([a.id,b.id], false);
        assert.equal((await db.query("SELECT count(*)::int n FROM students WHERE admission_number='CLEAN-SHARED'")).rows[0].n, 0);
    });
    await t.test('rollback restores earlier class and preserves pre-existing student and category', async () => {
        await db.query(`INSERT INTO students(school_id,admission_number,name,class,status) VALUES($1,'CLEAN-EXISTING','Cleanup CLEAN-EXISTING','4','active')`, [SCHOOL]);
        const a = await tagged(cleanPayload('CLEAN-EXISTING','Tuition','2025-26','4'));
        const b = await tagged(cleanPayload('CLEAN-EXISTING','Tuition','2026-27','5'));
        await cleanup([b.id], false);
        assert.equal((await db.query("SELECT class FROM students WHERE admission_number='CLEAN-EXISTING'")).rows[0].class, '4');
        await cleanup([a.id], false);
        assert.equal((await db.query("SELECT count(*)::int n FROM students WHERE admission_number='CLEAN-EXISTING'")).rows[0].n, 1);
        assert.equal((await db.query("SELECT count(*)::int n FROM categories WHERE name='Tuition'")).rows[0].n, 1);
    });
    await t.test('later edits block deletion atomically', async () => {
        const batch = await tagged(cleanPayload('CLEAN-EDITED'));
        await db.query("UPDATE student_fee_assignments SET assigned_amount=assigned_amount+1 WHERE student_id='CLEAN-EDITED'");
        assert.equal((await cleanup([batch.id])).can_delete, false);
        await assert.rejects(cleanup([batch.id], false), /Cleanup blocked/);
        assert.equal((await db.query('SELECT count(*)::int n FROM academic_historical_payments WHERE batch_id=$1', [batch.id])).rows[0].n, 1);
    });
    await t.test('live payment references and other-app cascade references block deletion', async () => {
        const a = await tagged(cleanPayload('CLEAN-LIVE'));
        const assignment = (await db.query("SELECT id FROM student_fee_assignments WHERE student_id='CLEAN-LIVE'")).rows[0];
        await db.query('INSERT INTO fee_payments(school_id,fee_assignment_id,status) VALUES($1,$2,\'completed\')', [SCHOOL, assignment.id]);
        assert.equal((await cleanup([a.id])).can_delete, false);
        const b = await tagged(cleanPayload('CLEAN-DIARY'));
        await db.query("INSERT INTO diary_test_records(student_id) SELECT id FROM students WHERE admission_number='CLEAN-DIARY'");
        const result = await cleanup([b.id]);
        assert.equal(result.can_delete, false); assert.ok(result.blockers.some(b => b.includes('diary_test_records')));
        await assert.rejects(cleanup([b.id], false), /Cleanup blocked/);
        assert.equal((await db.query('SELECT count(*)::int n FROM diary_test_records')).rows[0].n, 1);
        const c = await tagged(cleanPayload('CLEAN-ADHOC', 'Cleanup Adhoc Head'));
        await db.query("INSERT INTO transactions(school_id,type,main_category,sub_category,amount,is_deleted) VALUES($1,'income','Fees','Cleanup Adhoc Head',5,false)", [SCHOOL]);
        const categoryResult = await cleanup([c.id]);
        assert.equal(categoryResult.can_delete, false);
        assert.ok(categoryResult.blockers.some(b => b.includes('fee category is used by ledger')));
    });
    await t.test('cleanup enforces school, role, private core access, and legacy ownership limitations', async () => {
        const batch = await tagged(cleanPayload('CLEAN-ACCESS'));
        await assert.rejects(cleanup([batch.id], false, '00000000-0000-0000-0000-000000000009'), /Not authorized/);
        await db.exec("SET test.role='reader'");
        await assert.rejects(cleanup([batch.id]), /Not authorized/);
        await db.exec("SET test.role='accountant'; SET ROLE authenticated");
        await assert.rejects(db.query('SELECT import_academic_workbook_core($1::uuid,\'bad\',$2::jsonb)', [SCHOOL,JSON.stringify(payload())]), /permission denied/);
        await db.exec('RESET ROLE');
        const legacy = (await db.query(`INSERT INTO academic_import_batches(school_id,fingerprint,filename,payload,created_by,import_tag) VALUES($1,'legacy','old.csv','{}',auth.uid(),'Legacy-2026-12-06') RETURNING id`, [SCHOOL])).rows[0];
        assert.equal((await cleanup([legacy.id])).can_delete, false);
        await assert.rejects(cleanup([legacy.id], false), /ownership journal/);
    });
    await t.test('single installer upgrades an existing deployment atomically and remains rerunnable', async () => {
        const installer = fs.readFileSync(`${__dirname}/../INSTALL_ACADEMIC_IMPORT.sql`, 'utf8');
        const before = await counts();
        await db.exec(installer);
        await db.exec(installer);
        assert.deepEqual(await counts(), before);
        const rows = (await db.query(`SELECT oid::regprocedure::text signature FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname='import_academic_workbook'`)).rows;
        assert.equal(rows.length, 1);
        assert.match(rows[0].signature, /uuid,text,jsonb,text,date/);
        assert.equal((await commit(payload())).already_imported, true);
    });
    await t.test('section enrollments keep rolls by year and section and clean up with the workbook', async () => {
        const data = { format_version: 1, Students: [
            { student_code: 'OMR-LEDGER', student_name: 'Synthetic Student', academic_year: '2026-27',
                class: '6', section: 'A', roll_number: '00012', status: 'active' },
            { student_code: 'OMR-LEDGER', student_name: 'Synthetic Student', academic_year: '2026-27',
                class: '6', section: 'B', roll_number: '9000000012', status: 'active' },
            { student_code: 'OMR-LEDGER', student_name: 'Synthetic Student', academic_year: '2027-28',
                class: '7', section: 'A', roll_number: '48', status: 'active' },
        ], Fee_Assessments: [], Payments: [], Review_Issues: [] };
        assert.deepEqual(api.validate(data).errors, []);
        const result = await tagged(api.normalize(data));
        const selected = await db.query('select academic_year, class, section, roll_number from student_section_enrollments where batch_id = $1 order by academic_year, section', [result.id]);
        assert.deepEqual(selected.rows, data.Students.map(({ academic_year, class: cls, section, roll_number }) => ({ academic_year, class: cls, section, roll_number })));
        const duplicate = structuredClone(data);
        duplicate.Students.push(duplicate.Students[0]);
        assert.match(api.validate(duplicate).errors[0], /duplicate student/);
        await assert.rejects(tagged(api.normalize(duplicate)), /Duplicate Students row/);
        const sameRoll = structuredClone(data);
        sameRoll.Students = [{ ...sameRoll.Students[0], student_code: 'OTHER-LEDGER', roll_number: '12' }];
        await assert.rejects(tagged(api.normalize(sameRoll)), /Roll number .*already used/);
        assert.equal((await cleanup([result.id])).counts.section_enrollments, 3);
        await cleanup([result.id], false);
        assert.equal((await db.query('select count(*)::int n from student_section_enrollments where batch_id = $1', [result.id])).rows[0].n, 0);
    });
    await t.test('special-section roll follows the admission number and admin can mark enrollment left', async () => {
        const data = { format_version: 1, Students: [{ student_code: '9000000123', student_name: 'Synthetic Special',
            academic_year: '2026-27', class: '6', section: 'Special', status: 'active', roll_from_admission: 'yes' }],
            Fee_Assessments: [], Payments: [], Review_Issues: [] };
        assert.deepEqual(api.validate(data).errors, []);
        const result = await tagged(api.normalize(data));
        const section = (await db.query('select id, student_id, roll_number from student_section_enrollments where batch_id = $1', [result.id])).rows[0];
        assert.equal(section.roll_number, '9000000123');
        await db.query("update students set admission_number = '9000000456' where id = $1", [section.student_id]);
        assert.equal((await db.query('select roll_number from student_section_enrollments where id = $1', [section.id])).rows[0].roll_number, '9000000456');
        const args = [SCHOOL, section.id, section.student_id];
        const edit = "select save_student_section_enrollment($1, $2, $3, '2026-27', '6', 'Special', '', true, 'left') as saved";
        await assert.rejects(db.query(edit, args), /Only a Ledger admin/);
        await db.exec("set test.role = 'admin'");
        const changed = (await db.query(edit, args)).rows[0].saved;
        assert.equal(changed.status, 'left');
        assert.equal(changed.roll_number, '9000000456');
        assert.ok((await cleanup([result.id])).blockers.some(blocker => blocker.includes('section enrollment')));
    });
});
