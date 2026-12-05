// Run the harness with "serve" first, then: node web.js
const { chromium } = require('playwright');
(async () => {
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: 390, height: 800 } });
  const errors = [];
  p.on('pageerror', e => errors.push(e.message));
  await p.goto('http://127.0.0.1:18080/');
  await p.click('#start');
  await p.waitForFunction(() => /Done|Failed/.test(document.getElementById('phase').textContent), null, { timeout: 60000 });
  for (const id of ['phase', 'down', 'up', 'idle', 'loaded', 'loss', 'bloat'])
    console.log(id, '=', await p.textContent('#' + id));
  console.log('errors:', errors);
  await p.screenshot({ path: process.argv[2] || 'web.png' });
  await b.close();
})();
