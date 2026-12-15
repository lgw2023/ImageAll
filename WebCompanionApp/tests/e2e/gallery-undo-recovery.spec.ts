import { expect, test, type Page, type Route } from '@playwright/test';

import { assetIDs, installSyntheticAuthenticatedHost, sourceID, tagIDs } from './syntheticHost';

type Decision = 'unknown' | 'accepted' | 'rejected';
type UndoRequest = { undoID: string; operationID: string };

async function confirmSyntheticTag(
  page: Page,
  replyToUndo: (
    route: Route,
    request: UndoRequest,
    attempt: number,
    setDecision: (decision: Decision) => void,
  ) => Promise<void>,
) {
  await installSyntheticAuthenticatedHost(page);
  let hostDecision: Decision = 'unknown';
  const tagWrites: { tagID: string; assetIDs: string[]; action: string }[] = [];
  const undoRequests: UndoRequest[] = [];

  await page.route('**/v1/tags/selection', (route) => {
    const request = route.request().postDataJSON() as { tagIDs: string[]; assetIDs: string[] };
    return route.fulfill({
      json: request.tagIDs.map((tagID) => {
        const decisions = request.assetIDs.map((assetID) =>
          tagID === tagIDs[0] && assetID === assetIDs[0] ? hostDecision : 'unknown',
        );
        return {
          tagID,
          acceptedCount: decisions.filter((decision) => decision === 'accepted').length,
          rejectedCount: decisions.filter((decision) => decision === 'rejected').length,
          unknownCount: decisions.filter((decision) => decision === 'unknown').length,
        };
      }),
    });
  });
  await page.route('**/v1/tag-decisions/batch', (route) => {
    tagWrites.push(route.request().postDataJSON() as (typeof tagWrites)[number]);
    hostDecision = 'accepted';
    return route.fallback();
  });
  await page.route('**/v1/tag-decisions/undo', (route) => {
    const request = route.request().postDataJSON() as UndoRequest;
    undoRequests.push(request);
    return replyToUndo(route, request, undoRequests.length, (decision) => {
      hostDecision = decision;
    });
  });

  await page.goto('gallery');
  await page.getByRole('button', { name: '选择 IMG_0001.jpg' }).click();
  const selection = page.getByRole('region', { name: '批量选择操作' });
  await expect(selection.getByText('确认 0 · 拒绝 0 · 未决定 1')).toBeVisible();
  await selection.getByRole('button', { name: '确认标签' }).click();
  await expect(page.getByText('已更新 1 项标签决定。')).toBeVisible();
  await expect(selection.getByText('确认 1 · 拒绝 0 · 未决定 0')).toBeVisible();
  expect(tagWrites).toHaveLength(1);
  expect(tagWrites[0]).toMatchObject({
    tagID: tagIDs[0],
    assetIDs: [assetIDs[0]],
    action: 'accept',
  });
  return {
    summary: selection,
    undo: page.getByRole('button', { name: '撤销', exact: true }),
    tagWrites,
    undoRequests,
  };
}

test('gallery undo conflict retires the action and refreshes the authoritative tag decision', async ({
  page,
}) => {
  const conflictMessage = '这批标签已被其他操作更改，没有撤销任何一项。';
  const fixture = await confirmSyntheticTag(
    page,
    async (route, _request, _attempt, setDecision) => {
      // Another client has a newer decision by the time the Host compares versions.
      setDecision('rejected');
      await route.fulfill({ status: 409, json: { code: 'conflict', message: conflictMessage } });
    },
  );

  await fixture.undo.click();
  await expect(page.getByText(`未撤销：${conflictMessage}`, { exact: true })).toBeVisible();
  await expect(fixture.undo).toHaveCount(0);
  await expect(fixture.summary.getByText('确认 0 · 拒绝 1 · 未决定 0')).toBeVisible();
  await expect(fixture.summary.getByText('确认 1 · 拒绝 0 · 未决定 0')).toHaveCount(0);
  await expect(page.getByText(/已撤销并恢复/)).toHaveCount(0);
  expect(fixture.tagWrites).toHaveLength(1);
  expect(fixture.undoRequests).toHaveLength(1);
  expect(fixture.undoRequests[0]?.undoID).toBe(sourceID);
});

test('gallery undo lost receipt waits for a manual retry of the same operation', async ({
  page,
}) => {
  const fixture = await confirmSyntheticTag(page, async (route, request, attempt, setDecision) => {
    if (attempt === 1) {
      // The simulated Host commits the undo but its response never reaches this client.
      setDecision('unknown');
      await route.abort('failed');
      return;
    }
    await route.fulfill({
      json: { operationID: request.operationID, restoredAssetCount: 1, replayed: true },
    });
  });

  await fixture.undo.click();
  await expect(page.getByText(/Mac 未确认撤销结果.*重试将沿用原请求编号/)).toBeVisible();
  await expect(fixture.undo).toBeEnabled();
  await expect(page.getByText(/已撤销并恢复/)).toHaveCount(0);
  expect(fixture.undoRequests).toHaveLength(1);
  expect(fixture.undoRequests[0]?.operationID).toMatch(
    /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i,
  );
  expect(fixture.undoRequests[0]?.undoID).toBe(sourceID);

  await fixture.undo.click();
  await expect(page.getByText('已撤销并恢复 1 项。', { exact: true })).toBeVisible();
  await expect(fixture.undo).toHaveCount(0);
  await expect(fixture.summary.getByText('确认 0 · 拒绝 0 · 未决定 1')).toBeVisible();
  expect(fixture.tagWrites).toHaveLength(1);
  expect(fixture.undoRequests).toHaveLength(2);
  expect(fixture.undoRequests[1]).toEqual(fixture.undoRequests[0]);
});
