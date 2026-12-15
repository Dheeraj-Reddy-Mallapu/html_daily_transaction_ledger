const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const api = require('../academic-import');

function uiHarness(bridge = {}) {
    const ids = [...fs.readFileSync(`${__dirname}/../index.html`, 'utf8').matchAll(/\bid="([^"]+)"/g)].map(m => m[1]);
    const elements = new Map(ids.map(id => [id, { id, hidden: true, disabled: id === 'academicImportConfirm', checked: false, value: '', textContent: '', innerHTML: '', style: {},
        setAttribute(name,value) { this[name] = value; }, removeAttribute(name) { delete this[name]; }, scrollIntoView() {} }]));
    elements.get('academicImportTagPrefix').value = 'Import';
    const listeners = {};
    const context = {
        AcademicImport: api, navigator: { onLine: true }, localStorage: { getItem: () => '{}' }, setTimeout,
        addEventListener() {},
        document: {
            getElementById: id => { assert.ok(elements.has(id), id); return elements.get(id); },
            querySelectorAll: selector => selector === '[data-academic-payment]:checked' ? [{ dataset: { academicPayment: '0' } }] : [],
            addEventListener: (name, handler) => { listeners[name] = handler; }
        },
        academicImportBridge: { school: async () => 'school', isReady: () => true, checkBackend: async () => true,
            existing: () => ({ students: [], payments: [] }), commit: async () => ({ id: 'batch' }), ...bridge }
    };
    context.window = context;
    vm.runInNewContext(fs.readFileSync(`${__dirname}/../academic-import-ui.js`, 'utf8'), context);
    listeners.DOMContentLoaded();
    const preview = async () => {
        await context.previewAcademicWorkbook({ target: { files: [{ name: 'sample.json', size: 100, text: async () => JSON.stringify(api.template()) }] } });
        elements.get('academicImportAcknowledge').checked = true;
        elements.get('academicImportAcknowledge').onchange();
    };
    return { context, elements, preview };
}

test('missing migration-13 API disables confirmation before any import and offers setup SQL', async () => {
    let commits = 0;
    const { context, elements, preview } = uiHarness({
        checkBackend: async () => { throw { code: 'PGRST202', message: 'Could not find the function public.list_academic_imports in the schema cache' }; },
        commit: async () => { commits++; }
    });
    await context.openAcademicImportModal(); await preview();
    assert.equal(elements.get('academicImportConfirm').disabled, true);
    assert.equal(elements.get('academicImportSetupHelp').hidden, false);
    assert.match(elements.get('academicImportStatus').textContent, /INSTALL_ACADEMIC_IMPORT.sql/);
    await context.confirmAcademicWorkbook();
    assert.equal(commits, 0);
});

test('unresolved tagged import RPC locks further attempts and reports that no rows were imported', async () => {
    const { context, elements, preview } = uiHarness({ commit: async () => { throw { code: 'PGRST202', message: 'Could not find the function public.import_academic_workbook in the schema cache' }; } });
    await context.openAcademicImportModal(); await preview();
    assert.equal(elements.get('academicImportConfirm').disabled, false);
    await context.confirmAcademicWorkbook();
    assert.equal(elements.get('academicImportConfirm').disabled, true);
    assert.equal(elements.get('academicImportSetupHelp').hidden, false);
    assert.match(elements.get('academicImportStatus').textContent, /did not import any records/);
});

test('network failure does not incorrectly recommend reinstalling the database', async () => {
    const { context, elements, preview } = uiHarness({ checkBackend: async () => { throw new Error('Failed to fetch'); } });
    await context.openAcademicImportModal(); await preview();
    assert.equal(elements.get('academicImportConfirm').disabled, true);
    assert.equal(elements.get('academicImportSetupHelp').hidden, true);
    assert.match(elements.get('academicImportStatus').textContent, /Failed to fetch/);
});
