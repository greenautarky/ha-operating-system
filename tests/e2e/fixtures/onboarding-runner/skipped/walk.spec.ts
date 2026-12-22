import { test } from '@playwright/test';
// opt-in missing: the walk is skipped. A skip is not a pass.
test.skip(true, 'ONBOARDING_WALK not set');
test('walk (fixture, skipped)', () => {});
