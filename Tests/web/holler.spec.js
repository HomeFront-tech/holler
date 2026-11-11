// Dictating into real browser text boxes.
//
//   npm run live        Holler must be running. Takes over the keyboard, clipboard and front window for about a
//                       minute: opens a browser window, presses Fn by software (build/fn-press) and feeds Holler a
//                       spoken test file instead of the microphone (the testAudioFile hook).
//   HOLLER_LIVE=1 npm run live   the same, with "Type into the box as I talk" switched on for the run.
//   npm run selfcheck   No Holler, no window: the same page and checks with the text typed by Playwright itself,
//                       to prove the harness works. Safe to run any time.
const { test, expect, chromium } = require('@playwright/test');
const { execFileSync, spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const SIMULATE = process.env.HOLLER_SIMULATE === '1';
const LIVE = process.env.HOLLER_LIVE === '1'; // type-as-you-talk instead of paste-at-the-end
let liveBefore = null;
const REPO = path.resolve(__dirname, '../..');
const FN = path.join(REPO, 'build/fn-press');
const DOMAIN = 'com.github.homefront-tech.holler';
const PAGE = 'file://' + path.join(__dirname, 'fields.html');
const SAID = 'Testing Holler in the garden';
const HEARD = /testing holler in the garden/i;
const SENTINEL = 'HOLLER-CLIPBOARD-SENTINEL';
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'holler-web-'));
let clipboardBefore = '';

const sh = (cmd, args, opts = {}) => execFileSync(cmd, args, { encoding: 'utf8', ...opts });
const APP = () => chromium.executablePath().replace(/\.app\/.*$/, '.app');
const frontApp = () => sh('/bin/sh', ['-c', 'lsappinfo info -only name "$(lsappinfo front)"']);
// Holler types into whatever is in front. If that isn't the test browser (someone clicked another window), a
// software Fn press would put the test sentence into their work, so refuse to press it.
function fn(...args) {
  const name = path.basename(APP(), '.app');
  for (let attempt = 0; attempt < 3 && !frontApp().includes(name); attempt++) {
    spawnSync('open', ['-a', APP()]);
    spawnSync('sleep', ['0.7']);
  }
  if (!frontApp().includes(name)) throw new Error(`The test browser is not in front (${frontApp().trim()}); not pressing Fn`);
  return sh(FN, args);
}
const ONLY = /^testing holler in the garden\.?\n?$/i; // nothing before it, nothing stray after it
const count = (text) => (text.match(new RegExp(HEARD.source, 'gi')) || []).length;
const keysSeen = (page) => page.evaluate(() => window.keys);

test.beforeAll(() => {
  if (SIMULATE) return;
  if (spawnSync('pgrep', ['-x', 'Holler']).status !== 0) throw new Error('Holler is not running');
  if (!fs.existsSync(FN)) sh('swiftc', ['-O', path.join(REPO, 'tools/fn-press.swift'), '-o', FN]);
  if (!/can post events/.test(sh(FN, ['check']))) throw new Error('This terminal needs Accessibility permission to press Fn');
  const speech = path.join(work, 'speech.aiff');
  sh('say', ['-o', speech, SAID]);
  clipboardBefore = sh('pbpaste', []);
  sh('defaults', ['write', DOMAIN, 'testAudioFile', speech]);
  const was = spawnSync('defaults', ['read', DOMAIN, 'liveTyping'], { encoding: 'utf8' });
  liveBefore = was.status === 0 ? was.stdout.trim() === '1' : null;
  sh('defaults', ['write', DOMAIN, 'liveTyping', '-bool', LIVE ? 'true' : 'false']);
});

test.afterAll(() => {
  if (!SIMULATE) {
    spawnSync('defaults', ['delete', DOMAIN, 'testAudioFile']);
    if (liveBefore === null) spawnSync('defaults', ['delete', DOMAIN, 'liveTyping']);
    else spawnSync('defaults', ['write', DOMAIN, 'liveTyping', '-bool', liveBefore ? 'true' : 'false']);
    spawnSync('pbcopy', [], { input: clipboardBefore });
  }
  fs.rmSync(work, { recursive: true, force: true });
});

test.beforeEach(async ({ page }) => {
  await page.goto(PAGE);
  if (SIMULATE) return;
  // Holler types into the frontmost app, so the test browser has to be it.
  spawnSync('open', ['-a', APP()]);
  await page.bringToFront();
  await page.waitForTimeout(600);
});

// Hold Fn for as long as the test sentence takes, as a person would.
async function dictate(page) {
  if (SIMULATE) { await page.keyboard.insertText(SAID); return; }
  fn('hold', '2.5');
}
const boxes = [
  ['one-line box', '#line', (l) => l.inputValue()],
  ['multi-line box', '#area', (l) => l.inputValue()],
  ['rich-text box', '#rich', (l) => l.innerText()],
];

for (const [name, selector, read] of boxes) {
  test(`dictation lands in a ${name}`, async ({ page }) => {
    const box = page.locator(selector);
    await box.click();
    await dictate(page);
    await expect.poll(() => read(box), { timeout: 10_000 }).toMatch(HEARD);
    expect(await read(box), 'typed exactly once, with no stray spaces').toMatch(ONLY);
  });
}

test('the clipboard is put back after typing', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  spawnSync('pbcopy', [], { input: SENTINEL });
  const box = page.locator('#line');
  await box.click();
  await dictate(page);
  await expect.poll(() => box.inputValue(), { timeout: 10_000 }).toMatch(HEARD);
  await expect.poll(() => sh('pbpaste', []), { timeout: 5_000 }).toBe(SENTINEL);
});

test('text after existing words gets one leading space', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  // Holler reads the character before the caret through macOS accessibility. The Chromium that Playwright
  // drives answers none of those questions (no focused element at all), so here the space cannot be added.
  // tools/e2e.sh proves the rule in TextEdit. Set HOLLER_BROWSER_AX=1 to try it in a browser that does answer.
  test.fixme(process.env.HOLLER_BROWSER_AX !== '1', "Playwright's Chromium exposes no text boxes to other apps");
  const box = page.locator('#prefilled');
  await box.click();
  await page.keyboard.press('End');
  await dictate(page);
  await expect.poll(() => box.inputValue(), { timeout: 10_000 }).toMatch(/^Notes: testing holler in the garden/i);
});

test('a second dictation right behind the first is not dropped', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  const box = page.locator('#area');
  await box.click();
  // Let go and press again straight away, before the first sentence has been typed in.
  fn('seq', 'fn+', 'sleep:2.5', 'fn-', 'sleep:0.02', 'fn+', 'sleep:2.5', 'fn-');
  await expect.poll(async () => count(await box.inputValue()), { timeout: 12_000 }).toBe(2);
  expect(await box.inputValue()).not.toMatch(/ {2}/);
});

test('a quick Fn tap types nothing', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  const box = page.locator('#line');
  await box.click();
  fn('tap');
  await page.waitForTimeout(2500);
  expect(await box.inputValue()).toBe('');
});

test('Esc cancels and types nothing', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  const box = page.locator('#line');
  await box.click();
  fn('seq', 'fn+', 'sleep:1.0', 'esc', 'sleep:0.3', 'fn-');
  await page.waitForTimeout(3000);
  expect(await box.inputValue()).toBe('');
  expect(await keysSeen(page), 'the page never sees the Esc').not.toContain('Escape');
});

test('Fn+Space keeps listening hands-free until the next Fn', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  const box = page.locator('#area');
  await box.click();
  fn('seq', 'fn+', 'sleep:0.1', 'space', 'sleep:0.1', 'fn-', 'sleep:2.0', 'fn+', 'sleep:0.05', 'fn-');
  await expect.poll(() => box.inputValue(), { timeout: 10_000 }).toMatch(HEARD);
  expect(await keysSeen(page), 'the page never sees the Space of Fn+Space').not.toContain(' ');
  expect(await box.inputValue(), 'and no space is typed').toMatch(ONLY);
});

test('Cmd+Ctrl+V types the last dictation again in another box', async ({ page }) => {
  test.skip(SIMULATE, 'needs the real app');
  const first = page.locator('#line'), other = page.locator('#other');
  await first.click();
  await dictate(page);
  await expect.poll(() => first.inputValue(), { timeout: 10_000 }).toMatch(HEARD);
  await other.click();
  // Holler puts the clipboard back 0.3 s after a dictation lands and takes no new paste until then; a person
  // can't click another box and press three keys that fast, but a script can.
  await page.waitForTimeout(600);
  fn('seq', 'pastelast');
  await expect.poll(() => other.inputValue(), { timeout: 6_000 }).toMatch(HEARD);
  // The page does see the two Cmd+V presses Holler makes to paste; a third V would be yours leaking through.
  // (Typed live, the first dictation needs no paste, so there is only the one.)
  expect((await keysSeen(page)).filter((k) => k === 'v').length, 'your own V is swallowed').toBe(LIVE ? 1 : 2);
});
