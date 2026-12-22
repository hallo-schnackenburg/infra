// The end-to-end tests: what the sites of Schnackenburg do, as scenarios tried against test in a real browser. They sign in as the account of the tests
// 
// (id: POST /test-login with TEST_LOGIN_PASSWORD, which only test has) and touch nothing but what that account makes itself; what it made is removed
// again at the end. `npm test` runs everything, `npm run test:quick` leaves out what waits for a build (@build, minutes).
import { defineConfig, devices } from '@playwright/test'

export default defineConfig({
  testDir: './tests',
  // One after the other: the scenarios share the one account and its page.
  workers: 1,
  fullyParallel: false,
  retries: 0,
  timeout: 60_000,
  expect: { timeout: 15_000 },
  reporter: process.env.CI ? [['list'], ['github'], ['html', { open: 'never' }]] : [['list']],
  globalSetup: './setup.js',
  globalTeardown: './teardown.js',
  use: {
    ...devices['Desktop Chrome'],
    baseURL: 'https://fotos.test.schnackenburg.de',
    storageState: '.auth/testkonto.json',
    locale: 'de-DE',
    trace: 'retain-on-failure',
  },
})
