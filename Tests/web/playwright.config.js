// One browser, one test at a time: Holler types into whichever app is in front.
const simulate = process.env.HOLLER_SIMULATE === '1';
module.exports = {
  testDir: __dirname,
  workers: 1,
  fullyParallel: false,
  retries: 0,
  timeout: 60_000,
  reporter: [['list']],
  outputDir: '../../build/test/web-results',
  use: { headless: simulate, viewport: { width: 900, height: 700 }, screenshot: 'only-on-failure' },
};
