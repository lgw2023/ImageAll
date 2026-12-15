import { expect, test } from '@playwright/test';

import { assetIDs, installSyntheticAuthenticatedHost } from './syntheticHost';

test('viewer retries the exact single-photo tag decision only when its outcome is uncertain', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  const submitted: { assetIDs: string[]; action: string; operationID: string }[] = [];
  await page.route('**/v1/tag-decisions/batch', (route) => {
    submitted.push(route.request().postDataJSON() as (typeof submitted)[number]);
    if (submitted.length === 2) return route.fallback();
    const uncertain = submitted.length === 1;
    return route.fulfill({
      status: uncertain ? 503 : 403,
      json: { message: uncertain ? 'Mac 未确认接收' : 'Mac 明确拒绝这次清除' },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  const viewer = page.getByRole('dialog');
  await viewer.getByRole('button', { name: '拒绝标签 风景' }).click();
  const retry = viewer.getByRole('button', { name: '重试本图标签决定' });
  await expect(retry).toBeVisible();
  expect(submitted).toHaveLength(1);
  await retry.click();
  await expect(viewer.getByRole('button', { name: '标签 风景，已拒绝' })).toBeVisible();
  expect(submitted).toHaveLength(2);
  expect(submitted[0]).toMatchObject({ assetIDs: [assetIDs[0]], action: 'reject' });
  expect(submitted[1]).toEqual(submitted[0]);
  await expect(retry).toHaveCount(0);

  await viewer.getByRole('button', { name: '清除标签决定 风景' }).click();
  await expect(viewer.getByText('Mac 明确拒绝这次清除')).toBeVisible();
  await expect(retry).toHaveCount(0);
  expect(submitted).toHaveLength(3);
  expect(submitted[2]).toMatchObject({ assetIDs: [assetIDs[0]], action: 'clear' });
  expect(submitted[2]?.operationID).not.toBe(submitted[0]?.operationID);
});
