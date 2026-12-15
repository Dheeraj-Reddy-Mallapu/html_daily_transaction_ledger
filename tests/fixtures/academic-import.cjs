// Generated fictional records only. Never derive public test fixtures from school data.
function syntheticAcademicImport(year) {
    const count = year === '2025-26' ? 550 : 650;
    const data = { format_version: 1, Students: [], Fee_Assessments: [], Payments: [], Review_Issues: [] };
    for (let index = 0; index < count; index++) {
        const suffix = String(index + 1).padStart(4, '0');
        const code = `EXAMPLE-${suffix}`;
        data.Students.push({ student_code: code, student_name: `Fictional Student ${suffix}`, academic_year: year,
            class: String(index % 8 + (year === '2025-26' ? 1 : 2)), admission_number: code,
            section: 'A', roll_number: String(index + 1), parent_name: '', phone: '', status: 'active' });
        data.Fee_Assessments.push({ student_code: code, academic_year: year, fee_head: 'Tuition', agreed_amount: 25000,
            gross_amount: 30000, discount_amount: 5000, remarks: 'Synthetic test assessment' });
        data.Fee_Assessments.push({ student_code: code, academic_year: year, fee_head: 'Transport', agreed_amount: 5000,
            gross_amount: '', discount_amount: '', remarks: 'Synthetic test assessment' });
        data.Payments.push({ payment_key: `EXAMPLE-PAY-${year}-${suffix}`, student_code: code, academic_year: year,
            fee_head: 'Tuition', amount: 10000, term: '1',
            receipt_number: index % 80 < 2 ? `EXAMPLE-DUP-${year}-${Math.floor(index / 80)}` : `EXAMPLE-RECEIPT-${year}-${suffix}`,
            payment_date: year === '2025-26' ? '' : '2026-06-01', payment_method: '', remarks: 'Synthetic test collection' });
    }
    return data;
}
module.exports = { syntheticAcademicImport };
