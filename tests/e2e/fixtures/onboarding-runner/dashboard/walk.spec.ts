import { test, expect } from '@playwright/test';
import { writeFileSync } from 'fs';
import { join } from 'path';
import { waitForDashboard } from '../../../helpers/onboarding-walk';
// a rendered resident dashboard: room tab, heating-plan card, no splash, non-admin
test('walk (fixture, rendered dashboard)', async ({ page }) => {
  await page.setContent(`<div id="ha-launch-screen" style="display:none">x</div><home-assistant></home-assistant><script>
    customElements.define('ga-heating-card', class extends HTMLElement { connectedCallback() { this.style.display='block'; this.style.height='200px'; this.style.width='300px'; this.textContent='Heizplan'; } });
    const ha = document.querySelector('home-assistant'); ha.attachShadow({mode:'open'}).innerHTML = '<ha-tab>Office</ha-tab><ga-heating-card></ga-heating-card>';
    ha.hass = { user: { is_admin: false } };</script>`);
  const d = await waitForDashboard(page, 3000);
  writeFileSync(join(process.env.SCREENSHOT_DIR!, 'restore-verified.json'), '{"fixture":true}');
  expect(d.problems, 'dashboard not rendered').toEqual([]);
});
