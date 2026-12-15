const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const api = require('../academic-import');
const { syntheticAcademicImport } = require('./fixtures/academic-import.cjs');
test('import tags use an editable prefix and local date, including a UTC boundary', () => {
    const local = { getFullYear: () => 2026, getMonth: () => 11, getDate: () => 6 };
    assert.equal(api.localDate(local), '2026-12-06');
    assert.equal(api.importTag(' DPSS test ', api.localDate(local)), 'DPSS test-2026-12-06');
    assert.throws(() => api.importTag(' ', '2026-12-06'));
    assert.throws(() => api.importTag('Import', '2026-02-30'));
});

test('standard format preserves blanks, leading-zero IDs and annual amounts', () => {
    const input = api.template();
    input.Students[0].phone = '0012345678';
    const result = api.validate(input);
    assert.deepEqual(result.errors, []);
    assert.equal(result.data.Students[0].phone, '0012345678');
    assert.equal(result.data.Payments[0].payment_method, '');
    assert.deepEqual(result.totals['2026-27 / Tuition'], { assessed: 25000, paid: 10000 });
});
test('bad identities, orphan payments, duplicate assignments, dates and amounts block import', () => {
    for (const mutate of [
        d => { d.Students[0].academic_year = '2026-28'; },
        d => { d.Payments[0].student_code = 'UNKNOWN'; },
        d => { d.Fee_Assessments.push({ ...d.Fee_Assessments[0] }); },
        d => { d.Payments[0].amount = -5; },
        d => { d.Payments[0].payment_date = '2026-02-30'; },
        d => { d.Payments.push({ ...d.Payments[0] }); },
        d => { d.Students.push({ ...d.Students[0], student_name: 'Someone Else', academic_year: '2025-26' }); }
    ]) {
        const data = api.template(); mutate(data);
        assert.ok(api.validate(data).errors.length);
    }
});
test('unknown dates and inconsistent source discounts stay visible without inventing facts', () => {
    const data = api.template();
    data.Payments[0].payment_date = '';
    data.Fee_Assessments[0].discount_amount = -100;
    const result = api.validate(data);
    assert.deepEqual(result.errors, []);
    assert.equal(result.data.Payments[0].payment_date, '');
    assert.equal(result.data.Fee_Assessments[0].agreed_amount, 25000);
    assert.ok(result.warnings.length >= 2);
});
test('synthetic multi-year packages have valid references and unique payment keys', () => {
    for (const year of ['2025-26', '2026-27']) {
        const data = syntheticAcademicImport(year);
        const result = api.validate(data);
        assert.deepEqual(result.errors, []);
        assert.equal(new Set(data.Payments.map(p => p.payment_key)).size, data.Payments.length);
        assert.equal(result.data.Students.length, year === '2025-26' ? 550 : 650);
        if (year === '2025-26') assert.ok(data.Payments.every(p => !p.payment_date));
    }
});
test('synthetic admission codes are unique and preserved as student identities', () => {
    const data = syntheticAcademicImport('2026-27');
    assert.equal(new Set(data.Students.map(s => s.admission_number)).size, data.Students.length);
    for (const student of data.Students) assert.equal(student.student_code, student.admission_number);
});
test('synthetic students keep stable identities while progressing to the next class', () => {
    const old = syntheticAcademicImport('2025-26');
    const current = syntheticAcademicImport('2026-27');
    const nextByCode = new Map(current.Students.map(student => [student.student_code, student]));
    for (const student of old.Students) {
        const next = nextByCode.get(student.student_code);
        assert.ok(next);
        assert.equal(Number(next.class), Number(student.class) + 1);
        assert.equal(next.student_name, student.student_name);
    }
    const combined = Object.fromEntries(['Students','Fee_Assessments','Payments','Review_Issues'].map(sheet => [sheet, old[sheet].concat(current[sheet])]));
    assert.deepEqual(api.validate(combined).errors, []);
});
test('historical collections reduce student dues alongside new receipts without cash postings', () => {
    const source = fs.readFileSync(`${__dirname}/../app.js`, 'utf8');
    const start = source.indexOf('        window.getStudentFeeDues =');
    const end = source.indexOf('        function renderFeesOverview()', start);
    const ctx = {
        window: {}, Date, getCurrentAcademicYear: () => '2026-27',
        studentFeeAssignments: [{ id: 1, student_id: 'S001', academic_year: '2026-27', fee_category_id: 3, assigned_amount: 30000, discount_amount: 5000 }],
        categories: [{ id: 3, name: 'Tuition', frequency: 'Yearly' }],
        getCategoryFrequency: cat => cat.frequency,
        feePayments: [{ transaction_id: 1, student_admission_number: 'S001', academic_year: '2026-27', fee_type: 'Tuition', amount: 2000 }],
        transactions: [{ id: 1, type: 'income', amount: 2000 }],
        historicalAcademicPayments: [{ student_code: 'S001', academic_year: '2026-27', fee_head: 'Tuition', amount: 10000, payment_key: 'old' }]
    };
    vm.runInNewContext(source.slice(start, end), ctx);
    const dues = ctx.window.getStudentFeeDues({ admissionNumber: 'S001' }, '2026-27');
    assert.equal(dues.reduce((s, d) => s + d.paid_amount, 0), 12000);
    assert.equal(dues.reduce((s, d) => s + d.due_amount, 0), 13000);
    assert.equal(ctx.transactions.length, 1);
    assert.equal(ctx.window.getStudentFeeDues({ admissionNumber: 'S001' }, '2025-26').length, 0);
});
test('enrollment projections retain class history and exclude absent years', () => {
    const source = fs.readFileSync(`${__dirname}/../app.js`, 'utf8');
    const start = source.indexOf('        function studentsForAcademicYear(');
    const end = source.indexOf('        async function loadAcademicImportData()', start);
    const ctx = { students: [{ admissionNumber: 'S1', class: '6' }], academicEnrollments: [
        { student_code: 'S1', academic_year: '2025-26', details: { class: '5' } },
        { student_code: 'S1', academic_year: '2026-27', details: { class: '6' } }
    ] };
    vm.runInNewContext(source.slice(start, end), ctx);
    assert.equal(ctx.studentsForAcademicYear('2025-26')[0].class, '5');
    assert.equal(ctx.studentsForAcademicYear('2026-27')[0].class, '6');
    assert.equal(ctx.studentsForAcademicYear('2024-25').length, 0);
    assert.equal(ctx.students[0].class, '6');
});
test('school-scoped pagination loads more than the default 1,000 records', async () => {
    const source = fs.readFileSync(`${__dirname}/../app.js`, 'utf8');
    const start = source.indexOf('        async function fetchAllSchoolRows(');
    const end = source.indexOf('        async function syncAllFromSupabase(', start);
    const rows = Array.from({ length: 1214 }, (_, id) => ({ id }));
    const calls = [];
    const chain = { select: () => chain, eq: (field, value) => { assert.equal(field, 'school_id'); assert.equal(value, 'school'); return chain; }, order: () => chain,
        range: async (first, last) => { calls.push([first, last]); return { data: rows.slice(first, last + 1) }; } };
    const ctx = { resolveLedgerSchoolId: async () => 'school', supabaseClient: { from: () => chain } };
    vm.runInNewContext(source.slice(start, end), ctx);
    const result = await ctx.fetchAllSchoolRows('student_fee_assignments', 'id');
    assert.equal(result.data.length, 1214);
    assert.equal(calls.length, 3);
});
test('cleanup clears deleted cached rows and restores directory updates even if refresh fails', async () => {
    const source = fs.readFileSync(`${__dirname}/../app.js`, 'utf8');
    const start = source.indexOf('        window.academicImportBridge.cleanup =');
    const end = source.indexOf('        function saveStudents()', start);
    const persisted = new Map(), calls = [];
    const ctx = {
        window: { academicImportBridge: {} }, navigator: { onLine: true }, currentUser: { id: 'user' },
        supabaseClient: { rpc: async (name, args) => { calls.push({ name, args }); return { data: {
            deleted: true, removed_student_codes: ['NEW'], removed_assignment_ids: ['1'], removed_category_ids: ['10'],
            restored_students: [{ id: 'existing', admission_number: 'EXISTING', class: '4', status: 'active' }]
        } }; } },
        getSyncQueue: () => [], students: [{ admissionNumber: 'NEW' }, { id: 'existing', admissionNumber: 'EXISTING', class: '5' }],
        studentFeeAssignments: [{ id: 1 }, { id: 2 }], categories: [{ id: 10 }, { id: 11 }],
        academicEnrollments: [{ batch_id: 'delete' }, { batch_id: 'keep' }], historicalAcademicPayments: [{ batch_id: 'delete' }],
        localStorage: { setItem: (k,v) => persisted.set(k,v), removeItem: k => persisted.delete(k) }, STUDENT_FEE_ASSIGNMENTS_KEY: 'assignments',
        saveStudents: () => {}, saveCategories: () => {},
        syncAllFromSupabase: async options => { assert.equal(options.pullOnly, true); assert.equal(options.replaceImportedState, true); return false; }
    };
    vm.runInNewContext(source.slice(start, end), ctx);
    const result = await ctx.window.academicImportBridge.cleanup('school', ['delete'], false);
    assert.equal(ctx.students.length, 1); assert.equal(ctx.students[0].class, '4');
    assert.equal(ctx.studentFeeAssignments[0].id, 2); assert.equal(ctx.categories[0].id, 11);
    assert.equal(ctx.academicEnrollments.length, 1); assert.equal(ctx.historicalAcademicPayments.length, 0);
    assert.equal(JSON.parse(persisted.get('assignments')).length, 1);
    assert.match(result.refresh_warning, /Deletion committed/);
    assert.equal(calls[0].args.p_preview, false);
});
test('normal sync neither uploads nor retains stale rows owned by deleted imports', async () => {
    const source = fs.readFileSync(`${__dirname}/../app.js`, 'utf8');
    const start = source.indexOf('        async function syncAllFromSupabase(');
    const end = source.indexOf('        function handleAuthStateChange(', start);
    const uploads = [], errors = [];
    const freeStudent = { id: 'free', admission_number: 'FREE', name: 'Independent student', class: '5' };
    const freeAssignment = { id: 2, student_id: 'FREE', academic_year: '2026-27', fee_category_id: 3, assigned_amount: 50 };
    const ctx = {
        supaConfig: { table: 'transactions' }, window: {}, navigator: { onLine: true }, currentUser: {},
        console: { warn() {}, log() {}, error: (...args) => errors.push(args) },
        supabaseClient: { from: table => ({
            select: async () => ({ data: table === 'categories' ? [{ id: 1, name: 'Fees' }] : [] }),
            upsert: async rows => { uploads.push({ table, rows }); return {}; }
        }) },
        resolveLedgerSchoolId: async () => 'school',
        fetchAllSchoolRows: async table => ({ data: table === 'academic_import_changes' ? [
            { entity: 'students', after_row: { admission_number: 'DELETED' } },
            { entity: 'student_fee_assignments', after_row: { student_id: 'DELETED', academic_year: '2026-27', fee_category_id: 3 } }
        ] : table === 'students' ? [freeStudent] : table === 'student_fee_assignments' ? [freeAssignment] : [] }),
        students: [{ admissionNumber: 'DELETED', name: 'Old import' }, { admissionNumber: 'FREE', name: 'Independent student' }],
        studentFeeAssignments: [{ id: 1, student_id: 'DELETED', academic_year: '2026-27', fee_category_id: 3 }, freeAssignment],
        feeStructures: [], feePayments: [], transactions: [], categories: [], tags: [], revisions: [], activities: [],
        localStorage: { getItem: () => null, setItem() {} },
        STUDENT_FEE_ASSIGNMENTS_KEY: 'assignments', FEE_STRUCTURES_KEY: 'structures', FEE_PAYMENTS_KEY: 'payments',
        getSyncQueue: () => [], getLocalFacultyData: () => [], loadAcademicImportData: async () => true
    };
    for (const name of ['showToast','pushFeeStructure','saveStudents','updateStudentCountDisplay','saveCategories','saveTags','saveRevisions','saveActivities','renderActivities','stitchFacultyToTransactions','saveData','renderAll']) ctx[name] = () => {};
    vm.runInNewContext(source.slice(start, end), ctx);
    assert.equal(await ctx.syncAllFromSupabase(), true, JSON.stringify(errors));
    assert.equal(uploads.length, 2);
    assert.equal(uploads.find(u => u.table === 'students').rows[0].admission_number, 'FREE');
    assert.equal(uploads.find(u => u.table === 'student_fee_assignments').rows[0].student_id, 'FREE');
    assert.equal(ctx.students.length, 1); assert.equal(ctx.students[0].admissionNumber, 'FREE');
    assert.equal(ctx.studentFeeAssignments.length, 1); assert.equal(ctx.studentFeeAssignments[0].student_id, 'FREE');
});
