import { defineConfig, devices, type PlaywrightTestConfig } from '@playwright/test';

const executablePath = process.env.IMAGEALL_RELEASE_CHROMIUM_EXECUTABLE;
const chromium: NonNullable<PlaywrightTestConfig['use']> = executablePath
  ? { launchOptions: { executablePath } }
  : { channel: 'chrome' };

export default defineConfig({
  testDir: './tests/e2e',
  outputDir: 'test-results',
  fullyParallel: true,
  // Five concurrent browser processes distorted the in-suite 10k latency gate while the same
  // production fixture stayed well below budget in isolation. Keep enough parallelism for speed
  // without turning the performance contract into a host-contention measurement.
  workers: 3,
  forbidOnly: true,
  retries: 0,
  reporter: [['list'], ['html', { open: 'never' }]],
  use: {
    baseURL: 'http://127.0.0.1:4173/web-v2/',
    trace: 'retain-on-failure',
    screenshot: 'only-on-failure',
    serviceWorkers: 'block',
  },
  webServer: {
    command: 'vite preview --host 127.0.0.1 --port 4173',
    url: 'http://127.0.0.1:4173/web-v2/',
    reuseExistingServer: false,
  },
  projects: [
    {
      name: 'chromium-desktop',
      use: {
        ...devices['Desktop Chrome'],
        ...chromium,
        viewport: { width: 1440, height: 960 },
      },
    },
    {
      name: 'chromium-mobile',
      use: {
        ...devices['iPhone 13'],
        browserName: 'chromium',
        ...chromium,
        viewport: { width: 390, height: 844 },
      },
    },
  ],
});
