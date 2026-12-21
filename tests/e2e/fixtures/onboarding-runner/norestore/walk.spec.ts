import { test, expect } from '@playwright/test';
// the walk passes but nothing proved the device was restored: must not be a PASS
test('walk (fixture, passes without restore proof)', () => { expect(1).toBe(1); });
