import { defineConfig, devices } from '@playwright/test';

const baseURL = 'http://127.0.0.1:4175/web-v2/';
const executablePath = process.env.IMAGEALL_RELEASE_CHROMIUM_EXECUTABLE;
const evidenceReport = process.env.IMAGEALL_RELEASE_PLAYWRIGHT_JSON;

export default defineConfig({
  testDir: './tests/e2e',
  testMatch: ['**/session-isolation.spec.ts', '**/pwa.spec.ts'],
  outputDir: 'test-results',
  fullyParallel: false,
  workers: 1,
  forbidOnly: true,
  retries: 0,
  reporter: evidenceReport ? [['list'], ['json', { outputFile: evidenceReport }]] : 'list',
  use: {
    baseURL,
    serviceWorkers: 'block',
    ...(executablePath ? { launchOptions: { executablePath } } : {}),
  },
  webServer: {
    command: 'vite preview --host 127.0.0.1 --port 4175 --strictPort',
    url: baseURL,
    reuseExistingServer: false,
  },
  projects: [
    {
      name: 'chromium-desktop',
      use: {
        ...devices['Desktop Chrome'],
        viewport: { width: 1440, height: 960 },
      },
    },
  ],
});
