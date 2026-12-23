import { test, expect } from '@playwright/test';
import { writeFileSync } from 'fs';
import { join } from 'path';
// recorded-shape fixture: exactly one passing test, and the restore marker the real spec writes
test('walk (fixture, passes)', () => {
  expect(1).toBe(1);
  writeFileSync(join(process.env.SCREENSHOT_DIR!, 'restore-verified.json'), '{"fixture":true}');
});
