// Export the converter's JSON using the bundled artifact-tool public API.
// ARTIFACT_RUNTIME points to a temporary directory with bundled node_modules linked.
import fs from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
const require = createRequire(path.join(process.env.ARTIFACT_RUNTIME, 'package.json'));
const { Workbook, SpreadsheetFile } = await import(pathToFileURL(require.resolve('@oai/artifact-tool')).href);
const { columns, template } = createRequire(import.meta.url)('../academic-import.js');
const outputDir = path.resolve(process.argv[2] || 'data/DPSS');
const previewDir = path.resolve(process.env.ARTIFACT_PREVIEWS || '/tmp/academic-import-previews');
await fs.mkdir(previewDir, { recursive: true });
for (const year of (process.argv.slice(3).length ? process.argv.slice(3) : ['2025-26', '2026-27', 'template'])) {
    const data = year === 'template' ? template() : JSON.parse(await fs.readFile(path.join(outputDir, `academic_import_${year}.json`), 'utf8'));
    const workbook = Workbook.create();
    for (const [name, fields] of Object.entries(columns)) {
        const sheet = workbook.worksheets.add(name);
        const matrix = [fields, ...data[name].map(row => fields.map(field => row[field] ?? ''))];
        sheet.getRange('A1').write(matrix);
        const used = sheet.getRangeByIndexes(0, 0, matrix.length, fields.length);
        used.format.font = { name: 'Helvetica Neue', size: 10, color: '#233B50' };
        used.format.verticalAlignment = 'center';
        used.format.rowHeight = 14;
        sheet.getRangeByIndexes(0, 0, 1, fields.length).format = {
            fill: '#F2F2F2', font: { name: 'Helvetica Neue', size: 10, bold: true, color: '#233B50' },
            horizontalAlignment: 'center', verticalAlignment: 'center'
        };
        for (let ci = 0; ci < fields.length; ci++) {
            const field = fields[ci];
            const col = sheet.getRangeByIndexes(0, ci, matrix.length, 1);
            col.format.columnWidth = ['remarks','issue','proposed_resolution','original_value'].includes(field) ? 70 : ['student_name','source_file'].includes(field) ? 42 : ['student_code','payment_key'].includes(field) ? 38 : 23;
            if (matrix.length > 1) {
                const body = sheet.getRangeByIndexes(1, ci, matrix.length - 1, 1);
                body.format.numberFormat = ['amount','agreed_amount','gross_amount','discount_amount'].includes(field) ? '#,##0.00' : '@';
                body.format.horizontalAlignment = ['amount','agreed_amount','gross_amount','discount_amount'].includes(field) ? 'right' : 'left';
                if (['remarks','issue','proposed_resolution','original_value'].includes(field)) body.format.wrapText = true;
            }
        }
        for (let ri = 1; ri < matrix.length; ri++) {
            const lines = Math.max(1, ...fields.map((field, ci) => ['remarks','issue','proposed_resolution','original_value'].includes(field) ? Math.ceil(String(matrix[ri][ci]).length / 90) : 1));
            if (lines > 1) sheet.getRangeByIndexes(ri, 0, 1, fields.length).format.rowHeight = lines * 14;
        }
        sheet.freezePanes.freezeRows(1);
        sheet.showGridLines = false;
        // Machine-readable input tables intentionally start at A1, without titles.
    }
    workbook.recalculate();
    for (const name of Object.keys(columns)) {
        const last = name === 'Review_Issues' ? 'G' : name === 'Fee_Assessments' ? 'G' : 'J';
        const preview = await workbook.render({ sheetName: name, range: `A1:${last}7`, scale: 1, format: 'png' });
        await fs.writeFile(path.join(previewDir, `${year}-${name}.png`), new Uint8Array(await preview.arrayBuffer()));
    }
    const file = await SpreadsheetFile.exportXlsx(workbook);
    const name = year === 'template' ? 'academic_year_import_template.xlsx' : `academic_import_${year}.xlsx`;
    await file.save(path.join(outputDir, name));
    console.log(`Exported ${name}`);
}
