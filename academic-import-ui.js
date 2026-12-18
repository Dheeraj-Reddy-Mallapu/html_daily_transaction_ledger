(function () {
    'use strict';
    const byId = id => document.getElementById(id);
    const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
    let draft = null, filename = '', schoolId = null, busy = false, readToken = 0;
    let schoolToken = 0, schoolChecking = false, fileLoading = false, validationPassed = false, backendReady = false, backendError = '';
    function status(message) { byId('academicImportStatus').textContent = message; }
    function missingImportApi(error) {
        return ['PGRST202', 'PGRST203'].includes(error?.code) || /could not find the function.*(import_academic_workbook|list_academic_imports).*schema cache/i.test(error?.message || '');
    }
    function showBackendError(error) {
        backendReady = false;
        const missing = missingImportApi(error);
        backendError = missing
            ? 'Database import setup is missing or outdated. Run INSTALL_ACADEMIC_IMPORT.sql, then reload the app.'
            : `Cannot verify the database import setup: ${error.message || error}`;
        byId('academicImportSetupHelp').hidden = !missing;
        status(backendError);
    }
    function importNotReadyReason() {
        if (busy) return 'Import is in progress.';
        if (fileLoading) return 'Preparing file preview…';
        if (!draft || byId('academicImportPreview').hidden) return 'Choose a valid file to preview.';
        if (schoolChecking) return 'Checking school connection…';
        if (backendError) return backendError;
        if (!schoolId) return 'Connect to a school before importing.';
        if (!navigator.onLine) return 'Connect to the internet before importing.';
        if (!window.academicImportBridge?.isReady?.()) return 'Sign in before importing.';
        if (!backendReady) return 'Database import setup has not been verified.';
        if (!tagValid) return 'Enter a valid tag prefix.';
        if (!validationPassed) return 'Resolve the validation errors in the preview.';
        if (!byId('academicImportAcknowledge').checked) return 'Review the preview and check the confirmation.';
        return '';
    }
    function updateImportReadiness() {
        const reason = importNotReadyReason();
        byId('academicImportConfirm').disabled = Boolean(reason);
        byId('academicImportConfirm').setAttribute('aria-disabled', String(Boolean(reason)));
        byId('academicImportReadiness').textContent = reason || 'Ready to import.';
        return !reason;
    }
    function importProgress(stage, counts) {
        const labels = {
            checking: 'Step 1 of 3 — Checking import…',
            saving: 'Step 2 of 3 — Saving records…',
            refreshing: 'Step 3 of 3 — Refreshing app data…',
            complete: 'Import complete',
            refresh_warning: 'Import saved — refresh needed',
            error: 'Import could not be confirmed'
        };
        const bar = byId('academicImportProgressBar');
        byId('academicImportProgress').hidden = false;
        byId('academicImportProgressLabel').textContent = labels[stage];
        if (stage === 'checking') byId('academicImportProgress').scrollIntoView({ block: 'nearest' });
        if (stage === 'saving') bar.removeAttribute('value');
        else bar.value = stage === 'complete' ? 3 : ['refreshing', 'refresh_warning'].includes(stage) ? 2 : 0;
        byId('academicImportProgressDetail').textContent = stage === 'saving'
            ? `${counts.students} enrollments, ${counts.assessments} assessments, ${counts.payments} historical payments. Saving in one transaction; please keep this window open.`
            : stage === 'refreshing' ? 'Records are saved. Loading the updated student directory and fee balances.'
            : stage === 'refresh_warning' ? 'Your records are saved. Reload the app to refresh the displayed data.'
            : stage === 'complete' ? 'Records are saved and the app is up to date.' : '';
    }
    function freezeImportForm() {
        const controls = [...document.querySelectorAll('#academicImportModal input, #academicImportModal select, #academicImportModal button')];
        const states = controls.map(control => control.disabled);
        controls.forEach(control => { control.disabled = true; });
        const button = byId('academicImportConfirm');
        button.textContent = 'Importing…'; button.setAttribute('aria-busy', 'true');
        return () => {
            controls.forEach((control, index) => { control.disabled = states[index]; });
            button.textContent = 'Confirm & Import'; button.removeAttribute('aria-busy');
        };
    }
    let tagValid = true;
    window.updateAcademicImportTag = function () {
        try {
            byId('academicImportTagLabel').textContent = AcademicImport.importTag(byId('academicImportTagPrefix').value, byId('academicImportTagDate').value);
            tagValid = true;
        } catch (e) { byId('academicImportTagLabel').textContent = e.message; tagValid = false; }
        if (draft) revalidate(); else updateImportReadiness();
    };
    function selectedData() {
        const data = JSON.parse(JSON.stringify(draft));
        const selected = new Set([...document.querySelectorAll('[data-academic-payment]:checked')].map(cb => Number(cb.dataset.academicPayment)));
        data.Payments = data.Payments.filter((r, i) => selected.has(i));
        return data;
    }
    function revalidate() {
        validationPassed = false;
        updateImportReadiness();
        if (!draft) return;
        const result = AcademicImport.validate(selectedData());
        const existing = window.academicImportBridge.existing();
        for (const r of result.data?.Students || []) {
            const student = existing.students.find(s => s.admissionNumber === r.student_code);
            if (student && student.name.trim().toLowerCase().replace(/\s+/g, ' ') !== r.student_name.toLowerCase().replace(/\s+/g, ' ')) result.errors.push(`Student code ${r.student_code} already belongs to ${student.name}.`);
        }
        const seen = new Set();
        for (const r of result.data?.Payments || []) {
            if (!r.receipt_number) continue;
            const k = `${r.academic_year}|${r.fee_head.toLowerCase()}|${r.receipt_number.toLowerCase()}`;
            if (seen.has(k) || existing.payments.some(p => p.payment_key !== r.payment_key && p.academic_year === r.academic_year && (p.fee_type || '').toLowerCase() === r.fee_head.toLowerCase() && (p.receipt_number || '').trim().toLowerCase() === r.receipt_number.toLowerCase() && !['void', 'reversed'].includes(p.status))) result.errors.push(`Receipt ${r.receipt_number} (${r.fee_head}, ${r.academic_year}) repeats. Deselect the duplicate collection or resolve its source.`);
            seen.add(k);
        }
        byId('academicImportChecks').innerHTML = `<p>${result.errors.length} blocking errors; ${result.warnings.length} warnings.</p><ul>${result.errors.concat(result.warnings).slice(0, 80).map(s => `<li>${esc(s)}</li>`).join('')}</ul>`;
        byId('academicImportTotals').innerHTML = `<table class="bulk-table"><thead><tr><th>Year / fee head</th><th>Agreed fees</th><th>Selected historical payments</th><th>Balance (before existing payments)</th></tr></thead><tbody>${Object.entries(result.totals || {}).map(([k, v]) => `<tr><td>${esc(k)}</td><td>₹${v.assessed.toFixed(2)}</td><td>₹${v.paid.toFixed(2)}</td><td>₹${(v.assessed - v.paid).toFixed(2)}</td></tr>`).join('')}</tbody></table>`;
        validationPassed = Boolean(result.data && result.errors.length === 0);
        updateImportReadiness();
        return result;
    }
    function renderPreview() {
        byId('academicImportPreview').hidden = false;
        const years = [...new Set(draft.Students.map(r => r.academic_year))].sort();
        byId('academicImportSummary').textContent = `${filename}: ${draft.Students.length} enrollments, ${draft.Fee_Assessments.length} assessments, ${draft.Payments.length} historical collections. Academic years: ${years.join(', ')}.`;
        const receiptCounts = new Map();
        for (const r of draft.Payments) if (r.receipt_number) {
            const k = `${r.academic_year}|${r.fee_head.toLowerCase()}|${r.receipt_number}`;
            receiptCounts.set(k, (receiptCounts.get(k) || 0) + 1);
        }
        byId('academicImportRows').innerHTML = Object.entries(AcademicImport.columns).map(([sheet, fields]) => `<details ${sheet === 'Students' ? 'open' : ''}><summary>${esc(sheet)} (${draft[sheet].length})</summary><div style="overflow:auto; max-height:340px"><table class="bulk-table"><thead><tr>${sheet === 'Payments' ? '<th>Include</th>' : ''}${fields.map(f => `<th>${esc(f)}</th>`).join('')}</tr></thead><tbody>${draft[sheet].map((r, i) => `<tr>${sheet === 'Payments' ? `<td><input type="checkbox" aria-label="Include payment ${i + 1}" data-academic-payment="${i}" ${receiptCounts.get(`${r.academic_year}|${r.fee_head.toLowerCase()}|${r.receipt_number}`) > 1 ? '' : 'checked'}></td>` : ''}${fields.map(f => `<td>${sheet === 'Students' && f === 'student_code' ? `<input aria-label="Student code for ${esc(r.student_name)}" data-academic-code="${i}" value="${esc(r[f])}" style="width:200px">` : esc(r[f])}</td>`).join('')}</tr>`).join('')}</tbody></table></div></details>`).join('');
        byId('academicImportRows').onchange = event => {
            const index = event.target.dataset.academicCode;
            if (index !== undefined) {
                const row = draft.Students[Number(index)], oldCode = row.student_code, newCode = event.target.value.trim();
                for (const sheet of ['Students', 'Fee_Assessments', 'Payments']) for (const r of draft[sheet]) if (r.student_code === oldCode) r.student_code = newCode;
                document.querySelectorAll('[data-academic-code]').forEach(input => { input.value = draft.Students[Number(input.dataset.academicCode)].student_code; });
            }
            revalidate();
        };
        byId('academicImportAcknowledge').checked = false;
        revalidate();
    }
    window.openAcademicImportModal = async function () {
        if (busy) return;
        draft = null; readToken++; validationPassed = false; fileLoading = false;
        const token = ++schoolToken;
        schoolId = null; schoolChecking = true; backendReady = false; backendError = '';
        byId('academicImportSetupHelp').hidden = true;
        byId('academicImportPreview').hidden = true;
        byId('academicImportConfirm').disabled = true;
        byId('academicImportProgress').hidden = true;
        byId('academicWorkbookInput').value = '';
        byId('academicImportTagDate').value = AcademicImport.localDate();
        byId('academicImportTagPrefix').value ||= 'Import';
        updateAcademicImportTag();
        byId('academicImportModal').style.display = 'flex';
        status('Checking connected school…');
        try {
            const connectedSchool = await window.academicImportBridge.school();
            if (token !== schoolToken) return;
            schoolId = connectedSchool;
            if (schoolId) {
                status('Checking database import setup…');
                await window.academicImportBridge.checkBackend(schoolId);
                if (token !== schoolToken) return;
                backendReady = true;
            }
            const raw = JSON.parse(localStorage.getItem('school_accountant_school') || '{}');
            status(schoolId ? `Destination: ${raw.schoolName || raw.schoolCode || 'connected school'} (${schoolId}). Preview does not save records.` : 'Connect and sign in to a school before importing.');
        } catch (e) { if (token === schoolToken) showBackendError(e); }
        finally { if (token === schoolToken) { schoolChecking = false; updateImportReadiness(); } }
    };
    window.closeAcademicImportModal = function () {
        if (busy) return;
        readToken++; schoolToken++; draft = null; schoolId = null; validationPassed = false; fileLoading = false; backendReady = false;
        byId('academicImportModal').style.display = 'none';
        byId('academicWorkbookInput').value = '';
        updateImportReadiness();
    };
    window.downloadAcademicTemplate = function () {
        const link = document.createElement('a');
        link.href = 'templates/academic_year_import_template.xlsx';
        link.download = 'academic_year_import_template.xlsx';
        document.body.appendChild(link); link.click(); link.remove();
    };
    window.previewAcademicWorkbook = async function (event) {
        const file = event.target.files[0];
        if (busy) return;
        const token = ++readToken;
        draft = null; validationPassed = false; fileLoading = false;
        byId('academicImportPreview').hidden = true;
        byId('academicImportProgress').hidden = true;
        byId('academicImportConfirm').disabled = true;
        byId('academicImportAcknowledge').checked = false;
        updateImportReadiness();
        if (!file) return;
        if (file.size > 20 * 1024 * 1024) { status('Choose a file smaller than 20 MB.'); return; }
        fileLoading = true; updateImportReadiness();
        try {
            filename = file.name;
            let input;
            if (/\.json$/i.test(file.name)) input = JSON.parse(await file.text());
            else {
                input = await readAcademicXlsx(await file.arrayBuffer());
            }
            if (token !== readToken) return;
            draft = AcademicImport.normalize(input);
            renderPreview();
        } catch (e) {
            if (token === readToken) { draft = null; validationPassed = false; byId('academicImportPreview').hidden = true; status(`Cannot preview: ${e.message}`); }
        } finally { if (token === readToken) { fileLoading = false; updateImportReadiness(); } }
    };
    window.confirmAcademicWorkbook = async function () {
        if (busy) return;
        revalidate();
        if (!updateImportReadiness()) return;
        busy = true;
        const restoreForm = freezeImportForm();
        let result;
        try {
            importProgress('checking');
            await new Promise(resolve => setTimeout(resolve, 0));
            result = revalidate();
            if (result.errors.length || !tagValid) { importProgress('error'); status('Resolve the validation errors before importing.'); return; }
            const currentSchool = await window.academicImportBridge.school();
            if (!schoolId || currentSchool !== schoolId) throw new Error('School connection changed. Reopen the import preview.');
            const counts = { students: result.data.Students.length, assessments: result.data.Fee_Assessments.length, payments: result.data.Payments.length };
            importProgress('saving', counts);
            status('Importing the selected records in one transaction…');
            const response = await window.academicImportBridge.commit(schoolId, filename, result.data, byId('academicImportTagPrefix').value.trim(), byId('academicImportTagDate').value, stage => importProgress(stage, counts));
            importProgress(response.refresh_warning ? 'refresh_warning' : 'complete');
            status(`${response.already_imported ? 'This exact workbook was already imported; its original tag is retained.' : 'Import committed.'} Tag: ${response.import_tag || byId('academicImportTagLabel').textContent}. Historical payments do not post cash income. ${response.refresh_warning || ''}`);
            draft = null;
            byId('academicImportPreview').hidden = true;
            byId('academicImportConfirm').disabled = true;
        } catch (e) {
            importProgress('error');
            if (missingImportApi(e)) {
                showBackendError(e);
                status(`${backendError} This attempt did not import any records.`);
            } else status(`Import failed: ${e.message}. The server rolls back the entire batch on validation errors.`);
        } finally {
            busy = false; restoreForm();
            if (draft) revalidate(); else updateImportReadiness();
        }
    };
    window.downloadReviewedAcademicImport = function () {
        if (!draft || busy) return;
        const url = URL.createObjectURL(new Blob([JSON.stringify(selectedData(), null, 2)], { type: 'application/json' }));
        const link = document.createElement('a');
        link.href = url; link.download = 'reviewed_academic_import.json';
        document.body.appendChild(link); link.click(); link.remove();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
    };
    let batches = [], managerSchool = null, managerBusy = false, previewIds = null, previewCanDelete = false, managerToken = 0;
    const managerStatus = message => { byId('academicImportManagerStatus').textContent = message; };
    function resetDeletePreview() {
        previewIds = null; previewCanDelete = false;
        byId('academicImportDeletePreview').hidden = true;
        byId('academicImportDeleteAcknowledge').checked = false;
        byId('academicImportDeleteBtn').disabled = true;
    }
    function selectedBatches() { return [...document.querySelectorAll('[data-academic-batch]:checked')].map(cb => cb.dataset.academicBatch).sort(); }
    function setManagerBusy(value) {
        managerBusy = value;
        byId('academicImportTagFilter').disabled = value;
        byId('academicImportPreviewDeleteBtn').disabled = value;
        document.querySelectorAll('[data-academic-batch]').forEach(cb => { cb.disabled = value; });
        updateAcademicDeleteButton();
    }
    window.filterAcademicImports = function () {
        if (managerBusy) return;
        resetDeletePreview();
        const tag = byId('academicImportTagFilter').value;
        const visible = batches.filter(b => !tag || b.import_tag === tag);
        byId('academicImportBatchRows').innerHTML = visible.map(b => `<tr>
            <td>${b.cleanup_supported ? `<input type="checkbox" aria-label="Select ${esc(b.filename)}" data-academic-batch="${esc(b.id)}">` : '<span title="Ownership was not recorded before migration 13">Legacy</span>'}</td>
            <td><b>${esc(b.import_tag)}</b></td><td>${esc(b.filename)}</td><td>${esc(new Date(b.created_at).toLocaleString())}</td>
            <td>${esc(b.new_students)}</td><td>${esc(b.enrollments)}</td><td>${esc(b.assessments)}</td><td>${esc(b.payments)}</td></tr>`).join('') || '<tr><td colspan="8">No imports with this tag.</td></tr>';
        byId('academicImportBatchRows').onchange = resetDeletePreview;
        managerStatus(`${visible.length} imports shown. Legacy imports require manual reconciliation because their record ownership was not recorded.`);
    };
    window.openAcademicImportManager = async function () {
        if (busy || managerBusy) return;
        const token = ++managerToken;
        resetDeletePreview();
        byId('academicImportManagerModal').style.display = 'flex';
        byId('academicImportBatchRows').innerHTML = '';
        managerStatus('Loading tagged imports…'); setManagerBusy(true);
        try {
            managerSchool = await window.academicImportBridge.school();
            if (!managerSchool) throw new Error('Connect to a school first.');
            batches = await window.academicImportBridge.listImports(managerSchool);
            if (token !== managerToken) return;
            const previous = byId('academicImportTagFilter').value;
            const tags = [...new Set(batches.map(b => b.import_tag))].sort();
            byId('academicImportTagFilter').innerHTML = '<option value="">All tags</option>' + tags.map(tag => `<option value="${esc(tag)}">${esc(tag)}</option>`).join('');
            if (tags.includes(previous)) byId('academicImportTagFilter').value = previous;
            setManagerBusy(false); filterAcademicImports();
        } catch (e) { managerStatus(`Cannot load imports: ${e.message}. Ensure migration 13 is installed.`); }
        finally { setManagerBusy(false); }
    };
    window.closeAcademicImportManager = function () {
        if (managerBusy) return;
        managerToken++; resetDeletePreview();
        byId('academicImportManagerModal').style.display = 'none';
    };
    window.selectAllAcademicImports = function (checked) {
        if (managerBusy) return;
        document.querySelectorAll('[data-academic-batch]').forEach(cb => { cb.checked = checked; }); resetDeletePreview();
    };
    window.updateAcademicDeleteButton = function () {
        byId('academicImportDeleteBtn').disabled = managerBusy || !previewCanDelete || !previewIds || !byId('academicImportDeleteAcknowledge').checked;
    };
    window.previewAcademicImportDeletion = async function () {
        if (managerBusy) return;
        const ids = selectedBatches(); resetDeletePreview();
        if (!ids.length) { managerStatus('Select at least one import.'); return; }
        setManagerBusy(true);
        try {
            if (await window.academicImportBridge.school() !== managerSchool) throw new Error('School changed. Refresh the import list.');
            const result = await window.academicImportBridge.cleanup(managerSchool, ids, true);
            byId('academicImportDeletePreview').hidden = false;
            const labels = { batches: 'Imports', enrollments: 'Enrollments', section_enrollments: 'Section enrollments', assessments: 'Source assessments', historical_payments: 'Historical payments', new_students: 'Import-created students', student_updates: 'Student updates to restore', new_fee_assignments: 'Import-created fee assignments', new_categories: 'Import-created categories' };
            byId('academicImportDeleteDetails').innerHTML = `<ul>${Object.entries(result.counts || {}).map(([k, v]) => `<li>${esc(labels[k] || k)}: <b>${esc(v)}</b></li>`).join('')}</ul>` + (result.blockers?.length ? `<p>Deletion is blocked:</p><ul>${result.blockers.map(b => `<li>${esc(b)}</li>`).join('')}</ul>` : '<p>Existing reused records and the import audit are kept.</p>');
            previewIds = ids; previewCanDelete = result.can_delete;
            managerStatus(result.can_delete ? 'Review the counts, then confirm deletion below.' : 'The selected imports cannot be deleted until the listed issues are resolved.');
        } catch (e) { managerStatus(`Cannot preview deletion: ${e.message}`); }
        finally { setManagerBusy(false); }
    };
    window.deleteSelectedAcademicImports = async function () {
        if (managerBusy || !previewCanDelete || !previewIds || !byId('academicImportDeleteAcknowledge').checked) return;
        if (JSON.stringify(selectedBatches()) !== JSON.stringify(previewIds)) { resetDeletePreview(); return; }
        const ids = previewIds.slice(); setManagerBusy(true);
        try {
            if (await window.academicImportBridge.school() !== managerSchool) throw new Error('School changed. Refresh the import list.');
            const result = await window.academicImportBridge.cleanup(managerSchool, ids, false);
            resetDeletePreview();
            batches = batches.filter(b => !ids.includes(b.id));
            setManagerBusy(false); filterAcademicImports();
            managerStatus(`Deleted ${ids.length} selected imports. Their audit records are retained. ${result.refresh_warning || ''}`);
        } catch (e) { resetDeletePreview(); managerStatus(`Deletion failed: ${e.message}. No partial cleanup is committed.`); }
        finally { setManagerBusy(false); }
    };
    document.addEventListener('DOMContentLoaded', () => {
        byId('academicImportAcknowledge').onchange = revalidate;
        updateImportReadiness();
    });
    window.addEventListener('online', updateImportReadiness);
    window.addEventListener('offline', updateImportReadiness);
    window.addEventListener('academic-import-state-change', updateImportReadiness);
})();
