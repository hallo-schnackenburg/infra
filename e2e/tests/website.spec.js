// Die Website: Beiträge und Einträge behalten ihre Adresse über einen neuen Namen hinaus.
import { expect, test } from '@playwright/test'
import { SITES } from '../support.js'

test.describe('Website', () => {
  test('Die alte Adresse eines umbenannten Eintrags führt zur neuen', async ({ page, request }) => {
    const addresses = Object.values(await (await request.get(`${SITES.website}/addresses.json?${Date.now()}`)).json())
    const now = addresses.find((address) => address.startsWith('/verzeichnis/orte/'))
    const before = now.replace(/[^/]+(-[0-9a-z]{6}\/)$/, 'frueherer-name$1')
    expect(before).not.toBe(now)
    await page.goto(`${SITES.website}${before}`)
    await expect(page).toHaveURL(`${SITES.website}${now}`)
    await expect(page.getByRole('heading', { level: 1 })).not.toHaveText('Seite nicht gefunden')
  })

  test('Eine Adresse, die es nie gab, zeigt „Seite nicht gefunden"', async ({ page }) => {
    await page.goto(`${SITES.website}/verzeichnis/orte/gibt-es-nicht-zzzzzz/`)
    await expect(page.getByRole('heading', { level: 1, name: 'Seite nicht gefunden' })).toBeVisible()
  })
})
