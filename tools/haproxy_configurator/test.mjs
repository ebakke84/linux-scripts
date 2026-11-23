// Headless browser test of haproxy_configurator.html
// Usage: node test.mjs <page.html> [playwright module path] [chrome path]
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
const [,, pageArg, pwPath = 'playwright', chromePath] = process.argv;
if (!pageArg) { console.error('usage: node test.mjs <page.html> [playwright module] [chrome binary]'); process.exit(2); }
const { chromium } = await import(pwPath);

const PAGE = 'file://' + path.resolve(pageArg);
const OUT = fs.mkdtempSync(path.join(os.tmpdir(), 'hapcfg-'));
console.log('generated configs ->', OUT);
fs.mkdirSync(OUT, { recursive: true });

let pass = 0, fail = 0;
const ok = (cond, msg, extra) => {
  if (cond) { pass++; console.log('  PASS', msg); }
  else { fail++; console.log('  FAIL', msg, extra !== undefined ? JSON.stringify(extra, null, 1).slice(0, 1500) : ''); }
};

const browser = await chromium.launch(chromePath ? { executablePath: chromePath, args: ['--no-sandbox'] } : {});
const page = await browser.newPage({ acceptDownloads: true });
const consoleErrors = [];
page.on('pageerror', e => consoleErrors.push(String(e)));
page.on('console', m => { if (m.type() === 'error' && !/Failed to load resource|ERR_/.test(m.text())) consoleErrors.push(m.text()); });
const externalRequests = [];
await page.route(/^https?:\/\//, r => { externalRequests.push(r.request().url()); r.abort(); });
await page.goto(PAGE, { waitUntil: 'domcontentloaded' });
await page.waitForFunction(() => document.getElementById('configPreview').textContent.length > 100);

const res = () => page.evaluate(() => ({ errors: lastResult.errors.map(stripHtml), warnings: lastResult.warnings.map(stripHtml), cfg: document.getElementById('configPreview').textContent }));
const has = (list, re) => list.some(x => re.test(x));

console.log('\n[1] Presets x environments must validate clean and be written for lint');
for (const env of ['prod', 'test']) {
  for (const p of ['ms-rds', 'web-ssl', 'tcp-db', 'simple-http']) {
    await page.evaluate(([env, p]) => { resetConfig(); setEnv(env); loadPreset(p); }, [env, p]);
    let r = await res();
    if (env === 'prod' && p !== 'simple-http') ok(has(r.errors, /placeholder/), `${p}/${env}: placeholder stats password is an error before fix`);
    if (env === 'test' && p !== 'simple-http') ok(!has(r.errors, /placeholder/) && has(r.warnings, /placeholder/), `${p}/${env}: placeholder password only a warning in test`);
    await page.evaluate(() => generateStatsPassword());
    r = await res();
    ok(r.errors.length === 0, `${p}/${env}: no validation errors`, r.errors);
    ok(!/VALIDATION ERROR/.test(r.cfg), `${p}/${env}: no error banner in cfg`);
    fs.writeFileSync(`${OUT}/${p}_${env}.cfg`, r.cfg + '\n');
    if (r.warnings.length) console.log('     warnings:', r.warnings);
  }
}

console.log('\n[2] Fix 1: use-server lives in the backend');
await page.evaluate(() => { setEnv('prod'); loadPreset('ms-rds'); generateStatsPassword(); });
let r = await res();
const feBlock = r.cfg.split('frontend fe_rds_gateway')[1].split('\nbackend')[0];
const beBlock = r.cfg.split('\nbackend be_rds_nodes')[1];
ok(!/use-server/.test(feBlock), 'no use-server in frontend');
ok(/acl steer_1 src 198\.51\.100\.45\n\s+use-server rds01 if steer_1/.test(beBlock), 'use-server rds01 in backend');
ok(/acl steer_2 src 203\.0\.113\.0\/24\n\s+use-server rds02 if steer_2/.test(beBlock), 'use-server rds02 in backend');

console.log('\n[3] Fix 2: passthrough uses check-ssl, re-encrypt is caught');
ok(/server rds01 10\.0\.10\.11:443 check check-ssl verify none/.test(r.cfg), 'RDS servers: check check-ssl verify none');
ok(!/server rds0\d .* ssl verify none/.test(r.cfg.replace(/check-ssl verify none/g, '')), 'RDS servers: no data-path ssl');
await page.evaluate(() => { state.backends[0].servers[0].tls = 'ssl'; updateConfig(); });
r = await res();
ok(has(r.errors, /second TLS layer/), 'passthrough + re-encrypt => error', r.errors);
await page.evaluate(() => { state.frontends[0].sslCrt = '/etc/haproxy/certs/rdg.pem'; state.backends[0].servers.forEach(s => s.tls = 'ssl'); updateConfig(); });
r = await res();
ok(!has(r.errors, /second TLS layer/), 'TLS offload + re-encrypt => no double-TLS error');
ok(has(r.errors, /verify none/), 'prod: ssl verify none is an error');
await page.evaluate(() => { setEnv('test'); });
r = await res();
ok(!has(r.errors, /verify none/) && has(r.warnings, /verify none/), 'test: ssl verify none only a warning');
await page.evaluate(() => { setEnv('prod'); state.backends[0].servers.forEach(s => s.tls = 'check-ssl'); updateConfig(); });
r = await res();
ok(has(r.errors, /terminates TLS, so server/), 'TLS offload + check-ssl => error');
await page.evaluate(() => { state.backends[0].servers.forEach(s => s.tls = 'ssl-verify'); updateConfig(); });
r = await res();
ok(has(r.errors, /needs an absolute CA file/), 'ssl-verify without CA => error');
await page.evaluate(() => { state.backends[0].caFile = '/etc/ssl/certs/corp-ca.pem'; updateConfig(); });
r = await res();
ok(r.errors.length === 0 && /ssl verify required ca-file \/etc\/ssl\/certs\/corp-ca\.pem/.test(r.cfg), 'ssl-verify with CA => clean + correct line', r.errors);
fs.writeFileSync(`${OUT}/rds-offload-verify_prod.cfg`, r.cfg + '\n');

console.log('\n[4] Fix 3: tcp-db preset exists');
await page.evaluate(() => { loadPreset('tcp-db'); generateStatsPassword(); });
r = await res();
ok(/frontend fe_mysql[\s\S]*bind \*:3306/.test(r.cfg) && /frontend fe_pgsql[\s\S]*bind \*:5432/.test(r.cfg), 'mysql + pgsql frontends');
ok(/option mysql-check user haproxy_check post-41/.test(r.cfg) && /option pgsql-check user haproxy_check/.test(r.cfg), 'DB health checks');
ok(/server mysql02 10\.0\.20\.12:3306 check backup on-marked-down shutdown-sessions/.test(r.cfg), 'backup + shutdown-sessions');

console.log('\n[5] Fix 4: presets and import drive the form (no DOM overwrite)');
await page.evaluate(() => loadPreset('web-ssl'));
ok(await page.$eval('[data-bind="defaults.mode"]', e => e.value) === 'http', 'web-ssl sets defaults.mode select to http');
r = await res();
ok(/defaults\n[\s\S]*?mode    http/.test(r.cfg), 'generated defaults mode http');
await page.evaluate(() => loadPreset('ms-rds'));
ok(await page.$eval('[data-bind="defaults.mode"]', e => e.value) === 'tcp', 'ms-rds sets it back to tcp');
ok(await page.$eval('#presetSelector', e => e.value) === '', 'preset selector resets so same preset can be reloaded');

// v1 export (original tool's JSON format)
const v1 = {
  global: { maxconn: '5000', statsSocket: '/var/run/haproxy.sock mode 660 level admin', user: 'haproxy', group: 'haproxy', chroot: '/var/lib/haproxy', log: '127.0.0.1 local0', sslCiphers: 'ECDHE-RSA-AES128-GCM-SHA256' },
  defaults: { mode: 'tcp', retries: '3', timeoutConnect: '10s', timeoutClient: '1d', timeoutServer: '1d', timeoutTunnel: '1h', log: 'global', tcplog: true, dontlognull: true, forwardfor: false, redispatch: true },
  frontends: [{ id: 'fe_rds', name: 'fe_rds_gateway', bindIp: '*', bindPort: '443', mode: 'tcp', defaultBackend: 'be_rds_nodes', sslCrt: '', ipSteeringRules: [{ sourceIp: '198.51.100.45', targetServer: 'rds01' }] }],
  backends: [{ id: 'be_rds', name: 'be_rds_nodes', mode: 'tcp', balance: 'source', stickTable: 'type ip size 200k expire 30m', servers: [{ name: 'rds01', ip: '10.0.10.11', port: '443', check: true, weight: '100', ssl: true }, { name: 'rds02', ip: '10.0.10.12', port: '443', check: true, ssl: true }] }],
  stats: { enabled: true, port: '8404', uri: '/haproxy?stats', auth: 'admin:StrongPassword123', refresh: '10s' }
};
fs.writeFileSync(`${OUT}/v1.json`, JSON.stringify(v1));
await page.setInputFiles('#importFile', `${OUT}/v1.json`);
await page.waitForFunction(() => state.global.maxconn === '5000');
ok(await page.$eval('[data-bind="global.maxconn"]', e => e.value) === '5000', 'import: global maxconn reaches the form');
ok(await page.$eval('[data-bind="defaults.timeoutClient"]', e => e.value) === '1d', 'import: defaults reach the form');
r = await res();
ok(/backend be_rds_nodes[\s\S]*use-server rds01 if steer_1/.test(r.cfg), 'import: v1 frontend steering migrated to backend');
ok(!/weight 100/.test(r.cfg), 'import: v1 default weight 100 dropped');
ok(has(r.errors, /second TLS layer/), 'import: original RDS preset (ssl on passthrough) flagged as error');
ok(has(r.errors, /placeholder/), 'import: StrongPassword123 flagged');
ok(has(r.warnings, /rsyslog/), 'import: 127.0.0.1 log target warned');

console.log('\n[6] Negative validation cases');
const scenario = async (label, mutate, re, where = 'errors') => {
  await page.evaluate(() => { resetConfig(); setEnv('prod'); loadPreset('ms-rds'); generateStatsPassword(); });
  await page.evaluate(mutate);
  const x = await res();
  ok(has(x[where], re), label, x[where]);
};
await scenario('mode mismatch', () => { state.backends[0].mode = 'http'; updateConfig(); }, /mode mismatch/);
await scenario('missing backend', () => { state.frontends[0].defaultBackend = 'nope'; updateConfig(); }, /does not exist/);
await scenario('no backend', () => { state.frontends[0].defaultBackend = ''; updateConfig(); }, /no default backend/);
await scenario('duplicate bind', () => { addFrontend(); const f = state.frontends[1]; f.bindPort = '443'; f.defaultBackend = 'be_rds_nodes'; updateConfig(); }, /both bind \*:443/);
await scenario('stats port clash', () => { state.stats.bindIp = '*'; state.stats.port = '443'; updateConfig(); }, /both bind \*:443/);
await scenario('overlapping wildcard', () => { addFrontend(); const f = state.frontends[1]; f.bindIp = '10.0.0.5'; f.bindPort = '443'; f.defaultBackend = 'be_rds_nodes'; updateConfig(); }, /overlap on port 443/, 'warnings');
await scenario('bad bind ip', () => { state.frontends[0].bindIp = '10.0.0.300'; updateConfig(); }, /not a valid IPv4/);
await scenario('bad port', () => { state.frontends[0].bindPort = '70000'; updateConfig(); }, /must be 1–65535/);
await scenario('bad server ip', () => { state.backends[0].servers[0].ip = '10.0.10.999'; updateConfig(); }, /not a valid IPv4 address/);
await scenario('server name with space', () => { state.backends[0].servers[0].name = 'rds 01'; updateConfig(); }, /name may only contain/);
await scenario('duplicate server', () => { state.backends[0].servers[1].name = 'rds01'; updateConfig(); }, /duplicate server name/);
await scenario('bad steering CIDR', () => { state.backends[0].ipSteeringRules[0].sourceIp = '198.51.100.0/33'; updateConfig(); }, /not a valid IP or CIDR/);
await scenario('steer to missing server', () => { state.backends[0].ipSteeringRules[0].targetServer = 'ghost'; updateConfig(); }, /does not exist in/);
await page.evaluate(() => { resetConfig(); setEnv('prod'); loadPreset('ms-rds'); generateStatsPassword(); updSrv(state.backends[0].id, 0, 'name', 'rdsA'); });
r = await res();
ok(/use-server rdsA if steer_1/.test(r.cfg) && r.errors.length === 0, 'server rename updates steering target');
await page.evaluate(() => { updBe(state.backends[0].id, 'name', 'be_rdg', true); });
r = await res();
ok(/default_backend be_rdg/.test(r.cfg) && r.errors.length === 0, 'backend rename updates frontend reference');
await scenario('bad timeout', () => { state.defaults.timeoutClient = '1 day'; updateConfig(); }, /not a valid time/);
await scenario('missing timeout', () => { state.defaults.timeoutServer = ''; updateConfig(); }, /timeout server.*missing/);
await scenario('redirect without cert', () => { state.frontends[0].mode = 'http'; state.backends[0].mode = 'http'; state.frontends[0].redirectHttp = true; updateConfig(); }, /redirect in a loop/);
await scenario('mysql check on http backend', () => { state.backends[0].mode = 'http'; state.backends[0].healthCheck = 'mysql'; state.backends[0].checkParam = 'u'; updateConfig(); }, /require mode tcp/);
await scenario('http check bad path', () => { state.backends[0].healthCheck = 'http'; state.backends[0].checkParam = 'health'; updateConfig(); }, /must start with \//);
await scenario('name collides with stats', () => { state.backends[0].name = 'stats'; state.frontends[0].defaultBackend = 'stats'; updateConfig(); }, /collides with the listen stats/);
await scenario('stats on all interfaces (prod)', () => { state.stats.bindIp = '*'; updateConfig(); }, /listens on all interfaces/);
await scenario('bad admin CIDR', () => { state.stats.adminCidr = '10.0.0.0/40'; updateConfig(); }, /admin source/);
await scenario('no servers', () => { state.backends[0].servers = []; state.backends[0].ipSteeringRules = []; updateConfig(); }, /has no servers/);
await scenario('no listener', () => { state.frontends = []; state.stats.enabled = false; updateConfig(); }, /refuse to start/);
await scenario('long client timeout on http', () => { state.frontends[0].mode = 'http'; state.backends[0].mode = 'http'; state.defaults.timeoutClient = '1d'; updateConfig(); }, /slowloris/, 'warnings');
await page.evaluate(() => { resetConfig(); loadPreset('ms-rds'); generateStatsPassword(); state.frontends[0].defaultBackend = 'nope'; updateConfig(); });
r = await res();
ok(/!!! 1 VALIDATION ERROR\(S\). DO NOT DEPLOY/.test(r.cfg), 'cfg carries DO NOT DEPLOY banner when invalid');

console.log('\n[7] Real UI interaction');
await page.evaluate(() => { setEnv('prod'); loadPreset('ms-rds'); generateStatsPassword(); });
await page.fill('[data-bind="global.maxconn"]', '20000');
r = await res();
ok(/maxconn 20000/.test(r.cfg), 'typing in maxconn updates cfg');
await page.click('#tab-btn-backends');
const nameInput = page.locator('#backendsContainer input[type=text]').first();
await nameInput.fill('be_rdgw');
await nameInput.dispatchEvent('change');
r = await res();
ok(/backend be_rdgw/.test(r.cfg) && /default_backend be_rdgw/.test(r.cfg), 'renaming backend in the UI keeps frontend link');
await page.click('#env-btn-test');
r = await res();
ok(/TEST \(simplified\)/.test(r.cfg) && /stats admin if TRUE/.test(r.cfg) && /inter 2s fall 2 rise 1/.test(r.cfg), 'Test button switches profile');
ok(!/ssl-default-bind-ciphers/.test(r.cfg), 'test profile: no pinned ciphers');
await page.click('#env-btn-prod');
r = await res();
ok(/ssl-default-bind-ciphers/.test(r.cfg) && /stats hide-version/.test(r.cfg) && !/stats admin if TRUE/.test(r.cfg), 'prod profile: hardened');

console.log('\n[8] Export -> import round trip');
const dl = page.waitForEvent('download');
await page.evaluate(() => exportJSON());
const d = await dl;
const p = `${OUT}/export.json`;
await d.saveAs(p);
const before = (await res()).cfg;
await page.evaluate(() => { resetConfig(); });
await page.setInputFiles('#importFile', p);
await page.waitForFunction(() => state.backends.length > 0);
const after = (await res()).cfg;
ok(before === after, 'round trip yields identical config');

const dl2 = page.waitForEvent('download');
await page.evaluate(() => downloadConfigFile());
const d2 = await dl2;
await d2.saveAs(`${OUT}/downloaded.cfg`);
ok(fs.readFileSync(`${OUT}/downloaded.cfg`, 'utf8').trim() === after.trim(), 'downloaded file equals preview');

console.log('\n[9] XSS / quoting in names');
await page.evaluate(() => { state.backends[0].name = 'x"><img src=x onerror=window.__xss=1>'; renderBackends(); renderFrontends(); updateConfig(); });
ok(!(await page.evaluate(() => window.__xss)), 'no script execution from names');
r = await res();
ok(has(r.errors, /may only contain letters/), 'invalid name reported');

ok(consoleErrors.length === 0, 'no JS errors in console', consoleErrors);
ok(externalRequests.length === 0, 'page makes no external network requests', externalRequests);
ok(await page.evaluate(() => getComputedStyle(document.body).backgroundColor) === 'oklch(0.129 0.042 264.695)' || await page.evaluate(() => getComputedStyle(document.body).backgroundColor) === 'rgb(2, 6, 23)', 'Tailwind styles are applied offline (body bg slate-950)', await page.evaluate(() => getComputedStyle(document.body).backgroundColor));
ok(await page.evaluate(() => document.querySelectorAll('svg.icon').length) > 20, 'inline SVG icons present');
if (process.env.SCREENSHOT) { await page.evaluate(() => { resetConfig(); loadPreset('ms-rds'); switchTab('backends'); }); await page.setViewportSize({ width: 1440, height: 1100 }); await page.screenshot({ path: process.env.SCREENSHOT }); }
await browser.close();
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
