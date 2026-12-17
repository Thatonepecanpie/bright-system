const { chromium } = require('playwright');
const { execFileSync } = require('child_process');
const q = (action, args) => {
  const sql = `select public.board_owner('owner_local_test_token_0000000000', $a$${action}$a$, $j$${JSON.stringify(args || {})}$j$::jsonb, 'ui-test')`;
  return execFileSync('psql', ['-h', '/tmp', '-p', '54329', '-U', 'postgres', '-d', 'board_test', '-Atqc', sql]).toString();
};
(async () => {
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: 430, height: 1800 } });
  const errors = [];
  p.on('pageerror', (e) => errors.push(e.message));
  await p.route(/qwnkqpaloygtgvvwtalu\.supabase\.co/, async (route) => {
    if (!route.request().url().includes('/board/owner/')) return route.abort();
    const action = route.request().url().split('/owner/')[1].split('?')[0];
    let body = {}; try { body = JSON.parse(route.request().postData() || '{}'); } catch {}
    try { route.fulfill({ status: 200, contentType: 'application/json', body: q(action, body) }); }
    catch (e) { route.fulfill({ status: 400, contentType: 'application/json', body: JSON.stringify({ error: String(e.stderr || e.message).slice(0, 300) }) }); }
  });
  await p.goto('http://localhost:8765/index.html');
  await p.evaluate(() => localStorage.setItem('board_owner_token', 'owner_local_test_token_0000000000'));
  await p.reload();
  await p.waitForTimeout(2500);
  await p.screenshot({ path: process.argv[2] + '/home.png', fullPage: true });
  console.log(await p.evaluate(() => [...document.querySelectorAll('.home h2')].map((h) => h.textContent.trim().replace(/\s+/g, ' ')).join(' | ')));
  console.log(await p.evaluate(() => (document.querySelector('.h-deck .h-card .h-facts') || {}).innerText));
  console.log(await p.evaluate(() => (document.querySelector('.h-progs') || {}).innerText));
  // Answer the blocker from Home
  await p.click('[data-home-blocker]');
  await p.fill('#h-res', 'Enter 52,000 to 58,000.');
  await p.click('#dialog-body .btn.primary');
  await p.waitForTimeout(2000);
  console.log('after answer, decision cards:', await p.evaluate(() => document.querySelectorAll('.h-deck .h-card').length), '| flash:', await p.evaluate(() => (document.querySelector('.flash, #flash') || {}).innerText));
  await p.setViewportSize({ width: 1200, height: 1400 }); await p.evaluate(() => localStorage.setItem('board_view', 'settings')); await p.reload(); await p.waitForTimeout(2500);
  await p.click('#load-metrics'); await p.waitForTimeout(1500);
  await p.locator('#metrics-box').screenshot({ path: process.argv[2] + '/metrics.png' });
  console.log('caps panel rows:', await p.evaluate(() => document.querySelectorAll('.panel table tr').length));
  console.log('errors:', errors.join(' / ') || 'none');
  await b.close();
})();
