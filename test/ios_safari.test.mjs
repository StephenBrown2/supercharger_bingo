// Mobile Safari in the iOS Simulator, driven by safaridriver over W3C WebDriver.
// Needs macOS with Xcode, `safaridriver -p 4444` running and the web release served
// (CI: wrangler dev). Run with `node --test test/ios_safari.test.mjs`.
import assert from 'node:assert/strict';
import { writeFile } from 'node:fs/promises';
import { test } from 'node:test';

const baseURL = process.env.BINGO_BASE_URL ?? 'http://localhost:8787';
const driverURL = process.env.SAFARIDRIVER_URL ?? 'http://localhost:4444';

async function wd(method, path, body) {
  const response = await fetch(driverURL + path, {
    method,
    headers: { 'content-type': 'application/json' },
    body: body && JSON.stringify(body),
  });
  const json = await response.json();
  if (!response.ok) throw new Error(`${method} ${path}: ${JSON.stringify(json.value)}`);
  return json.value;
}

// Finds a Flutter semantics node by role and exact name (or regex), clicking it if asked.
const findScript = `
  const [role, name, isRegex, click] = arguments;
  const re = isRegex ? new RegExp(name) : null;
  const match = s => s != null && (re ? re.test(s) : s.trim() === name);
  const nodes = document.querySelectorAll(role ? '[role="' + role + '"]' : 'flt-semantics, flt-semantics *');
  for (const el of nodes) {
    if (match(el.getAttribute('aria-label')) || match(el.textContent)) {
      if (click) el.click();
      return true;
    }
  }
  return false;`;

test('first launch, setup, map and reload in iOS Safari', async () => {
  const { sessionId } = await wd('POST', '/session', {
    capabilities: { alwaysMatch: {
      browserName: 'safari', platformName: 'iOS',
      'safari:useSimulator': true,
      ...(process.env.SIMULATOR_UDID
        ? { 'safari:deviceUDID': process.env.SIMULATOR_UDID }
        : { 'safari:deviceType': 'iPhone' }),
    } },
  });
  const s = `/session/${sessionId}`;
  const run = (script, args = []) => wd('POST', `${s}/execute/sync`, { script, args });
  const waitFor = async (what, args, click = false) => {
    const deadline = Date.now() + 30000;
    while (Date.now() < deadline) {
      if (await run(findScript, [...args, click])) return;
      await new Promise(resolve => setTimeout(resolve, 250));
    }
    throw new Error(`timed out waiting for ${what}`);
  };
  const button = (name, click = true) => waitFor(`button ${name}`, ['button', name, false], click);
  const text = name => waitFor(`text ${name}`, [null, name, false]);
  // Mobile Flutter enables semantics only for a click inside its off-screen
  // placeholder's bounds; el.click() reports (0, 0), so pass its centre.
  const enableSemantics = async () => {
    const deadline = Date.now() + 30000;
    while (!await run(`const el = document.querySelector('flt-semantics-placeholder');
      if (!el) return false; const r = el.getBoundingClientRect();
      el.dispatchEvent(new MouseEvent('click', { bubbles: true,
        clientX: r.x + r.width / 2, clientY: r.y + r.height / 2 }));
      return true;`)) {
      if (Date.now() > deadline) throw new Error('Flutter did not start');
      await new Promise(resolve => setTimeout(resolve, 250));
    }
  };
  const trackErrors = () => run(`window.bingoErrors = [];
    addEventListener('error', e => bingoErrors.push(String(e.message)));
    addEventListener('unhandledrejection', e => bingoErrors.push(String(e.reason)));`);

  try {
    await wd('POST', `${s}/url`, { url: baseURL });
    await enableSemantics();
    await trackErrors();
    await button('Continue locally');
    await text('1 of 10');
    await button('Next');
    await button('Allow location', false);
    for (let n = 3; n <= 10; n++) {
      await button('Next');
      await text(`${n} of 10`);
      await new Promise(resolve => setTimeout(resolve, 450));
    }
    await button('Done');
    await text('Settings');
    assert.deepEqual(await run('return window.bingoErrors'), []);

    // Saved settings must survive a reload and skip setup.
    await wd('POST', `${s}/refresh`, {});
    await enableSemantics();
    await trackErrors();
    await waitFor('charger type filter', ['button', 'Charger type', true]);
    await new Promise(resolve => setTimeout(resolve, 2000));
    assert.deepEqual(await run('return window.bingoErrors'), []);
    console.log(await run('return navigator.userAgent'));
  } catch (error) {
    const png = await wd('GET', `${s}/screenshot`).catch(() => null);
    if (png) await writeFile('build/ios-safari-failure.png', Buffer.from(png, 'base64'));
    throw error;
  } finally {
    await wd('DELETE', s).catch(() => {});
  }
});
