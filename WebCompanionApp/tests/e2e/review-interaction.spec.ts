import { expect, test } from '@playwright/test';
import { installSyntheticAuthenticatedHost, tagIDs } from './syntheticHost';

function row(index: number) {
  return {
    assetID: `10000000-0000-4000-8000-${String(index + 1).padStart(12, '0')}`,
    fileName: `REVIEW_${String(index + 1).padStart(3, '0')}.jpg`,
    availability: 'available',
    contentRevision: 1,
    acceptedTagCount: 0,
    rejectedTagCount: 0,
    suggestionOrigin: 'featurePrint',
    score: 0.9,
    width: 1600,
    height: 1200,
    favorite: null,
  };
}

test('card background and full summary expand while direct actions stay independent', async ({
  page,
}, info) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('review');
  const card = page.locator('.review-tag-card').first();
  const summary = card.locator('.review-tag-summary');
  await expect(summary).toHaveAttribute('aria-expanded', 'false');
  const bounds = await card.boundingBox();
  if (!bounds) throw new Error('Card has no bounds');
  await card.click({ position: { x: bounds.width - 8, y: 8 } });
  await expect(summary).toHaveAttribute('aria-expanded', 'true');
  await summary.focus();
  await page.keyboard.press('Space');
  await expect(summary).toHaveAttribute('aria-expanded', 'false');
  await expect(card.getByRole('button', { name: '更新特征建议' })).toBeVisible();
  await card.getByRole('button', { name: '更新特征建议' }).click();
  await expect(summary).toHaveAttribute('aria-expanded', 'false');
  await summary.click();
  await page.screenshot({
    path: info.outputPath('overview.png'),
    fullPage: false,
  });
  await page.getByRole('searchbox', { name: '搜索标签' }).fill('不存在的标签');
  await expect(page.locator('.review-tag-card')).toHaveCount(0);
  await page.getByRole('searchbox', { name: '搜索标签' }).fill('');
  await expect(summary).toHaveAttribute('aria-expanded', 'true');
});

test('skip crosses pagination and a paging failure keeps the active photo', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  let failNext = true;
  await page.route('**/v1/review/queue?*', (route) => {
    const cursor = new URL(route.request().url()).searchParams.get('cursor');
    if (cursor && failNext)
      return route.fulfill({ status: 503, json: { message: 'temporary page failure' } });
    return route.fulfill({
      json: { items: cursor ? [row(1)] : [row(0)], nextCursor: cursor ? null : 'next' },
    });
  });
  await page.goto(`review/queue?tag=${tagIDs[0]}`);
  const grid = page.getByRole('list', { name: '待审查照片' });
  await expect(grid).toBeVisible();
  await grid.focus();
  await page.keyboard.press('u');
  await expect(page.locator('.review-card[aria-current="true"]')).toContainText('REVIEW_001.jpg');
  await expect(page.getByRole('alert')).toContainText('后续建议载入失败');
  failNext = false;
  await grid.focus();
  await page.keyboard.press('u');
  await expect(page.locator('.review-card[aria-current="true"]')).toContainText('REVIEW_002.jpg');
  await expect(page.locator('.action-toast')).toContainText('未记录标签决定');
});

test('grid row navigation and rapid keyboard decisions use one command gate', async ({
  page,
}, info) => {
  await installSyntheticAuthenticatedHost(page);
  let writes = 0;
  let release: (() => void) | undefined;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  await page.route('**/v1/review/decisions/batch', async (route) => {
    writes += 1;
    await gate;
    await route.fallback();
  });
  await page.goto(`review/queue?tag=${tagIDs[0]}`);
  const grid = page.getByRole('list', { name: '待审查照片' });
  await expect(grid).toBeVisible();
  await page.getByRole('combobox', { name: '缩略图大小' }).selectOption('4');
  const columns = await grid.evaluate(
    (element) => getComputedStyle(element).gridTemplateColumns.split(' ').length,
  );
  await grid.focus();
  await page.keyboard.press('ArrowDown');
  await expect(page.locator('.review-card[aria-current="true"]')).toContainText(
    row(Math.min(columns, 7)).fileName,
  );
  await page.keyboard.press('p');
  await expect.poll(() => writes).toBe(1);
  await page.keyboard.press('p');
  await page.keyboard.press('x');
  expect(writes).toBe(1);
  release?.();
  await expect(page.locator('.action-toast')).toContainText('已确认 1 张');
  await page.screenshot({
    path: info.outputPath('queue.png'),
    fullPage: false,
  });
});
