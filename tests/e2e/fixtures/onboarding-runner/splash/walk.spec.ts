import { test, expect } from '@playwright/test';
import { writeFileSync } from 'fs';
import { join } from 'path';
import { waitForDashboard } from '../../../helpers/onboarding-walk';
// the walk "completes" and the restore is verified, but the browser stays on the loading splash:
// the REAL dashboard wait of the live spec must fail it (2026-12-22: a splash screenshot was a PASS)
test('walk (fixture, stays on the splash)', async ({ page }) => {
  await page.setContent('<div id="ha-launch-screen" style="width:300px;height:200px">Wird geladen ...</div><home-assistant></home-assistant>');
  const d = await waitForDashboard(page, 3000);
  writeFileSync(join(process.env.SCREENSHOT_DIR!, 'restore-verified.json'), '{"fixture":true}');
  expect(d.problems, 'dashboard not rendered').toEqual([]);
});
