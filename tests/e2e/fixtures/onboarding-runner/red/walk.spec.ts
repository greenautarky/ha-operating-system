import { test, expect } from '@playwright/test';
// a deliberately broken spec: the walk "completes" but the status says it did not
test('walk (fixture, broken)', () => { expect({ completed: false }.completed, 'wizard did not complete').toBe(true); });
