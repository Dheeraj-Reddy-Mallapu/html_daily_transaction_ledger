// Student sign-in for Ledger admins: class PINs, "must reset password" and login history.
// Everything goes through student_access_admin (SSO migration 009), which checks for a Ledger admin itself.
(() => {
    const $ = id => document.getElementById(id);
    const label = row => [row.academic_year, [row.class, row.section].filter(Boolean).join(' ')].filter(Boolean).join(' / ');
    const when = value => new Date(value).toLocaleString();
    const local = date => new Date(date - date.getTimezoneOffset() * 60000).toISOString().slice(0, 16);
    let db, sections = [], students = [], selected = new Set(), oldest = null;

    async function call(action, p = {}) {
        const { data, error } = await db.rpc('student_access_admin', { p_action: action, p });
        if (error) throw error.code === 'PGRST202' ? new Error('Student sign-in is not set up for this school yet. Run SSO migrations 008 and 009.') : error;
        return data;
    }
    const say = text => { $('studentAccessStatus').textContent = text; };
    // Runs one action with its button disabled, and shows any error in the dialog.
    async function run(button, work) {
        if (button) button.disabled = true;
        say('');
        try { await work(); } catch (error) { say(error.message); } finally { if (button) button.disabled = false; }
    }
    function row(cells) {
        const tr = document.createElement('tr');
        for (const cell of cells) {
            const td = document.createElement('td');
            td.append(cell);
            tr.append(td);
        }
        return tr;
    }
    function button(text, handler) {
        const b = Object.assign(document.createElement('button'), { type: 'button', className: 'btn btn-outline btn-xs', textContent: text });
        b.onclick = () => run(b, handler);
        return b;
    }

    async function loadPins() {
        const pins = await call('pins');
        $('studentAccessPins').replaceChildren(...pins.map(pin => row([label(pin), when(pin.created_at), when(pin.expires_at),
            { active: 'Working', expired: 'Expired', revoked: 'Revoked or replaced' }[pin.status],
            pin.status === 'active' ? button('Revoke', async () => {
                if (!confirm(`Revoke the class PIN for ${label(pin)}? Students who signed in with it will be signed out.`)) return;
                const { signed_out } = await call('revoke_pin', { id: pin.id });
                $('studentAccessNewPin').hidden = true;
                await loadPins();
                say(`Class PIN for ${label(pin)} revoked. Sessions ended: ${signed_out}.`);
            }) : ''])));
    }
    function showStudents() {
        const words = $('studentAccessSearch').value.trim().toLowerCase();
        const shown = students.filter(s => [s.name, s.admission_number, s.class, s.section].join(' ').toLowerCase().includes(words));
        $('studentAccessAll').checked = false;
        $('studentAccessAll').onchange = event => { for (const s of shown) selected[event.target.checked ? 'add' : 'delete'](s.id); draw(); };
        function draw() {
            $('studentAccessStudents').replaceChildren(...shown.map(s => {
                const box = Object.assign(document.createElement('input'), { type: 'checkbox', checked: selected.has(s.id) });
                box.setAttribute('aria-label', `Select ${s.name}`);
                box.onchange = () => selected[box.checked ? 'add' : 'delete'](s.id);
                return row([box, s.admission_number, s.name, [s.class, s.section].filter(Boolean).join(' '),
                    s.must_reset ? (s.has_password ? 'Must reset' : 'Not set yet') : 'Set']);
            }));
        }
        draw();
    }
    async function loadStudents() {
        students = await call('students');
        selected = new Set();
        showStudents();
    }
    async function loadHistory(more = false) {
        const rows = await call('history', { admission: $('studentAccessHistoryForm').elements.admission.value, ...(more && oldest ? { before: oldest } : {}) });
        const lines = rows.map(e => row([when(e.at), e.admission_number, e.name, e.event === 'password_change' ? 'Password changed' : 'Signed in',
            e.method === 'password' ? 'Own password' : 'Class PIN', [e.class, e.section].filter(Boolean).join(' ')]));
        if (more) $('studentAccessHistory').append(...lines); else $('studentAccessHistory').replaceChildren(...lines);
        oldest = rows.length ? rows[rows.length - 1].id : oldest;
        $('studentAccessMore').hidden = rows.length < 100;
    }

    $('studentAccessOpen').onclick = async () => {
        db = window.supabaseClient;
        if (!db) return;
        const expires = $('studentAccessPinForm').elements.expires, tonight = new Date();
        tonight.setHours(23, 59, 0, 0);
        expires.value = local(tonight);
        expires.min = local(new Date());
        expires.max = local(new Date(Date.now() + 30 * 86400000));
        $('studentAccessNewPin').hidden = true;
        $('studentAccessDialog').showModal();
        say('Loading…');
        await run(null, async () => {
            sections = await call('sections');
            $('studentAccessPinForm').elements.section.replaceChildren(...sections.map((s, i) => new Option(label(s), i)));
            await Promise.all([loadPins(), loadStudents(), loadHistory()]);
            say(sections.length ? '' : 'Add a class and section to your students first.');
        });
    };
    $('studentAccessPinForm').onsubmit = event => {
        event.preventDefault();
        const form = event.target, section = sections[form.elements.section.value];
        if (!section) return;
        run(form.querySelector('button[type="submit"]'), async () => {
            const made = await call('create_pin', { ...section, expires_at: new Date(form.elements.expires.value).toISOString() });
            const pin = Object.assign(document.createElement('strong'), { textContent: made.pin });
            pin.style.cssText = 'font-size:24px; letter-spacing:4px;';
            $('studentAccessNewPin').replaceChildren(`Class PIN for ${label(section)}: `, pin, ` Works until ${when(made.expires_at)}. Write it down now: it is not shown again.`);
            $('studentAccessNewPin').hidden = false;
            await loadPins();
            say('Class PIN created.');
        });
    };
    $('studentAccessSearch').oninput = showStudents;
    $('studentAccessFlag').onclick = event => {
        if (!selected.size) { say('Select at least one student.'); return; }
        if (!confirm(`Make ${selected.size} student(s) set a new password? They will be signed out.`)) return;
        run(event.target, async () => {
            const { flagged } = await call('flag', { student_ids: [...selected] });
            await loadStudents();
            say(`${flagged} student(s) must now set a new password with a class PIN.`);
        });
    };
    $('studentAccessHistoryForm').onsubmit = event => { event.preventDefault(); run(event.target.querySelector('button'), () => loadHistory()); };
    $('studentAccessMore').onclick = event => run(event.target, () => loadHistory(true));
    $('studentAccessClose').onclick = () => $('studentAccessDialog').close();
    // The PIN must not stay on screen or in the page after the dialog closes.
    $('studentAccessDialog').addEventListener('close', () => { $('studentAccessNewPin').replaceChildren(); $('studentAccessNewPin').hidden = true; });
})();
