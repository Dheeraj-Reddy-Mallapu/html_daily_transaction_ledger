// Assemble original migrations into one transaction; never include mock Auth or Diary SQL.
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '..');
const sources = [
 'standalone/00_bootstrap.sql','migrations.sql','migrations_fees.sql',
 '01_phase3_ledger_preflight_single_school.sql','02_phase3_ledger_migration_single_school.sql',
 '05_faculty_directory_salary_expenses.sql','06_fix_transactions_id_sequence_and_faculty_salary.sql',
 '08_fix_student_import_and_fee_assignments_rls.sql','09_student_fee_faculty_expense_indexing.sql',
 'standalone/11_ledger_only.sql','12_academic_year_import.sql','13_academic_import_tags_and_cleanup.sql','14_student_section_enrollments.sql'
];
function build({reset = false} = {}) {
 const selected = reset ? ['standalone/prepare_disposable_reset.sql', ...sources] : sources;
 const body = selected.map(name => `\n-- Source: ${name}\n` + fs.readFileSync(path.join(root,name),'utf8')
  .replace(/^\s*(?:BEGIN|COMMIT);\s*$/gm,'')).join('\n');
 return '-- GENERATED: node scripts/build_standalone_installer.cjs\n' +
  (reset
   ? '-- UNUSED PROJECT RESET: archive conflicting Ledger objects, then install fresh Ledger atomically.\n' +
     '-- Existing public Ledger data is NOT migrated. Auth accounts, files and unrelated tables are retained.\nBEGIN;\n'
   : '-- Fresh, dedicated Supabase project only. Run this entire file once in SQL Editor.\nBEGIN;\n') + body + `
DO $$ BEGIN
 IF (SELECT count(*) FROM public.schools) <> 1
 OR to_regprocedure('public.import_academic_workbook(uuid,text,jsonb,text,date)') IS NULL
 OR to_regprocedure('public.list_academic_imports(uuid)') IS NULL
 OR to_regprocedure('public.delete_academic_imports(uuid,uuid[],boolean)') IS NULL THEN
  RAISE EXCEPTION 'Standalone installation verification failed';
 END IF;
END $$;
NOTIFY pgrst, 'reload schema';
COMMIT;
SELECT 'Ledger installed. Create an Auth user, then run standalone/PROVISION_USER.sql.' AS result;
`;
}
if(require.main===module) {
 fs.writeFileSync(path.join(root,'INSTALL_LEDGER_STANDALONE.sql'),build());
 fs.writeFileSync(path.join(root,'REINSTALL_LEDGER_DISPOSABLE.sql'),build({reset:true}));
 console.log('Built INSTALL_LEDGER_STANDALONE.sql and REINSTALL_LEDGER_DISPOSABLE.sql');
}
module.exports={build,sources};
