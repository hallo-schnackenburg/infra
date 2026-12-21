// Hochladen über den Link eines Albums, ohne Konto (/hochladen/#<link>): ins Album „Tests“ von database-dev, das bin/infra apply anlegt. Der Browser
// der Tests hat eine feste Kennung für seine Uploads, so nimmt jeder Lauf auch heraus, was ein abgebrochener zurückgelassen hat.
import { expect, test } from '@playwright/test'
import { BATCH, TEST_ALBUM, albumApi, albumToken, emptyAlbum, freshPicture } from '../support.js'

test.describe('Album-Link', () => {
  test.use({ storageState: { cookies: [], origins: [] } })

  test.beforeEach(async ({ page, request }) => {
    await emptyAlbum(request)
    await page.addInitScript((batch) => localStorage.setItem('photos-batch', batch), BATCH)
  })
  test.afterEach(async ({ request }) => emptyAlbum(request))

  test('Wer den Link eines Albums hat, lädt ohne Konto ein Foto hoch, sieht es auch nach dem Neuladen und nimmt es wieder heraus', async ({ page, request }) => {
    await page.goto(`/hochladen/#${albumToken()}`)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText(TEST_ALBUM.name)
    await page.locator('input[type=file]').setInputFiles(await freshPicture(page, 'Album.jpg'))
    await page.getByRole('button', { name: 'Ja, genau' }).click()
    const tile = page.locator('li.tile[data-id]')
    await expect(tile).toHaveCount(1, { timeout: 45_000 })
    await expect(page.locator('.tiles-foot')).toContainText('1 Foto')
    await expect(page.getByRole('link', { name: 'Anmelden und diese Fotos als meine Fotos speichern' })).toBeVisible()
    const id = await tile.getAttribute('data-id')
    expect((await albumApi(request, 'mine')).pictures.map((p) => p.id)).toEqual([id])

    await page.reload()
    await expect(page.locator(`li.tile[data-id="${id}"]`)).toBeVisible()
    await page.locator(`li.tile[data-id="${id}"] button.remove`).click()
    await page.getByRole('button', { name: 'Ja, entfernen' }).click()
    await expect(page.locator('li.tile')).toHaveCount(0)
    expect((await albumApi(request, 'mine')).pictures).toEqual([])
  })

  test('Ein falscher Link wird abgelehnt', async ({ page }) => {
    await page.goto('/hochladen/#tests-zzzz')
    await expect(page.getByText('Der Link ist leider ungültig.')).toBeVisible()
  })
})
