import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';

import { assetIDs, installSyntheticAuthenticatedHost, sourceID, tagIDs } from './syntheticHost';

async function openGalleryFilters(page: Page) {
  const trigger = page.getByRole('button', { name: '筛选', exact: true });
  if ((await trigger.getAttribute('aria-expanded')) !== 'true') await trigger.click();
}

test('gallery supports virtual browsing, range selection, mutations, undo, and detail', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');

  await expect(page.getByRole('heading', { name: '全部照片', level: 2 })).toBeVisible();
  await expect(page.getByRole('button', { name: '查看 IMG_0001.jpg' })).toBeVisible();
  expect(await page.getByRole('gridcell').count()).toBeLessThan(40);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-gallery-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click({ modifiers: ['Shift'] });
  await expect(page.getByText('已选择 2 项')).toBeVisible();
  await expect(page.getByText('确认 1 · 拒绝 0 · 未决定 1')).toBeVisible();

  await page.getByRole('button', { name: '确认标签' }).click();
  await expect(page.getByText('已更新 2 项标签决定。')).toBeVisible();
  await page.getByRole('button', { name: '撤销' }).click();
  await expect(page.getByText('已撤销并恢复 2 项。')).toBeVisible();
  await page.getByRole('button', { name: '清除选择' }).click();

  await page.getByRole('button', { name: '收藏 IMG_0001.jpg' }).click();
  await expect(page.getByRole('button', { name: '取消收藏 IMG_0001.jpg' })).toBeVisible();

  const firstAsset = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
  await firstAsset.click();
  await expect(page.getByRole('dialog')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
  await expect(page.getByRole('button', { name: '确认标签 风景' })).toBeVisible();
  await page.getByRole('button', { name: '在 Mac 打开' }).click();
  await expect(page.getByText('已请求 Mac 打开原片。')).toBeVisible();
  if (
    process.env.IMAGEALL_CAPTURE_EVIDENCE === '1' &&
    testInfo.project.name === 'chromium-desktop'
  ) {
    await page.screenshot({
      path: '../docs/web-companion-refactor/evidence/gallery/imageall-react-asset-detail-chromium-desktop.png',
      animations: 'disabled',
    });
  }
  await page.getByRole('button', { name: '关闭照片详情' }).click();
  await expect(page.getByRole('dialog')).toBeHidden();
  await expect(firstAsset).toBeFocused();

  const accessibility = await new AxeBuilder({ page }).withTags(['wcag2a', 'wcag2aa']).analyze();
  expect(accessibility.violations).toEqual([]);
});

test('gallery selection exposes Mac-equivalent metadata in the workspace inspector', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '显示检视器' }).click();

  const inspector = page.getByRole('complementary', { name: '检视器' });
  await expect(inspector.getByRole('heading', { name: '照片信息' })).toBeVisible();
  await expect(
    inspector.getByRole('definition').filter({ hasText: /^IMG_0001\.jpg$/ }),
  ).toBeVisible();
  await expect(
    inspector.getByRole('definition').filter({ hasText: /^Synthetic Library$/ }),
  ).toBeVisible();
  await expect(
    inspector.getByRole('definition').filter({ hasText: /^image\/jpeg$/ }),
  ).toBeVisible();
  await expect(
    inspector.getByRole('definition').filter({ hasText: /^1600 × 1200$/ }),
  ).toBeVisible();
  await expect(inspector.getByRole('definition').filter({ hasText: /^可用$/ })).toBeVisible();
  await expect(page.getByRole('dialog')).toHaveCount(0);
});

test('workspace inspector applies a tag decision to the frozen multi-selection', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  const submitted: { tagID: string; assetIDs: string[]; action: string }[] = [];
  await page.route('**/v1/tag-decisions/batch', (route) => {
    submitted.push(route.request().postDataJSON() as (typeof submitted)[number]);
    return route.fallback();
  });
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click({ modifiers: ['Shift'] });
  await page.getByRole('button', { name: '显示检视器' }).click();

  const inspector = page.getByRole('complementary', { name: '检视器' });
  await expect(inspector.getByRole('heading', { name: '2 项选择' })).toBeVisible();
  const landscape = inspector.getByRole('button', { name: '标签 风景，状态不一致' });
  await landscape.click();
  await expect
    .poll(() => submitted.at(-1))
    .toMatchObject({
      tagID: tagIDs[0],
      assetIDs: [assetIDs[0], assetIDs[1]],
      action: 'accept',
    });
  await expect(inspector.getByText('已更新 2 项标签决定。')).toBeVisible();
  const acceptedLandscape = inspector.getByRole('button', { name: '标签 风景，已确认' });
  await expect(acceptedLandscape).toBeFocused();
  await acceptedLandscape.press('x');
  await expect.poll(() => submitted.at(-1)?.action).toBe('reject');
  const rejectedLandscape = inspector.getByRole('button', { name: '标签 风景，已拒绝' });
  await expect(rejectedLandscape).toBeFocused();
  await rejectedLandscape.press('Backspace');
  await expect.poll(() => submitted.at(-1)?.action).toBe('clear');
  await expect(inspector.getByRole('button', { name: '标签 风景，未决定' })).toBeFocused();
});

test('workspace inspector retries a failed tag decision with the same operation ID', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  const submitted: { operationID: string }[] = [];
  await page.route('**/v1/tag-decisions/batch', (route) => {
    submitted.push(route.request().postDataJSON() as (typeof submitted)[number]);
    if (submitted.length === 1) {
      return route.fulfill({
        status: 503,
        contentType: 'application/json',
        json: { message: 'Mac 正在更新标签，请稍后重试。' },
      });
    }
    return route.fallback();
  });
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click({ modifiers: ['Shift'] });
  await page.getByRole('button', { name: '显示检视器' }).click();
  const inspector = page.getByRole('complementary', { name: '检视器' });
  await inspector.getByRole('button', { name: '标签 风景，状态不一致' }).click();
  await expect(inspector.getByText('Mac 正在更新标签，请稍后重试。')).toBeVisible();
  await inspector.getByRole('button', { name: '重试标签决定' }).click();

  await expect(inspector.getByText('已更新 2 项标签决定。')).toBeVisible();
  expect(submitted).toHaveLength(2);
  expect(submitted[0]?.operationID).toBe(submitted[1]?.operationID);
});

test('gallery replay keeps the newer batch tag undo ticket', async ({ page }, testInfo) => {
  test.skip(testInfo.project.name !== 'chromium-desktop', 'Uses the inspector and grid together');
  await installSyntheticAuthenticatedHost(page);
  const newerUndo = '67ae59af-fec4-4dc3-a384-b39d26edc37a';
  const commands: { operationID: string; assetIDs: string[]; action: string }[] = [];
  await page.route('**/v1/tag-decisions/batch', (route) => {
    const request = route.request().postDataJSON() as (typeof commands)[number];
    commands.push(request);
    if (commands.length === 1) {
      return route.fulfill({
        status: 503,
        contentType: 'application/json',
        json: { message: '标签回执未收到' },
      });
    }
    const replayed = request.operationID === commands[0]?.operationID;
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: request.operationID,
        appliedAssetCount: request.assetIDs.length,
        replayed,
        undoID: replayed ? null : newerUndo,
      },
    });
  });
  await page.goto('gallery');
  await page.getByRole('button', { name: '选择 IMG_0001.jpg', exact: true }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg', exact: true }).click();
  await page.getByRole('button', { name: '显示检视器' }).click();
  const inspector = page.getByRole('complementary', { name: '检视器' });
  await inspector.getByRole('button', { name: /^标签 风景，/ }).click();
  const retry = inspector.getByRole('button', { name: '重试标签决定' });
  await expect(retry).toBeEnabled();

  await page
    .getByRole('region', { name: '批量选择操作' })
    .getByRole('button', { name: '拒绝', exact: true })
    .click();
  await expect(page.getByRole('button', { name: '撤销', exact: true })).toBeVisible();
  await retry.click();
  await expect(retry).toHaveCount(0);
  expect(commands).toHaveLength(3);
  expect(commands[2]).toEqual(commands[0]);
  expect(commands[1]?.operationID).not.toBe(commands[0]?.operationID);

  const undoButton = page.getByRole('button', { name: '撤销', exact: true });
  await expect(undoButton).toBeVisible();
  await expect(
    inspector.getByText('Mac 已确认先前处理 2 项标签决定（未重复提交）。'),
  ).toBeVisible();

  const undo = page.waitForRequest(
    (request) => new URL(request.url()).pathname === '/v1/tag-decisions/undo',
  );
  await undoButton.click();
  expect((await undo).postDataJSON()).toMatchObject({ undoID: newerUndo });
});

test('workspace inspector expires a failed tag action when the selection changes', async ({
  page,
}, testInfo) => {
  test.skip(testInfo.project.name !== 'chromium-desktop', 'Uses the inspector and grid together');
  await installSyntheticAuthenticatedHost(page);
  const submitted: { operationID: string; action: string; assetIDs: string[] }[] = [];
  await page.route('**/v1/tag-decisions/batch', (route) => {
    submitted.push(route.request().postDataJSON() as (typeof submitted)[number]);
    return route.fulfill({
      status: submitted.length === 1 ? 503 : 409,
      contentType: 'application/json',
      json: { message: submitted.length === 1 ? 'Mac 暂未确认标签写入' : 'Mac 拒绝这次标签操作' },
    });
  });
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg', exact: true }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg', exact: true }).click();
  await page.getByRole('button', { name: '显示检视器' }).click();
  const inspector = page.getByRole('complementary', { name: '检视器' });
  const landscape = inspector.getByRole('button', { name: /^标签 风景，/ });
  await landscape.click();
  await expect(inspector.getByText('Mac 暂未确认标签写入')).toBeVisible();
  await expect(inspector.getByRole('button', { name: '重试标签决定' })).toBeVisible();

  await page.getByRole('button', { name: '取消选择 IMG_0001.jpg', exact: true }).click();
  await page.getByRole('button', { name: '选择 IMG_0003.jpg', exact: true }).click();
  await expect(inspector.getByRole('button', { name: '重试标签决定' })).toHaveCount(0);
  await expect(inspector.getByText('Mac 暂未确认标签写入')).toHaveCount(0);
  expect(submitted).toHaveLength(1);
  expect(submitted[0]?.assetIDs).toEqual([assetIDs[0], assetIDs[1]]);

  await expect(landscape).toBeEnabled();
  await landscape.press('x');
  await expect(inspector.getByText('Mac 拒绝这次标签操作')).toBeVisible();
  await expect(inspector.getByRole('button', { name: '重试标签决定' })).toHaveCount(0);
  expect(submitted).toHaveLength(2);
  expect(submitted[1]?.assetIDs).toEqual([assetIDs[1], assetIDs[2]]);
  expect(submitted[1]?.action).toBe('reject');
  expect(submitted[1]?.operationID).not.toBe(submitted[0]?.operationID);
});

test('workspace inspector preserves selection and returns focus when its drawer closes', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  const trigger = page.getByRole('button', { name: '显示检视器' });
  await trigger.click();
  const inspector = page.getByRole('complementary', { name: '检视器' });
  await expect(inspector.getByRole('heading', { name: '照片信息' })).toBeVisible();

  const accessibility = await new AxeBuilder({ page })
    .include('.inspector')
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(accessibility.violations).toEqual([]);
  expect(await inspector.evaluate((element) => element.scrollWidth <= element.clientWidth)).toBe(
    true,
  );
  if (testInfo.project.name === 'chromium-mobile') {
    const undersizedButtons = await inspector.getByRole('button').evaluateAll((buttons) =>
      buttons
        .map((button) => ({
          name: button.getAttribute('aria-label') ?? button.textContent.trim(),
          height: button.getBoundingClientRect().height,
        }))
        .filter((item) => item.height < 44),
    );
    expect(undersizedButtons).toEqual([]);
  }
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-context-inspector-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }

  await inspector.getByRole('button', { name: '关闭检视器' }).click();
  await expect(trigger).toBeFocused();
  await expect(page.getByText('已选择 1 项')).toBeVisible();
  await trigger.click();
  await expect(
    inspector.getByRole('definition').filter({ hasText: /^IMG_0001\.jpg$/ }),
  ).toBeVisible();
});

test('workspace inspector exposes the frozen selection favorite and delete actions', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  let favoriteRequest: { assetIDs: string[]; isFavorite: boolean } | null = null;
  await page.route('**/v1/favorites', (route) => {
    favoriteRequest = route.request().postDataJSON() as typeof favoriteRequest;
    return route.fallback();
  });
  await page.goto('gallery');

  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click({ modifiers: ['Shift'] });
  await page.getByRole('button', { name: '显示检视器' }).click();
  const inspector = page.getByRole('complementary', { name: '检视器' });

  await inspector.getByRole('button', { name: '收藏所选 2 项' }).click();
  expect(favoriteRequest).toMatchObject({
    assetIDs: [assetIDs[0], assetIDs[1]],
    isFavorite: true,
  });

  const deleteTrigger = inspector.getByRole('button', { name: '删除所选 2 项' });
  await deleteTrigger.click();
  const confirmation = page.getByRole('alertdialog', { name: '删除 2 个所选项目？' });
  await expect(confirmation).toBeVisible();
  await confirmation.getByRole('button', { name: '取消' }).click();
  await expect(deleteTrigger).toBeFocused();

  await inspector.getByRole('button', { name: '清除选择' }).click();
  await expect(page.getByText('已选择 2 项')).toBeHidden();
  await expect(inspector.getByRole('heading', { name: '工作区状态' })).toBeVisible();
});

test('gallery history invalidates an unsubmitted deletion before another selection', async ({
  page,
}, testInfo) => {
  test.skip(
    testInfo.project.name !== 'chromium-desktop',
    'Uses the desktop gallery and inspector together',
  );
  await installSyntheticAuthenticatedHost(page);
  const removalRequests: string[][] = [];
  await page.route('**/v1/library-slimming/removals', (route) => {
    if (route.request().method() === 'POST') {
      const { assetIDs } = route.request().postDataJSON() as { assetIDs: string[] };
      removalRequests.push(assetIDs);
    }
    return route.fallback(); // The synthetic Host handles every request.
  });
  await page.goto('gallery');

  const searchbox = page.getByRole('searchbox', { name: '搜索文件名或相对路径' });
  await searchbox.fill('IMG_0001');
  await searchbox.press('Enter');
  await expect(page).toHaveURL(/\?q=IMG_0001/);
  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '显示检视器' }).click();
  const inspector = page.getByRole('complementary', { name: '检视器' });
  const deleteTrigger = inspector.getByRole('button', { name: '删除所选 1 项' });
  await deleteTrigger.click();
  const confirmation = page.getByRole('alertdialog', { name: '删除 1 个所选项目？' });
  await expect(confirmation).toBeVisible();

  await page.goBack();
  await expect(page).toHaveURL(/\/gallery$/);
  await expect(confirmation).toBeHidden();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click();
  await expect(page.getByText('已选择 1 项')).toBeVisible();
  await expect(deleteTrigger).toBeVisible();
  await expect(confirmation).toHaveCount(0);
  expect(removalRequests).toEqual([]);

  await deleteTrigger.click();
  await confirmation.getByRole('button', { name: '提交给 Mac 确认删除' }).click();
  await expect(confirmation).toBeHidden();
  expect(removalRequests).toEqual([[assetIDs[1]]]);
});

test('single-photo inspector groups tags by the Host catalog order', async ({ page }, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  const landscapeTagID = '55220ca2-8800-4cea-a6b9-9f9e148d2adc';
  const familyTagID = '37cb4f7b-89bd-4548-80b8-ced4e1af5107';
  const peopleGroupID = 'a0000000-0000-4000-8000-000000000001';
  const natureGroupID = 'a0000000-0000-4000-8000-000000000005';

  await page.route('**/v1/tags', (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: [
        { id: familyTagID, displayName: '家人', state: 'active', groupID: peopleGroupID },
        { id: landscapeTagID, displayName: '风景', state: 'active', groupID: natureGroupID },
      ],
    }),
  );
  await page.route('**/v1/tag-groups', (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: [
        { id: natureGroupID, displayName: '自然与动植物', sortOrder: 4, isSystem: true },
        { id: peopleGroupID, displayName: '人物与关系', sortOrder: 0, isSystem: true },
      ],
    }),
  );
  await page.route(/\/v1\/assets\/([0-9a-f-]+)$/i, (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        assetID: assetIDs[0],
        sourceID,
        sourceName: 'Synthetic Library',
        fileName: 'IMG_0001.jpg',
        relativePath: '2026/Synthetic/IMG_0001.jpg',
        mediaType: 'image/jpeg',
        availability: 'available',
        contentRevision: 1,
        acceptedTagCount: 1,
        rejectedTagCount: 0,
        mediaCreatedAtMs: 1_787_820_000_000,
        mediaModifiedAtMs: 1_787_820_000_000,
        width: 1600,
        height: 1200,
        durationMs: null,
        fingerprintSizeBytes: 1024,
        favorite: null,
        tags: [
          { tagID: landscapeTagID, displayName: '风景', decision: 'accepted' },
          { tagID: familyTagID, displayName: '家人', decision: 'unknown' },
        ],
        pendingSuggestions: [],
      },
    }),
  );

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  const dialog = page.getByRole('dialog');
  const groups = dialog.getByRole('region', { name: /^(人物与关系|自然与动植物)$/ });
  await expect(groups).toHaveCount(2);
  await expect(groups.nth(0)).toHaveAccessibleName('人物与关系');
  await expect(groups.nth(0)).toContainText('家人');
  await expect(groups.nth(1)).toHaveAccessibleName('自然与动植物');
  await expect(groups.nth(1)).toContainText('风景');

  const peopleToggle = dialog.getByRole('button', { name: /人物与关系/ });
  const natureToggle = dialog.getByRole('button', { name: /自然与动植物/ });
  await peopleToggle.focus();
  await peopleToggle.press('ArrowDown');
  await expect(natureToggle).toBeFocused();
  await natureToggle.press('Home');
  await expect(peopleToggle).toBeFocused();

  await peopleToggle.click();
  await expect(peopleToggle).toHaveAttribute('aria-expanded', 'false');
  await expect(dialog.getByRole('button', { name: '标签 家人，未决定' })).toBeHidden();
  await page.reload();
  const reloadedDialog = page.getByRole('dialog');
  await expect(reloadedDialog.getByRole('button', { name: /人物与关系/ })).toHaveAttribute(
    'aria-expanded',
    'false',
  );
  await expect(reloadedDialog.getByRole('button', { name: '标签 家人，未决定' })).toBeHidden();
  const accessibility = await new AxeBuilder({ page })
    .include('.asset-detail-sidebar')
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(accessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await reloadedDialog.locator('.asset-tags').screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-inspector-tags-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }
});

test('single-photo inspector tag body supports Mac click, right-click, and keyboard decisions', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  const landscapeTagID = '55220ca2-8800-4cea-a6b9-9f9e148d2adc';
  const familyTagID = '37cb4f7b-89bd-4548-80b8-ced4e1af5107';
  const decisions = new Map<string, 'unknown' | 'accepted' | 'rejected'>([
    [landscapeTagID, 'accepted'],
    [familyTagID, 'unknown'],
  ]);
  const actions: { tagID: string; assetIDs: string[]; action: string }[] = [];

  await page.route(/\/v1\/assets\/([0-9a-f-]+)$/i, (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        assetID: assetIDs[0],
        sourceID,
        sourceName: 'Synthetic Library',
        fileName: 'IMG_0001.jpg',
        relativePath: '2026/Synthetic/IMG_0001.jpg',
        mediaType: 'image/jpeg',
        availability: 'available',
        contentRevision: 1,
        acceptedTagCount: [...decisions.values()].filter((value) => value === 'accepted').length,
        rejectedTagCount: [...decisions.values()].filter((value) => value === 'rejected').length,
        mediaCreatedAtMs: 1_787_820_000_000,
        mediaModifiedAtMs: 1_787_820_000_000,
        width: 1600,
        height: 1200,
        durationMs: null,
        fingerprintSizeBytes: 1024,
        favorite: null,
        tags: [
          { tagID: landscapeTagID, displayName: '风景', decision: decisions.get(landscapeTagID) },
          { tagID: familyTagID, displayName: '家人', decision: decisions.get(familyTagID) },
        ],
        pendingSuggestions: [],
      },
    }),
  );
  await page.route('**/v1/tag-decisions/batch', (route) => {
    const body = route.request().postDataJSON() as (typeof actions)[number] & {
      operationID: string;
    };
    actions.push(body);
    decisions.set(
      body.tagID,
      body.action === 'accept' ? 'accepted' : body.action === 'reject' ? 'rejected' : 'unknown',
    );
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        appliedAssetCount: 1,
        replayed: false,
        undoID: '9de47499-1ca0-4cc2-84bc-a881018e8b0c',
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  const family = page.getByRole('button', { name: '标签 家人，未决定' });
  await family.click();
  await expect.poll(() => actions.at(-1)).toMatchObject({ tagID: familyTagID, action: 'accept' });
  await expect(page.getByRole('button', { name: '标签 家人，已确认' })).toBeFocused();

  const acceptedFamily = page.getByRole('button', { name: '标签 家人，已确认' });
  await acceptedFamily.press('x');
  await expect.poll(() => actions.at(-1)).toMatchObject({ tagID: familyTagID, action: 'reject' });
  await expect(page.getByRole('button', { name: '标签 家人，已拒绝' })).toBeFocused();

  const rejectedFamily = page.getByRole('button', { name: '标签 家人，已拒绝' });
  await rejectedFamily.press('Backspace');
  await expect.poll(() => actions.at(-1)).toMatchObject({ tagID: familyTagID, action: 'clear' });
  await expect(page.getByRole('button', { name: '标签 家人，未决定' })).toBeFocused();

  await page.getByRole('button', { name: '标签 风景，已确认' }).click({ button: 'right' });
  await expect.poll(() => actions.at(-1)).toMatchObject({ tagID: landscapeTagID, action: 'clear' });
});

test('single-photo viewer submits an exact Host-authoritative deletion only after confirmation', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();

  await page.getByRole('button', { name: '删除当前照片' }).click();
  const confirmation = page.getByRole('alertdialog', { name: '删除 IMG_0001.jpg？' });
  await expect(confirmation).toBeVisible();
  await expect(confirmation).toContainText('文件夹原始媒体可能永久删除');
  await expect(confirmation).toContainText('Apple Photos 将移入“最近删除”');
  const accessibility = await new AxeBuilder({ page })
    .include('.asset-deletion-dialog')
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(accessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await confirmation.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-deletion-confirmation-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }

  const request = page.waitForRequest(
    (candidate) =>
      new URL(candidate.url()).pathname === '/v1/library-slimming/removals' &&
      candidate.method() === 'POST',
  );
  await confirmation.getByRole('button', { name: '提交给 Mac 确认删除' }).click();
  expect((await request).postDataJSON()).toMatchObject({
    scope: 'gallerySelection',
    jobID: null,
    clusterID: null,
    mediaKind: 'image',
    assetIDs: [assetIDs[0]],
    mode: 'releaseSourceSpace',
  });
  await expect(confirmation).toBeHidden();
  await expect(page.getByText(/Mac 已冻结 1 项选择.*不代表删除已完成/)).toBeVisible();
});

test('single-photo deletion cancel and keyboard shortcut preserve focus without writing', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  let deletionRequestCount = 0;
  page.on('request', (request) => {
    if (
      new URL(request.url()).pathname === '/v1/library-slimming/removals' &&
      request.method() === 'POST'
    ) {
      deletionRequestCount += 1;
    }
  });
  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  const deleteButton = page.getByRole('button', { name: '删除当前照片' });

  await deleteButton.click();
  let confirmation = page.getByRole('alertdialog', { name: '删除 IMG_0001.jpg？' });
  await confirmation.getByRole('button', { name: '取消' }).click();
  await expect(confirmation).toBeHidden();
  await expect(deleteButton).toBeFocused();
  expect(deletionRequestCount).toBe(0);

  await page.keyboard.press('Delete');
  confirmation = page.getByRole('alertdialog', { name: '删除 IMG_0001.jpg？' });
  await expect(confirmation).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(confirmation).toBeHidden();
  await expect(deleteButton).toBeFocused();
  expect(deletionRequestCount).toBe(0);
});

test('single-photo deletion keeps a Host failure retryable inside the confirmation', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  let attempts = 0;
  await page.route('**/v1/library-slimming/removals', (route) => {
    attempts += 1;
    if (attempts === 1) {
      return route.fulfill({
        status: 409,
        contentType: 'application/json',
        json: { code: 'conflict', message: 'Mac 当前有另一个删除确认正在进行' },
      });
    }
    return route.fallback();
  });
  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await page.getByRole('button', { name: '删除当前照片' }).click();
  const confirmation = page.getByRole('alertdialog', { name: '删除 IMG_0001.jpg？' });
  const submit = confirmation.getByRole('button', { name: '提交给 Mac 确认删除' });

  await submit.click();
  await expect(confirmation.getByRole('alert')).toHaveText('Mac 当前有另一个删除确认正在进行');
  await expect(confirmation).toBeVisible();
  await expect(submit).toBeEnabled();

  await submit.click();
  await expect(confirmation).toBeHidden();
  await expect(page.getByText(/Mac 已冻结 1 项选择.*不代表删除已完成/)).toBeVisible();
});

test('gallery filters are URL-addressable and sent to the Host', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await expect(page.getByRole('heading', { name: '全部照片', level: 2 })).toBeVisible();

  const searchRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return url.pathname === '/v1/assets' && url.searchParams.get('q') === 'IMG_0007';
  });
  await page.getByRole('searchbox', { name: '搜索文件名或相对路径' }).fill('IMG_0007');
  await page.getByRole('searchbox', { name: '搜索文件名或相对路径' }).press('Enter');
  await searchRequest;
  await expect.poll(() => new URL(page.url()).searchParams.get('q')).toBe('IMG_0007');

  await openGalleryFilters(page);
  const mediaRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return url.pathname === '/v1/assets' && url.searchParams.get('mediaKinds') === 'video';
  });
  await page.getByLabel('媒体').selectOption('video');
  await mediaRequest;
  await expect.poll(() => new URL(page.url()).searchParams.get('media')).toBe('video');

  const untaggedRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return url.pathname === '/v1/assets' && url.searchParams.get('tagPresence') === 'untagged';
  });
  await page.getByLabel('标签范围').selectOption('untagged');
  await untaggedRequest;
  await expect.poll(() => new URL(page.url()).searchParams.get('tagPresence')).toBe('untagged');

  await page.getByRole('link', { name: '收藏' }).click();
  await expect(page).toHaveURL(/\/gallery\/favorites/);
  await expect(page.getByRole('heading', { name: '我的收藏', level: 2 })).toBeVisible();
});

test('gallery composes accepted and rejected tag conditions with an addressable ANY relation', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await openGalleryFilters(page);

  await page.getByLabel('添加标签').selectOption(tagIDs[0]);
  await page.getByLabel('标签决定').selectOption('accepted');
  await page.getByRole('button', { name: '添加标签条件' }).click();
  await expect(page.getByText('风景 · 已确认')).toBeVisible();

  await page.getByLabel('添加标签').selectOption(tagIDs[1]);
  await page.getByLabel('标签决定').selectOption('rejected');
  const mixedRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === '/v1/assets' &&
      url.searchParams.get('acceptedTagIDs') === tagIDs[0] &&
      url.searchParams.get('rejectedTagIDs') === tagIDs[1]
    );
  });
  await page.getByRole('button', { name: '添加标签条件' }).click();
  await mixedRequest;
  await expect(page.getByText('家人 · 已拒绝')).toBeVisible();

  const anyRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return url.pathname === '/v1/assets' && url.searchParams.get('tagMatchMode') === 'any';
  });
  await page.getByRole('radio', { name: '满足任一' }).click();
  await anyRequest;
  const url = new URL(page.url());
  expect(url.searchParams.get('acceptedTags')).toBe(tagIDs[0]);
  expect(url.searchParams.get('rejectedTags')).toBe(tagIDs[1]);
  expect(url.searchParams.get('tagMatch')).toBe('any');

  await page.reload();
  await openGalleryFilters(page);
  await expect(page.getByText('风景 · 已确认')).toBeVisible();
  await expect(page.getByText('家人 · 已拒绝')).toBeVisible();
  await expect(page.getByRole('radio', { name: '满足任一' })).toBeChecked();
});

test('gallery combines availability and media format filters without losing URL state', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await openGalleryFilters(page);

  await page.getByRole('checkbox', { name: '文件缺失' }).click();
  await expect(page.getByRole('checkbox', { name: '文件缺失' })).toBeChecked();
  const formatRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === '/v1/assets' &&
      url.searchParams.get('availabilities') === 'missing' &&
      url.searchParams.get('mediaTypes') === 'public.jpeg'
    );
  });
  await page.getByRole('checkbox', { name: 'JPEG', exact: true }).click();
  await formatRequest;
  await expect(page.getByRole('checkbox', { name: 'JPEG', exact: true })).toBeChecked();

  const url = new URL(page.url());
  expect(url.searchParams.get('availability')).toBe('missing');
  expect(url.searchParams.get('formats')).toBe('public.jpeg');
  await page.reload();
  await openGalleryFilters(page);
  await expect(page.getByRole('checkbox', { name: '文件缺失' })).toBeChecked();
  await expect(page.getByRole('checkbox', { name: 'JPEG', exact: true })).toBeChecked();
});

test('gallery clears every advanced condition in one action', async ({ page }, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto(
    `gallery?acceptedTags=${tagIDs[0]}&rejectedTags=${tagIDs[1]}&tagMatch=any&availability=missing&formats=public.jpeg`,
  );
  await openGalleryFilters(page);
  await expect(page.getByText('风景 · 已确认')).toBeVisible();
  await expect(page.getByText('家人 · 已拒绝')).toBeVisible();
  await expect(page.getByRole('checkbox', { name: '文件缺失' })).toBeChecked();
  await expect(page.getByRole('checkbox', { name: 'JPEG', exact: true })).toBeChecked();
  const accessibility = await new AxeBuilder({ page })
    .include('.gallery-toolbar')
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(accessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.locator('.gallery-toolbar').screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-advanced-filters-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }

  const clearedRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === '/v1/assets' &&
      !url.searchParams.has('acceptedTagIDs') &&
      !url.searchParams.has('rejectedTagIDs') &&
      !url.searchParams.has('availabilities') &&
      !url.searchParams.has('mediaTypes')
    );
  });
  await page.getByRole('button', { name: '清除 4 个筛选条件' }).click();
  await clearedRequest;
  await expect.poll(() => new URL(page.url()).search).toBe('');
  await expect(page.getByText('风景 · 已确认')).toBeHidden();
  await expect(page.getByText('家人 · 已拒绝')).toBeHidden();
});

test('gallery advanced filters never overlap primary controls', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto(
    `gallery?acceptedTags=${tagIDs[0]}&rejectedTags=${tagIDs[1]}&tagMatch=any&availability=missing&formats=public.jpeg`,
  );
  await openGalleryFilters(page);

  const overlaps = await page.locator('.gallery-toolbar').evaluate((toolbar) => {
    const controls = [
      ...toolbar.querySelectorAll<HTMLElement>(
        ':scope > .gallery-search, :scope > .gallery-filter-toggle, :scope > .gallery-result-count, :scope > .button, :scope > .icon-button, :scope > .gallery-filter-controls > .compact-field, :scope > .gallery-filter-controls > fieldset, :scope > .gallery-filter-controls > .gallery-scope-switch, :scope > .gallery-filter-controls > .gallery-clear-filters',
      ),
    ].filter((element) => {
      const style = getComputedStyle(element);
      const box = element.getBoundingClientRect();
      return (
        style.display !== 'none' && style.visibility !== 'hidden' && box.width > 0 && box.height > 0
      );
    });
    const collisions: string[] = [];
    controls.forEach((left, index) => {
      const a = left.getBoundingClientRect();
      controls.slice(index + 1).forEach((right) => {
        const b = right.getBoundingClientRect();
        const overlapWidth = Math.min(a.right, b.right) - Math.max(a.left, b.left);
        const overlapHeight = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
        if (overlapWidth > 1 && overlapHeight > 1) {
          const describe = (element: HTMLElement, box: DOMRect) =>
            `${element.className || element.tagName}[${element.textContent.trim().slice(0, 18)}]@${String(Math.round(box.x))},${String(Math.round(box.y))},${String(Math.round(box.width))}x${String(Math.round(box.height))}`;
          collisions.push(`${describe(left, a)} <> ${describe(right, b)}`);
        }
      });
    });
    return collisions;
  });
  expect(overlaps).toEqual([]);
});

test('gallery preserves source, folder, density, selection, and viewer return context', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await expect(page.getByRole('heading', { name: '全部照片', level: 2 })).toBeVisible();
  await openGalleryFilters(page);

  const sourceRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return url.pathname === '/v1/assets' && url.searchParams.get('sourceIDs') === sourceID;
  });
  await page.getByRole('combobox', { name: '来源', exact: true }).selectOption(sourceID);
  await sourceRequest;
  await expect.poll(() => new URL(page.url()).searchParams.get('source')).toBe(sourceID);

  const tripsRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === '/v1/assets' &&
      url.searchParams.get('folderSourceID') === sourceID &&
      url.searchParams.get('folderRelativePath') === 'Trips'
    );
  });
  await page.getByLabel('选择子文件夹').selectOption('Trips');
  await tripsRequest;
  await expect(page.getByRole('button', { name: 'Trips' })).toHaveAttribute('aria-current', 'page');

  const nestedRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === '/v1/assets' && url.searchParams.get('folderRelativePath') === 'Trips/2026'
    );
  });
  await page.getByLabel('选择子文件夹').selectOption('Trips/2026');
  await nestedRequest;

  await page.getByLabel('视图').selectOption('compact');
  await expect.poll(() => new URL(page.url()).searchParams.get('view')).toBe('compact');
  await page.getByRole('button', { name: '筛选', exact: true }).click();

  const firstSelection = page.getByRole('button', { name: '选择 IMG_0001.jpg' });
  await firstSelection.click();
  await expect(page.getByText('已选择 1 项')).toBeVisible();

  const firstAsset = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
  await firstAsset.click();
  await expect(page.getByRole('dialog')).toBeVisible();
  await page.getByRole('button', { name: '关闭照片详情' }).click();
  await expect(firstAsset).toBeFocused();
  const restoredURL = new URL(page.url());
  expect(restoredURL.searchParams.get('folder')).toBe('Trips/2026');
  expect(restoredURL.searchParams.get('view')).toBe('compact');
  await expect(page.getByText('已选择 1 项')).toBeVisible();
});

test('gallery explains a Host failure and recovers on retry', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  await page.route(
    /\/v1\/assets\?.*/,
    (route) =>
      route.fulfill({
        status: 503,
        contentType: 'application/json',
        json: { message: '合成图库暂时不可用', retryable: true },
      }),
    { times: 2 },
  );

  await page.goto('gallery');
  await expect(page.getByRole('alert')).toContainText('合成图库暂时不可用');
  await page.getByRole('button', { name: '重试' }).click();
  await expect(page.getByRole('button', { name: '查看 IMG_0001.jpg' })).toBeVisible();
});

test('gallery reports Host partial favorite failures without false success', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  await page.route('**/v1/favorites', async (route) => {
    const body = route.request().postDataJSON() as { assetIDs: string[]; isFavorite: boolean };
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: '2cba0aa1-e0c3-4421-bb0f-4f7edab5c3b0',
        changedCount: 1,
        localOnlyCount: 0,
        syncedCount: 0,
        pendingCount: 0,
        failedCount: 1,
        states: [
          {
            assetID: body.assetIDs[0],
            isFavorite: body.isFavorite,
            photosObservedValue: false,
            syncStatus: 'failed',
            lastErrorCode: 'syntheticFailure',
          },
        ],
        replayed: false,
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '收藏 IMG_0001.jpg' }).click();
  await expect(page.getByText('已更新 1 项；1 项同步失败，可稍后重试。')).toBeVisible();
});

test('gallery exposes a Host-authoritative retry for visible failed favorite sync', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  let retryOperationID: string | null = null;
  let favoriteSyncStatus: 'synced' | 'failed' = 'synced';
  await page.route(/\/v1\/assets\?.*/i, (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        items: [
          {
            id: assetIDs[0],
            sourceID,
            sourceName: 'Synthetic Library',
            fileName: 'IMG_0001.jpg',
            mediaType: 'image/jpeg',
            availability: 'available',
            contentRevision: 1,
            acceptedTagCount: 1,
            rejectedTagCount: 0,
            mediaCreatedAtMs: 1_787_820_000_000,
            width: 1600,
            height: 1200,
            favorite: {
              assetID: assetIDs[0],
              isFavorite: favoriteSyncStatus === 'failed',
              photosObservedValue: false,
              syncStatus: favoriteSyncStatus,
              lastErrorCode: favoriteSyncStatus === 'failed' ? 'syntheticFailure' : null,
            },
            relativePath: '2026/Synthetic/IMG_0001.jpg',
            mediaModifiedAtMs: 1_787_820_000_000,
            durationMs: null,
          },
        ],
        nextCursor: null,
      },
    }),
  );
  await page.route('**/v1/favorites', async (route) => {
    const body = route.request().postDataJSON() as { assetIDs: string[]; isFavorite: boolean };
    favoriteSyncStatus = 'failed';
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: '2cba0aa1-e0c3-4421-bb0f-4f7edab5c3b0',
        changedCount: 1,
        localOnlyCount: 0,
        syncedCount: 0,
        pendingCount: 0,
        failedCount: 1,
        states: [
          {
            assetID: body.assetIDs[0],
            isFavorite: body.isFavorite,
            photosObservedValue: false,
            syncStatus: 'failed',
            lastErrorCode: 'syntheticFailure',
          },
        ],
        replayed: false,
      },
    });
  });
  await page.route('**/v1/favorites/retry', (route) => {
    const body = route.request().postDataJSON() as { operationID: string };
    retryOperationID = body.operationID;
    favoriteSyncStatus = 'synced';
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        localOnlyCount: 0,
        syncedCount: 1,
        pendingCount: 0,
        failedCount: 0,
        replayed: false,
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '收藏 IMG_0001.jpg' }).click();
  const retry = page.getByRole('button', { name: '重试红心同步：1 项' });
  await expect(retry).toBeVisible();
  await page.getByRole('button', { name: '关闭消息' }).click();
  const favoriteAccessibility = await new AxeBuilder({ page })
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(favoriteAccessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-favorite-retry-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }
  await retry.click();
  await expect(page.getByText('Photos 红心同步已完成。')).toBeVisible();
  expect(retryOperationID).toMatch(/^[0-9a-f-]{36}$/i);
});

test('gallery supports select-all, modifier selection, context menus, and explicit box selection', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  const firstAsset = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
  await firstAsset.focus();

  await page.keyboard.press('Meta+A');
  await expect(page.getByText('已选择 72 项')).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(page.getByText('已选择 72 项')).toBeHidden();

  await firstAsset.click({ modifiers: ['Meta'] });
  await expect(page.getByText('已选择 1 项')).toBeVisible();
  await firstAsset.click({ button: 'right' });
  await expect(page.getByRole('menu', { name: '照片操作' })).toBeVisible();
  await page.getByRole('menuitem', { name: '收藏' }).click();
  await expect(page.getByRole('button', { name: '取消收藏 IMG_0001.jpg' })).toBeVisible();

  await page.getByRole('button', { name: '清除选择' }).click();
  await page.getByRole('button', { name: '框选' }).click();
  const firstBox = await firstAsset.boundingBox();
  const secondBox = await page.getByRole('button', { name: '查看 IMG_0002.jpg' }).boundingBox();
  expect(firstBox).not.toBeNull();
  expect(secondBox).not.toBeNull();
  if (!firstBox || !secondBox) return;
  await page.mouse.move(firstBox.x + 4, firstBox.y + 4);
  await page.mouse.down();
  await page.mouse.move(secondBox.x + secondBox.width - 4, secondBox.y + secondBox.height - 4, {
    steps: 5,
  });
  await page.mouse.up();
  await expect(page.getByText('已选择 2 项')).toBeVisible();
});

test('cancelled gallery box selection clears the drag without selecting or swallowing the next click', async ({
  page,
}, testInfo) => {
  test.skip(testInfo.project.name !== 'chromium-desktop', 'Tests mouse pointer capture');
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  const first = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
  await page.getByRole('button', { name: '选择 IMG_0001.jpg', exact: true }).click();
  await expect(page.getByText('已选择 1 项')).toBeVisible();
  const boxToggle = page.getByRole('button', { name: '框选' });
  await boxToggle.click();
  const grid = page.getByRole('grid', { name: '照片网格' });
  await grid.evaluate((element: HTMLElement) => {
    window.addEventListener(
      'pointerdown',
      (event) => {
        element.dataset.testPointerId = String(event.pointerId);
      },
      { capture: true, once: true },
    );
  });
  const box = await first.boundingBox();
  if (!box) throw new Error('first asset is not visible');
  await page.mouse.move(box.x + 4, box.y + 4);
  await page.mouse.down();
  await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 3 });
  const rectangle = grid.locator('.asset-selection-rectangle');
  await expect(rectangle).toBeVisible();
  await grid.evaluate((element: HTMLElement) => {
    const pointerId = Number(element.dataset.testPointerId);
    if (!Number.isInteger(pointerId)) throw new Error('captured pointer not observed');
    element.dispatchEvent(new PointerEvent('pointercancel', { pointerId, bubbles: true }));
  });
  await expect(rectangle).toBeHidden();
  await page.mouse.up();
  await expect(page.getByText('已选择 1 项')).toBeVisible();

  await boxToggle.click();
  await first.click();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
});

test('viewer preloads adjacent items and supports keyboard navigation and image zoom', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
  await expect(page.getByText('100%')).toBeVisible();
  await expect(page.getByRole('button', { name: '进入全屏预览' })).toBeEnabled();

  await page.keyboard.press('+');
  await expect(page.getByText('125%')).toBeVisible();
  await page.getByRole('button', { name: '下一张照片' }).click();
  await expect(page.getByRole('heading', { name: 'IMG_0002.jpg' })).toBeVisible();
  await page.keyboard.press('ArrowLeft');
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
});

test('closing the viewer restores keyboard focus to the gallery heading when its opener disappears', async ({
  page,
}) => {
  const host = await installSyntheticAuthenticatedHost(page);
  let sourceUnavailable = false;
  await page.route(/\/v1\/assets\?.*/, (route) =>
    sourceUnavailable ? route.fulfill({ json: { items: [], nextCursor: null } }) : route.fallback(),
  );

  await page.goto('gallery');
  await expect(page.getByText('已连接')).toBeVisible();
  const opener = page.getByRole('button', { name: '查看 IMG_0001.jpg' });
  const openerID = assetIDs[0];
  if (!openerID) throw new Error('Synthetic gallery requires an opener');
  const openerNode = page.locator(`[data-asset-focus="${openerID}"]`);
  await expect(openerNode).toHaveCount(1);
  await opener.focus();
  await page.keyboard.press('Enter');
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();

  // Change the Host's gallery projection while keeping the open viewer's detail available.
  sourceUnavailable = true;
  host.sendEvent('assetsChanged');
  await expect(openerNode).toHaveCount(0);
  await page.keyboard.press('Escape');
  await expect(page.getByRole('dialog')).toBeHidden();

  const heading = page.getByRole('heading', { name: '全部照片', level: 2 });
  await expect(heading).toBeFocused();
  await page.keyboard.press('Tab');
  await expect(page.getByRole('searchbox', { name: '搜索文件名或相对路径' })).toBeFocused();
});

test('viewer shortcuts leave tag editing and nested deletion confirmation in control', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();

  const input = page.getByRole('textbox', { name: '为当前照片新建标签' });
  await input.fill('AB');
  await input.press('Home');
  await input.press('ArrowRight');
  await expect(input).toBeFocused();
  expect(await input.evaluate((element: HTMLInputElement) => element.selectionStart)).toBe(1);
  await page.keyboard.type('+-');
  await expect(input).toHaveValue('A+-B');
  await expect(page.getByText('100%', { exact: true })).toBeVisible();

  const deleteButton = page.getByRole('button', { name: '删除当前照片' });
  await deleteButton.click();
  const confirmation = page.getByRole('alertdialog', { name: '删除 IMG_0001.jpg？' });
  await expect(confirmation.getByRole('button', { name: '取消' })).toBeFocused();
  await page.keyboard.press('ArrowRight');
  await page.keyboard.press('ArrowLeft');
  await expect(confirmation).toBeVisible();
  await expect(page).toHaveURL(/\/assets\/[^/]+$/);

  await page.keyboard.press('Escape');
  await expect(confirmation).toBeHidden();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
  await expect(deleteButton).toBeFocused();
  await page.keyboard.press('ArrowRight');
  await expect(page.getByRole('heading', { name: 'IMG_0002.jpg' })).toBeVisible();
});

test('viewer only downloads an iCloud preview after an explicit user request', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  let startCount = 0;
  let activeOperationID: string | null = null;

  await page.route('**/v1/capabilities', (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        protocolVersion: 1,
        hostAppVersion: 'Synthetic Host',
        minimumClientProtocolVersion: 1,
        capabilities: ['assetPages', 'assetDetail', 'previews', 'cloudPreviewLifecycle'],
        listenPort: 5173,
        usesTLS: false,
        hostID: 'a90e71ec-d641-488e-a2c4-c462c13b08ff',
        certificateFingerprintSHA256: null,
      },
    }),
  );
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/preview\?.*/i, (route) =>
    route.fulfill({
      status: 409,
      contentType: 'application/json',
      json: { code: 'conflict', message: 'cloud preview required' },
    }),
  );
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/cloud-preview-requests$/i, (route) => {
    if (route.request().method() === 'GET') {
      if (activeOperationID) {
        return route.fulfill({
          status: 200,
          contentType: 'application/json',
          json: {
            operationID: activeOperationID,
            assetID: assetIDs[0],
            phase: 'downloading',
            progress: 0.42,
            message: null,
            updatedAtMs: 1_787_820_000_100,
          },
        });
      }
      return route.fulfill({
        status: 404,
        contentType: 'application/json',
        json: { code: 'notFound', message: 'cloud preview download not found' },
      });
    }
    startCount += 1;
    const body = route.request().postDataJSON() as { operationID: string };
    activeOperationID = body.operationID;
    return route.fulfill({
      status: 202,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        assetID: assetIDs[0],
        phase: 'downloading',
        progress: 0.42,
        message: null,
        updatedAtMs: 1_787_820_000_000,
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).click();
  await expect(page.getByRole('button', { name: '从 iCloud 获取预览' })).toBeVisible();
  expect(startCount).toBe(0);

  await page.getByRole('button', { name: '从 iCloud 获取预览' }).click();
  await expect(page.getByText('42%')).toBeVisible();
  expect(startCount).toBe(1);
  const accessibility = await new AxeBuilder({ page }).withTags(['wcag2a', 'wcag2aa']).analyze();
  expect(accessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-cloud-preview-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }
});

test('viewer cancels and retries an iCloud preview without leaving the current asset', async ({
  page,
}) => {
  await installSyntheticAuthenticatedHost(page);
  let startCount = 0;
  let cancelCount = 0;
  let activeOperationID: string | null = null;
  let completed = false;

  await page.route('**/v1/capabilities', (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        protocolVersion: 1,
        hostAppVersion: 'Synthetic Host',
        minimumClientProtocolVersion: 1,
        capabilities: ['assetPages', 'assetDetail', 'previews', 'cloudPreviewLifecycle'],
        listenPort: 5173,
        usesTLS: false,
        hostID: 'a90e71ec-d641-488e-a2c4-c462c13b08ff',
        certificateFingerprintSHA256: null,
      },
    }),
  );
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/preview\?.*/i, (route) =>
    completed
      ? route.fulfill({
          status: 200,
          contentType: 'image/svg+xml',
          body: '<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"><rect width="640" height="480" fill="#7194a9"/></svg>',
        })
      : route.fulfill({
          status: 409,
          contentType: 'application/json',
          json: { code: 'conflict', message: 'cloud preview required' },
        }),
  );
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/cloud-preview-requests\/cancel$/i, (route) => {
    cancelCount += 1;
    const body = route.request().postDataJSON() as { operationID: string };
    activeOperationID = null;
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        assetID: assetIDs[0],
        phase: 'cancelled',
        progress: 0.42,
        message: 'iCloud preview download cancelled',
        updatedAtMs: 1_787_820_000_100,
      },
    });
  });
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/cloud-preview-requests$/i, (route) => {
    if (route.request().method() === 'POST') {
      startCount += 1;
      activeOperationID = (route.request().postDataJSON() as { operationID: string }).operationID;
      return route.fulfill({
        status: 202,
        contentType: 'application/json',
        json: {
          operationID: activeOperationID,
          assetID: assetIDs[0],
          phase: 'downloading',
          progress: 0.42,
          message: null,
          updatedAtMs: 1_787_820_000_000,
        },
      });
    }
    if (!activeOperationID) {
      return route.fulfill({
        status: 404,
        contentType: 'application/json',
        json: { code: 'notFound', message: 'cloud preview download not found' },
      });
    }
    if (startCount === 2) completed = true;
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: activeOperationID,
        assetID: assetIDs[0],
        phase: completed ? 'completed' : 'downloading',
        progress: completed ? 1 : 0.42,
        message: completed ? 'iCloud preview downloaded' : null,
        updatedAtMs: 1_787_820_000_200,
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await page.getByRole('button', { name: '从 iCloud 获取预览' }).click();
  await expect(page.getByText('42%')).toBeVisible();
  await page.getByRole('button', { name: '取消获取 iCloud 预览' }).click();
  await expect(page.getByText('已停止获取；需要时可以重新开始。')).toBeVisible();
  expect(cancelCount).toBe(1);

  await page.getByRole('button', { name: '从 iCloud 获取预览' }).click();
  await expect(page.getByRole('img', { name: 'IMG_0001.jpg' })).toBeVisible();
  await expect(page.getByRole('heading', { name: 'IMG_0001.jpg' })).toBeVisible();
  expect(startCount).toBe(2);
});

test('viewer keeps the explicit cloud-preview flow with an older Host', async ({ page }) => {
  await installSyntheticAuthenticatedHost(page);
  let legacyRequestCount = 0;
  let completed = false;

  await page.route(/\/v1\/assets\/[0-9a-f-]+\/preview\?.*/i, (route) =>
    completed
      ? route.fulfill({
          status: 200,
          contentType: 'image/svg+xml',
          body: '<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"><rect width="640" height="480" fill="#7194a9"/></svg>',
        })
      : route.fulfill({
          status: 409,
          contentType: 'application/json',
          json: { code: 'conflict', message: 'cloud preview required' },
        }),
  );
  await page.route(/\/v1\/assets\/[0-9a-f-]+\/cloud-preview$/i, (route) => {
    legacyRequestCount += 1;
    completed = true;
    return route.fulfill({
      status: 200,
      contentType: 'image/svg+xml',
      body: '<svg xmlns="http://www.w3.org/2000/svg" width="640" height="480"><rect width="640" height="480" fill="#7194a9"/></svg>',
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await expect(page.getByRole('button', { name: '从 iCloud 获取预览' })).toBeVisible();
  expect(legacyRequestCount).toBe(0);
  await page.getByRole('button', { name: '从 iCloud 获取预览' }).click();
  await expect(page.getByRole('img', { name: 'IMG_0001.jpg' })).toBeVisible();
  expect(legacyRequestCount).toBe(1);
});

test('viewer exposes all Host pending suggestions and applies a decision in place', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  const suggestionIDs = [
    '20000000-0000-4000-8000-000000000001',
    '20000000-0000-4000-8000-000000000002',
    '20000000-0000-4000-8000-000000000003',
    '20000000-0000-4000-8000-000000000004',
    '20000000-0000-4000-8000-000000000005',
    '20000000-0000-4000-8000-000000000006',
  ];
  const suggestionNames = ['建筑', '海边', '城市', '动物', '旅行', '夜景'];
  let decisionBody: { tagID: string; assetIDs: string[]; action: string } | null = null;

  await page.route(/\/v1\/assets\/([0-9a-f-]+)$/i, (route) =>
    route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        assetID: assetIDs[0],
        sourceID,
        sourceName: 'Synthetic Library',
        fileName: 'IMG_0001.jpg',
        relativePath: '2026/Synthetic/IMG_0001.jpg',
        mediaType: 'image/jpeg',
        availability: 'available',
        contentRevision: 1,
        acceptedTagCount: 1,
        rejectedTagCount: 0,
        mediaCreatedAtMs: 1_787_820_000_000,
        mediaModifiedAtMs: 1_787_820_000_000,
        width: 1600,
        height: 1200,
        durationMs: null,
        fingerprintSizeBytes: 1024,
        favorite: {
          assetID: assetIDs[0],
          isFavorite: false,
          photosObservedValue: false,
          syncStatus: 'synced',
          lastErrorCode: null,
        },
        tags: [],
        pendingSuggestions: suggestionIDs.map((tagID, index) => ({
          tagID,
          displayName: suggestionNames[index],
          suggestionOrigin: ['featurePrint', 'standardModel', 'personalModel', 'personalAdamW'][
            index % 4
          ],
        })),
      },
    }),
  );
  await page.route('**/v1/tag-decisions/batch', (route) => {
    const body = route.request().postDataJSON() as NonNullable<typeof decisionBody> & {
      operationID: string;
    };
    decisionBody = body;
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        appliedAssetCount: 1,
        replayed: false,
        undoID: '9de47499-1ca0-4cc2-84bc-a881018e8b0c',
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await expect(page.getByRole('heading', { name: '待审 AI 建议' })).toBeVisible();
  await expect(page.getByRole('button', { name: '属于 建筑', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: '属于 夜景', exact: true })).toBeHidden();
  await page.getByRole('button', { name: '另外 1 条建议' }).click();
  await expect(page.getByRole('button', { name: '属于 夜景', exact: true })).toBeVisible();
  await expect(page.getByText('超级个人模型')).toBeVisible();
  const accessibility = await new AxeBuilder({ page }).withTags(['wcag2a', 'wcag2aa']).analyze();
  expect(accessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-pending-suggestions-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }

  await page.getByRole('button', { name: '属于 建筑', exact: true }).click();
  await expect(page.getByText('已更新 1 项标签决定。')).toBeVisible();
  expect(decisionBody).toMatchObject({
    tagID: suggestionIDs[0],
    assetIDs: [assetIDs[0]],
    action: 'accept',
  });
});

test('viewer runs Host local models for the current photo and decides personal results', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page, { extraCapabilities: ['assetLocalSuggestions'] });
  const personalTagID = '30000000-0000-4000-8000-000000000001';
  const localSuggestionRequests: { operationID: string; track: string }[] = [];
  let decisionBody: { tagID: string; assetIDs: string[]; action: string } | null = null;

  await page.route(/\/v1\/assets\/([0-9a-f-]+)\/local-suggestions$/i, async (route) => {
    const body = route.request().postDataJSON() as { operationID: string; track: string };
    localSuggestionRequests.push(body);
    await route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        assetID: assetIDs[0],
        track: body.track,
        state: 'results',
        suggestions:
          body.track === 'personal'
            ? [
                {
                  id: 'personal:pet',
                  track: 'personal',
                  tagID: personalTagID,
                  displayName: '我的猫',
                  recommendation: 'suggested',
                },
              ]
            : [
                {
                  id: 'standard:coast',
                  track: 'standard',
                  tagID: null,
                  displayName: '海岸风景',
                  recommendation: 'autoAssigned',
                },
              ],
        replayed: false,
      },
    });
  });
  await page.route('**/v1/tag-decisions/batch', (route) => {
    const body = route.request().postDataJSON() as NonNullable<typeof decisionBody> & {
      operationID: string;
    };
    decisionBody = body;
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        appliedAssetCount: 1,
        replayed: false,
        undoID: '9de47499-1ca0-4cc2-84bc-a881018e8b0c',
      },
    });
  });

  await page.goto('gallery');
  expect(
    await page.evaluate(async () => {
      const response = await fetch('/v1/capabilities');
      const payload = (await response.json()) as { capabilities: string[] };
      return payload.capabilities.includes('assetLocalSuggestions');
    }),
  ).toBe(true);
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).dblclick();
  await expect(page.getByRole('heading', { name: '当前照片模型' })).toBeVisible();
  await page.getByRole('button', { name: '运行标准场景模型' }).click();
  await expect(page.getByText('海岸风景')).toBeVisible();
  await expect(page.getByText('自动匹配')).toBeVisible();
  await page.getByRole('button', { name: '运行个人标签模型' }).click();
  await expect(page.getByText('我的猫')).toBeVisible();
  const localModelAccessibility = await new AxeBuilder({ page })
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(localModelAccessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-local-model-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }
  await page.getByRole('button', { name: '属于 我的猫', exact: true }).click();

  expect(localSuggestionRequests.map((request) => request.track)).toEqual(['standard', 'personal']);
  expect(decisionBody).toMatchObject({
    tagID: personalTagID,
    assetIDs: [assetIDs[0]],
    action: 'accept',
  });
});

test('single-photo and frozen multi-selection create and apply a tag inline', async ({
  page,
}, testInfo) => {
  await installSyntheticAuthenticatedHost(page);
  const requests: { operationID: string; name: string; assetIDs: string[] }[] = [];
  let failFirst = true;
  await page.route('**/v1/tags/create-and-apply', async (route) => {
    const body = route.request().postDataJSON() as (typeof requests)[number];
    requests.push(body);
    if (failFirst) {
      failFirst = false;
      return route.fulfill({
        status: 409,
        contentType: 'application/json',
        json: { code: 'conflict', message: '合成标签暂时冲突' },
      });
    }
    return route.fulfill({
      status: 200,
      contentType: 'application/json',
      json: {
        operationID: body.operationID,
        tagID: '40000000-0000-4000-8000-000000000001',
        displayName: body.name,
        appliedAssetCount: body.assetIDs.length,
        replayed: false,
        undoID: '9de47499-1ca0-4cc2-84bc-a881018e8b0c',
      },
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '查看 IMG_0001.jpg' }).click();
  const singleInput = page.getByRole('textbox', { name: '为当前照片新建标签' });
  await singleInput.fill('胶片感');
  await singleInput.press('Enter');
  await expect(page.getByText('合成标签暂时冲突')).toBeVisible();
  await singleInput.press('Enter');
  await expect(page.getByText('已新增标签“胶片感”并应用到 1 项。')).toBeVisible();
  await expect(singleInput).toHaveValue('');
  await expect(singleInput).toBeFocused();
  expect(requests[0]?.operationID).toBe(requests[1]?.operationID);
  expect(requests[1]?.assetIDs).toEqual([assetIDs[0]]);

  await page.getByRole('button', { name: '关闭消息' }).click();
  await page.getByRole('button', { name: '关闭照片详情' }).click();
  await expect(page.getByRole('dialog')).toBeHidden();
  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  await page.getByRole('button', { name: '选择 IMG_0002.jpg' }).click({ modifiers: ['Shift'] });
  const selectionInput = page.getByRole('textbox', { name: '为已选照片新建标签' });
  await selectionInput.fill('周末散步');
  const inlineTagAccessibility = await new AxeBuilder({ page })
    .withTags(['wcag2a', 'wcag2aa'])
    .analyze();
  expect(inlineTagAccessibility.violations).toEqual([]);
  if (process.env.IMAGEALL_CAPTURE_EVIDENCE === '1') {
    await page.screenshot({
      path: `../docs/web-companion-refactor/evidence/gallery/imageall-react-inline-tag-${testInfo.project.name}.png`,
      animations: 'disabled',
    });
  }
  await selectionInput.press('Enter');
  await expect(page.getByText('已新增标签“周末散步”并应用到 2 项。')).toBeVisible();
  await expect(page.getByText('已选择 2 项')).toBeVisible();
  await expect(selectionInput).toBeFocused();
  expect(requests[2]?.assetIDs).toEqual([assetIDs[0], assetIDs[1]]);
  expect(requests[2]?.operationID).not.toBe(requests[1]?.operationID);
});
