/* Standard academic-year interchange format. No school-specific column guessing here. */
(function (root) {
    'use strict';
    const columns = {
        Students: ['student_code', 'student_name', 'academic_year', 'class', 'admission_number', 'section', 'roll_number', 'parent_name', 'phone', 'status', 'roll_from_admission'],
        Fee_Assessments: ['student_code', 'academic_year', 'fee_head', 'agreed_amount', 'gross_amount', 'discount_amount', 'remarks'],
        Payments: ['payment_key', 'student_code', 'academic_year', 'fee_head', 'amount', 'term', 'receipt_number', 'payment_date', 'payment_method', 'remarks'],
        Review_Issues: ['source_file', 'source_sheet', 'source_row', 'field', 'original_value', 'issue', 'proposed_resolution']
    };
    const required = { Students: columns.Students.slice(0, 4), Fee_Assessments: columns.Fee_Assessments.slice(0, 4), Payments: columns.Payments.slice(0, 5) };
    const text = v => v == null ? '' : String(v).trim();
    function localDate(date = new Date()) {
        return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, '0')}-${String(date.getDate()).padStart(2, '0')}`;
    }
    function importTag(prefix, date) {
        prefix = text(prefix);
        if (!prefix || prefix.length > 80 || /[\u0000-\u001f\u007f]/.test(prefix)) throw new Error('Enter an import tag prefix (1–80 characters).');
        if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || !Number.isFinite(Date.parse(date)) || new Date(date).toISOString().slice(0, 10) !== date) throw new Error('Invalid import tag date.');
        return `${prefix}-${date}`;
    }
    const key = r => `${r.student_code}\u001f${r.academic_year}`;
    const headKey = r => `${key(r)}\u001f${r.fee_head.toLowerCase()}`;
    function normalize(input) {
        if (input.format_version !== undefined && input.format_version !== 1) throw new Error('Unsupported import format_version. Use version 1.');
        const out = { format_version: 1 };
        for (const [sheet, fields] of Object.entries(columns)) {
            if (!Array.isArray(input[sheet]) && sheet !== 'Review_Issues') throw new Error(`Missing ${sheet} sheet.`);
            out[sheet] = (input[sheet] || []).filter(r => fields.some(f => text(r[f]))).map(r => {
                const row = {};
                for (const f of fields) row[f] = text(r[f]);
                for (const f of ['agreed_amount', 'gross_amount', 'discount_amount', 'amount']) {
                    if (fields.includes(f) && row[f] !== '') row[f] = Number(row[f]);
                }
                if (sheet === 'Students') {
                    row.status ||= 'active';
                    if (!row.roll_from_admission) delete row.roll_from_admission;
                }
                return row;
            });
        }
        return out;
    }
    function validate(input) {
        const errors = [], warnings = [];
        let data;
        try { data = normalize(input); } catch (e) { return { errors: [e.message], warnings, data: null }; }
        if (!data.Students.length) errors.push('Students must contain at least one enrollment.');
        const enrollments = new Set(), sectionRows = new Set(), assessments = new Set(), payments = new Set(), receipts = new Set();
        const studentNames = new Map();
        for (const sheet of Object.keys(required)) {
            data[sheet].forEach((r, i) => {
                const location = `${sheet} row ${i + 2}`;
                for (const f of required[sheet]) if (r[f] === '') errors.push(`${location}: ${f} is required.`);
                if (!/^\d{4}-\d{2}$/.test(r.academic_year) || Number(r.academic_year.slice(5)) !== (Number(r.academic_year.slice(0, 4)) + 1) % 100) errors.push(`${location}: use academic year YYYY-YY.`);
                if (sheet === 'Students') {
                    const sectionKey = JSON.stringify([key(r), r.class.toLowerCase(), r.section.toLowerCase()]);
                    if (sectionRows.has(sectionKey)) errors.push(`${location}: duplicate student, year, class and section.`);
                    sectionRows.add(sectionKey);
                    enrollments.add(key(r));
                    if (r.roll_from_admission && !/^(true|false|yes|no|y|n|0|1)$/i.test(r.roll_from_admission)) {
                        errors.push(`${location}: roll_from_admission must be yes or no.`);
                    }
                    if (!['active', 'inactive'].includes(r.status)) errors.push(`${location}: status must be active or inactive.`);
                    const name = r.student_name.toLowerCase().replace(/\s+/g, ' ');
                    if (studentNames.has(r.student_code) && studentNames.get(r.student_code) !== name) errors.push(`${location}: student code has conflicting names.`);
                    studentNames.set(r.student_code, name);
                    if (/^DPSS-P-/.test(r.student_code)) warnings.push(`${location}: provisional student code ${r.student_code}; review identity before import.`);
                } else {
                    if (!enrollments.has(key(r))) errors.push(`${location}: student/year has no Students row.`);
                    const amount = sheet === 'Payments' ? r.amount : r.agreed_amount;
                    if (!Number.isFinite(amount) || amount < 0 || (sheet === 'Payments' && amount === 0)) errors.push(`${location}: invalid amount.`);
                    if (sheet === 'Fee_Assessments') {
                        if (assessments.has(headKey(r))) errors.push(`${location}: duplicate assessment.`);
                        assessments.add(headKey(r));
                        for (const f of ['gross_amount', 'discount_amount']) if (r[f] !== '' && !Number.isFinite(r[f])) errors.push(`${location}: invalid ${f}.`);
                        if (r.gross_amount !== '' && r.discount_amount !== '' && Math.abs(r.gross_amount - r.discount_amount - r.agreed_amount) > .01) warnings.push(`${location}: gross minus discount differs from agreed amount; agreed amount is authoritative.`);
                    } else {
                        if (!assessments.has(headKey(r))) errors.push(`${location}: payment has no fee assessment.`);
                        if (payments.has(r.payment_key)) errors.push(`${location}: duplicate payment key.`);
                        payments.add(r.payment_key);
                        if (r.term && !['1', '2', '3'].includes(r.term)) errors.push(`${location}: term must be 1, 2, 3 or blank.`);
                        if (r.payment_date && (!/^\d{4}-\d{2}-\d{2}$/.test(r.payment_date) || !Number.isFinite(Date.parse(r.payment_date)) || new Date(r.payment_date).toISOString().slice(0, 10) !== r.payment_date)) errors.push(`${location}: invalid ISO payment date.`);
                        if (!r.payment_date) warnings.push(`${location}: payment date unknown; retained as historical collection.`);
                        if (r.receipt_number) {
                            const receipt = `${r.academic_year}|${r.fee_head.toLowerCase()}|${r.receipt_number}`;
                            if (receipts.has(receipt)) warnings.push(`${location}: repeated receipt ${r.receipt_number}; verify allocations.`);
                            receipts.add(receipt);
                        }
                    }
                }
            });
        }
        if (data.Review_Issues.length) warnings.push(`${data.Review_Issues.length} source issues require review (see Review_Issues).`);
        const totals = {};
        for (const sheet of ['Fee_Assessments', 'Payments']) for (const r of data[sheet]) {
            const k = `${r.academic_year} / ${r.fee_head}`;
            totals[k] ||= { assessed: 0, paid: 0 };
            totals[k][sheet === 'Payments' ? 'paid' : 'assessed'] += Number(r[sheet === 'Payments' ? 'amount' : 'agreed_amount']) || 0;
        }
        return { data, errors, warnings, totals };
    }
    function template() {
        return {
            Students: [{ student_code: 'S001', student_name: 'Sample Student', academic_year: '2026-27', class: '5', admission_number: 'S001', status: 'active' }],
            Fee_Assessments: [{ student_code: 'S001', academic_year: '2026-27', fee_head: 'Tuition', agreed_amount: 25000, gross_amount: 30000, discount_amount: 5000 }],
            Payments: [{ payment_key: 'S001-2026-27-TUI-001', student_code: 'S001', academic_year: '2026-27', fee_head: 'Tuition', amount: 10000, term: '1', receipt_number: 'R001', payment_date: '2026-06-01' }], Review_Issues: []
        };
    }
    const api = { columns, normalize, validate, template, localDate, importTag };
    if (typeof module !== 'undefined' && module.exports) module.exports = api;
    root.AcademicImport = api;
})(typeof window !== 'undefined' ? window : globalThis);
