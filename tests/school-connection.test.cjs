const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
function harness(fetchImpl) {
    const storage = new Map();
    const context = { window: {}, URL, atob, AbortController, setTimeout, clearTimeout, fetch: fetchImpl,
        localStorage: { getItem: k => storage.get(k), setItem: (k,v) => storage.set(k,v), removeItem: k => storage.delete(k) } };
    vm.runInNewContext(fs.readFileSync(require('node:path').join(__dirname, '../school-connection.js'), 'utf8'), context);
    return { api: context.window.SchoolConnection, storage };
}
const key = 'sb_publishable_test_public_key';
const jwt = role => `eyJhbGciOiJIUzI1NiJ9.${Buffer.from(JSON.stringify({role})).toString('base64url')}.signature`;
test('normalizes every URL/key alias and removes API suffixes', () => {
    const {api} = harness();
    for (const urlField of ['url','projectUrl','supabaseUrl','project_url']) {
        for (const keyField of ['anonKey','apiKey','supabaseAnonKey','anon_key']) {
            const result = api.normalize({[urlField]: ' https://project.supabase.co/rest/v1/ ', [keyField]: ` ${key} `}, ' School ');
            assert.equal(result.url, 'https://project.supabase.co');
            assert.equal(result.anonKey, key);
            assert.equal(result.schoolName, 'School');
        }
    }
    assert.equal(api.normalize({url:'https://project.supabase.co/auth/v1',anonKey:jwt('anon')}).schoolName,'School Connection');
});
test('rejects unsafe URLs and privileged or unknown keys', () => {
    const {api} = harness();
    for (const url of ['http://localhost:54321','http://example.com','https://user:pass@example.com','https://example.com?','https://example.com#','https://example.com/path']) {
        assert.throws(() => api.normalize({url,anonKey:key}));
    }
    for (const anonKey of ['sb_secret_secret',jwt('service_role'),jwt('authenticated'),'invalid']) {
        assert.throws(() => api.normalize({url:'https://example.com',anonKey}));
    }
});
test('POSTs explicit PIN, caches only normalized public settings, and restores without fetching', async () => {
    let calls = 0;
    const {api,storage} = harness(async (url, options) => {
        calls++;
        assert.equal(url,'https://expressjs-api-intranet-nameserver.onrender.com/api/config/get');
        assert.equal(options.method,'POST');
        assert.deepEqual(JSON.parse(options.body),{uuid:'',pin:'teacher-pin'});
        return {ok:true,json:async()=>({success:true,name:'School',config:{url:'https://example.com',anonKey:key}})};
    });
    const connection = await api.retrieve(' teacher-pin ');
    api.save(connection);
    assert.equal(api.restore().url,'https://example.com');
    assert.equal(calls,1);
    assert.ok(![...storage.values()].join('').includes('teacher-pin'));
    api.clear();
    assert.equal(api.restore(),null);
});
test('failed responses do not replace a working cache or expose PINs', async () => {
    for (const response of [{ok:false}, {ok:true,json:async()=>{throw new Error('secret-pin');}}, {ok:true,json:async()=>({success:false})}, {ok:true,json:async()=>({success:true,config:{}})}]) {
        const {api} = harness(async()=>response);
        api.save(api.normalize({url:'https://example.com',anonKey:key}));
        await assert.rejects(api.retrieve('secret-pin'), error => !error.message.includes('secret-pin'));
        assert.equal(api.restore().url,'https://example.com');
    }
});
test('empty PIN never sends a request; malformed cache is ignored', async () => {
    const {api,storage} = harness(()=>{throw new Error('Must not fetch');});
    await assert.rejects(api.retrieve(' '));
    storage.set('school_accountant_connection_v2','bad json');
    assert.equal(api.restore(),null);
});
test('timeout aborts request and reports a safe error', async () => {
    const context = {window:{}, URL, atob, AbortController,
        setTimeout: callback => { queueMicrotask(callback); return 1; }, clearTimeout() {},
        fetch: (_url, options) => new Promise((_resolve,reject) => options.signal.addEventListener('abort',()=>reject(new Error('aborted'))))};
    vm.runInNewContext(fs.readFileSync(require('node:path').join(__dirname,'../school-connection.js'),'utf8'), context);
    await assert.rejects(context.window.SchoolConnection.retrieve('private-pin'), /timed out/);
});
test('failed PIN does not replace active connection or invoke apply', async () => {
    const source = fs.readFileSync(require('node:path').join(__dirname,'../app.js'),'utf8');
    const start = source.indexOf('        async function verifyAndConnectSchool(');
    const end = source.indexOf('        window.handleSchoolCodeSubmit',start);
    const original = {id:'working'};
    const elements = Object.fromEntries(['school-code-error','school-code-submit-btn','school-code-input'].map(id=>[id,{style:{},value:'private-pin'}]));
    const context = {window:{SchoolConnection:{retrieve:async()=>{throw new Error('private-pin');}},supabaseClient:original},
        document:{getElementById:id=>elements[id]}, applySchoolConnection:()=>assert.fail('must not replace connection')};
    vm.createContext(context); vm.runInContext(source.slice(start,end),context);
    assert.equal(await context.verifyAndConnectSchool('private-pin'),false);
    assert.equal(context.window.supabaseClient,original);
    assert.equal(elements['school-code-input'].value,'');
    assert.ok(!elements['school-code-error'].textContent.includes('private-pin'));
});
