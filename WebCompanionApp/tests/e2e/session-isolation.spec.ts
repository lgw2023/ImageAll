import { expect, test } from '@playwright/test';

import { installSyntheticAuthenticatedHost } from './syntheticHost';

test('logout locks immediately, does not auto-restore on failure, and fetches a fresh workspace on re-authentication @release-session-isolation', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  const paired = {
    authenticated: true,
    deviceID: '8bc2a920-f281-413b-8c4c-33c8ed7f78ca',
    authMode: 'pairedDevice',
  };
  let restores = 0;
  let assetRequests = 0;
  let allowAssets!: () => void;
  const assetsGate = new Promise<void>((resolve) => {
    allowAssets = resolve;
  });
  let failLogout!: () => void;
  const logoutGate = new Promise<void>((resolve) => {
    failLogout = resolve;
  });

  await page.route('**/web/session', async (route) => {
    restores += 1;
    await route.fulfill({ json: paired });
  });
  await page.route('**/web/session/logout', async (route) => {
    await logoutGate;
    await route.fulfill({ status: 503 });
  });
  await page.route('**/web/account/login', (route) =>
    route.fulfill({
      json: { authenticated: true, authMode: 'account', username: 'next-reader' },
    }),
  );
  await page.route(/\/v1\/assets\?.*/, async (route) => {
    assetRequests += 1;
    if (assetRequests === 1) await route.fallback();
    else {
      await assetsGate;
      await route.fulfill({ status: 503 });
    }
  });

  try {
    await page.goto('gallery');
    const oldAsset = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
    await expect(oldAsset).toBeVisible();

    await page.getByRole('button', { name: '显示检视器' }).click();
    await page.getByRole('button', { name: '退出当前会话' }).click();
    await expect(page.getByRole('heading', { name: '当前页面已锁定' })).toBeVisible();
    await expect(oldAsset).toHaveCount(0);

    failLogout();
    await expect(page.getByText(/未能确认 Mac 已清除此浏览器的会话/)).toBeVisible();
    const priorRestores = restores;
    await page.reload();
    await expect(page.getByText(/未能确认 Mac 已清除此浏览器的会话/)).toBeVisible();
    expect(restores).toBe(priorRestores);
    await expect(oldAsset).toHaveCount(0);

    await page.getByRole('tab', { name: '账户' }).click();
    await page.getByRole('textbox', { name: '账户名' }).fill('next-reader');
    await page.getByLabel('密码').fill('next-synthetic-secret');
    await page.getByRole('button', { name: '登录图库' }).click();
    await expect(page.getByRole('heading', { name: '图库', level: 1 })).toBeVisible();
    await expect.poll(() => assetRequests).toBeGreaterThan(1);
    await expect(oldAsset).toHaveCount(0);
  } finally {
    failLogout();
    allowAssets();
  }
});
