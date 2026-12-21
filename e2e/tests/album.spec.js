// Hochladen über den Link eines Albums, ohne Konto (/hochladen/#<link>): ins Album „Tests“ von database-dev, das bin/infra apply anlegt. Der Browser
// der Tests hat eine feste Kennung für seine Uploads, so nimmt jeder Lauf auch heraus, was ein abgebrochener zurückgelassen hat.
import { expect, test } from '@playwright/test'
import { BATCH, PERSON_PAGE, SITES, TEST_ALBUM, albumApi, albumToken, emptyAlbum, freshPicture, mine, removeAll } from '../support.js'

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

  test('Die Seite zum Hochladen zeigt sofort ihr Gerüst und steht danach an derselben Stelle', async ({ page }) => {
    // The answer about the album is held back, so the page before it can be looked at.
    let release
    const held = new Promise((resolve) => (release = resolve))
    await page.route('**/photos/album/info', async (route) => {
      await held
      await route.continue()
    })
    await page.goto(`/hochladen/#${albumToken()}`)
    const stand = page.locator('#upload .button.skeleton')
    await expect(stand).toBeVisible()
    await expect(page.locator('#upload h1 .line')).toBeVisible()
    const before = await stand.boundingBox()
    release()
    await expect(page.getByRole('heading', { level: 1 })).toHaveText(TEST_ALBUM.name)
    const after = await page.locator('#upload label.button').boundingBox()
    expect(after).toEqual(before)
  })

  test('Ein falscher Link wird abgelehnt', async ({ page }) => {
    await page.goto('/hochladen/#tests-zzzz')
    await expect(page.getByText('Der Link ist leider ungültig.')).toBeVisible()
  })
})

// Signed in as the account of the tests: what it uploads by the link is its own, and the site names it as the one who took the picture.
test.describe('Album-Link angemeldet', () => {
  test.beforeEach(async ({ request }) => removeAll(request))
  test.afterEach(async ({ request }) => removeAll(request))

  test('Nach dem Build nennt die Seite eines über den Link hochgeladenen Fotos das Konto als Urheber, mit einem Link auf seine Seite @build', async ({ page }) => {
    test.setTimeout(25 * 60_000)
    await page.goto(`/hochladen/#${albumToken()}`)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText(TEST_ALBUM.name)
    await page.locator('input[type=file]').setInputFiles(await freshPicture(page, 'Urheber.jpg'))
    await page.getByRole('button', { name: 'Ja, genau' }).click()
    const tile = page.locator('li.tile[data-id]')
    await expect(tile).toHaveCount(1, { timeout: 45_000 })
    const id = await tile.getAttribute('data-id')
    expect((await mine(page.request)).map((p) => p.id)).toContain(id)

    // The page of the album appears with the build; the picture has its own page under it.
    const album = `${SITES.fotos}/album/${TEST_ALBUM.name.toLowerCase()}/`
    await expect
      .poll(async () => (await page.request.get(`${album}?${Date.now()}`)).text(), { timeout: 20 * 60_000, intervals: [30_000] })
      .toContain(`data-id="${id}"`)
    const html = await (await page.request.get(`${album}?${Date.now()}`)).text()
    const own = new RegExp(`data-id="${id}"[^>]*>\\s*<a href="([^"]+)"`).exec(html)
    expect(own?.[1]).toMatch(/^\/album\/tests\/.+-[0-9a-z]{6}\/$/)
    await page.goto(own[1])
    const maker = page.locator('dt', { hasText: /^Foto$/ }).locator('xpath=following-sibling::dd[1]').getByRole('link')
    await expect(maker).toHaveText('Testkonto')
    await expect(maker).toHaveAttribute('href', PERSON_PAGE)
  })
})
