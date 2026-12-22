// Die eigenen Fotos einer Person auf fotos.test: hochladen, ändern, löschen. Was die Person tut, steht in ihrem Browser sofort da, auf jeder Seite,
// ohne auf den Build zu warten (CLAUDE.md: "Changes by the signed-in person show at once").
import { expect, test } from '@playwright/test'
import { PERSON_PAGE, SITES, api, freshPicture, mine, removeAll } from '../support.js'

/** Lädt ein neues Foto über die eigene Seite hoch und gibt seine id zurück. */
async function upload(page, title) {
  await page.goto(PERSON_PAGE)
  const file = await freshPicture(page, `${title}.jpg`)
  await page.getByText('Fotos hinzufügen').waitFor()
  const before = new Set((await mine(page.request)).map((p) => p.id))
  await page.locator('input[type=file]').setInputFiles(file)
  await page.getByPlaceholder('Titel').fill(title)
  await page.getByRole('button', { name: 'Foto hochladen' }).click()
  await page.getByRole('button', { name: 'Ja, genau' }).click()
  // The panel goes when everything is up; the new picture is the one the Worker did not know before.
  await expect(page.getByRole('button', { name: 'Foto hochladen' })).toHaveCount(0, { timeout: 45_000 })
  // Its list may show the state before the upload for a moment (GitHub answers late); the page has the picture at once.
  let id
  await expect.poll(async () => (id = (await mine(page.request)).map((p) => p.id).find((known) => !before.has(known))), { timeout: 20_000 }).toBeTruthy()
  await expect(page.locator(`ul.rows > li[data-id="${id}"]`)).toBeVisible()
  return { id, file }
}

test.describe('Eigene Fotos', () => {
  // Every scenario starts without pictures of the account.
  test.beforeEach(async ({ request }) => removeAll(request))

  test('Eine angemeldete Person sieht auf ihrer Seite, dass sie Fotos hinzufügen kann', async ({ page }) => {
    await page.goto(PERSON_PAGE)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Testkonto')
    await expect(page.getByText('Fotos hinzufügen')).toBeVisible()
  })

  test('Ein hochgeladenes Foto steht sofort auf der eigenen Seite, gehört der Person und liegt in ihrem eigenen Ordner', async ({ page }) => {
    const { id } = await upload(page, 'Hafen am Abend')
    await expect(page.locator('.subtitle')).toContainText('Foto')
    const picture = (await mine(page.request)).find((p) => p.id === id)
    expect(picture?.title).toBe('Hafen am Abend')
    expect(picture.preview).toMatch(/^files\/[0-9a-hjkmnp-tv-z]{26}\/[0-9a-f]{64}\//)
    // Auch nach dem Neuladen, aus dem Speicher des Browsers und vom Worker.
    await page.reload()
    await expect(page.locator(`ul.rows > li[data-id="${id}"]`)).toBeVisible()
  })

  test('Dasselbe Foto ein zweites Mal wird abgelehnt', async ({ page }) => {
    const { file } = await upload(page, 'Einmal')
    await page.locator('input[type=file]').setInputFiles(file)
    await expect(page.getByRole('status')).toHaveText('„Einmal.jpg“: schon hochgeladen.')
    await expect(page.getByRole('button', { name: 'Foto hochladen' })).toHaveCount(0)
  })

  test('Ein geänderter Titel steht sofort da, auch nach dem Neuladen', async ({ page }) => {
    const { id } = await upload(page, 'Alter Titel')
    await page.locator(`ul.rows > li[data-id="${id}"] a`).click()
    // The buttons are there before the script of the page is (photo-early.js shows them at once): the first click may come too early.
    await expect(async () => {
      await page.getByRole('button', { name: 'Bearbeiten' }).click()
      await expect(page.getByPlaceholder('Titel')).toBeVisible({ timeout: 1000 })
    }).toPass()
    await page.getByPlaceholder('Titel').fill('Neuer Titel')
    await page.getByRole('button', { name: 'Speichern' }).click()
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Neuer Titel')
    await page.reload()
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Neuer Titel')
    expect((await mine(page.request)).find((p) => p.id === id)?.title).toBe('Neuer Titel')
  })

  test('Ein gelöschtes Foto ist sofort überall weg, und seine Dateien sind aus dem Speicher entfernt', async ({ page }) => {
    const { id } = await upload(page, 'Zum Löschen')
    const preview = (await mine(page.request)).find((p) => p.id === id).preview
    const files = await page.locator('#person').getAttribute('data-files')
    expect((await page.request.get(`${files}/${preview}`)).status()).toBe(200)

    await page.locator(`ul.rows > li[data-id="${id}"] a`).click()
    await expect(async () => {
      await page.getByRole('button', { name: 'Foto löschen' }).click()
      await expect(page.getByRole('button', { name: 'Ja, löschen' })).toBeVisible({ timeout: 1000 })
    }).toPass()
    await page.getByRole('button', { name: 'Ja, löschen' }).click()
    await expect(page).toHaveURL(new RegExp(`${PERSON_PAGE.replace(/[~/]/g, '\\$&')}$`))
    await expect(page.locator(`ul.rows > li[data-id="${id}"]`)).toHaveCount(0)
    await page.goto(`/foto/#${id}`)
    await expect(page.getByRole('button', { name: 'Foto löschen' })).toBeHidden()

    // The page passes the removal on to the Worker when the next page opens (removals.js), without waiting for it.
    await expect.poll(async () => (await mine(page.request)).some((p) => p.id === id), { timeout: 30_000 }).toBe(false)
    await expect.poll(async () => (await page.request.get(`${files}/${preview}?${Date.now()}`)).status(), { timeout: 30_000 }).not.toBe(200)
  })

  test('Nach dem Build steht ein Foto auf der Seite der Person und hat eine eigene Seite @build', async ({ page }) => {
    test.setTimeout(25 * 60_000)
    const { id } = await upload(page, 'Nach dem Build')
    await expect
      .poll(async () => (await page.request.get(`${SITES.fotos}${PERSON_PAGE}?${Date.now()}`)).text(), { timeout: 20 * 60_000, intervals: [30_000] })
      .toContain(`data-id="${id}"`)
    const html = await (await page.request.get(`${SITES.fotos}${PERSON_PAGE}?${Date.now()}`)).text()
    const own = new RegExp(`href="(${PERSON_PAGE}[^"]+)"[^>]*>\\s*<img[^>]*>|data-id="${id}"[^>]*>\\s*<a href="([^"]+)"`).exec(html)
    const link = own?.[1] ?? own?.[2]
    expect(link).toMatch(new RegExp(`^${PERSON_PAGE.replace(/[~/]/g, '\\$&')}nach-dem-build-`))
    await page.goto(link)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Nach dem Build')
    await api(page.request, 'DELETE', `/photos/pictures/${id}`)
  })
})
