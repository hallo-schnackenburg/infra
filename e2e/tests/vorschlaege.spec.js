// Vorschläge für den Kalender und die Neuigkeiten: eine angemeldete Person schickt einen Termin oder eine Neuigkeit, daraus wird eine Fassung (Branch
// und Pull Request) in database-test, die die Redaktion prüft. Der Test schließt die Fassung danach selbst, wie eine Redaktion, die sie ablehnt.
import { expect, test } from '@playwright/test'
import { SITES, closeSuggestion, closeSuggestions, openSuggestions, suggestionFiles } from '../support.js'

/** The Fassung that a suggestion with this title made (the Worker answers before GitHub lists it everywhere). */
async function suggestionOf(title) {
  let found
  await expect.poll(async () => {
    for (const pull of await openSuggestions()) {
      const files = await suggestionFiles(pull)
      if (files.some((file) => file.text.includes(title))) found = { pull, files }
    }
    return !!found
  }, { timeout: 30_000 }).toBe(true)
  return found
}

test.describe('Vorschläge', () => {
  test.beforeEach(async () => closeSuggestions())
  test.afterEach(async () => closeSuggestions())

  test('Eine angemeldete Person schlägt einen Termin vor, daraus wird eine Fassung für die Redaktion', async ({ page }) => {
    const title = `Probe ${Date.now()}`
    await page.goto(`${SITES.kalender}/vorschlagen/`)
    await expect(page.locator('nav.account')).toContainText('Abmelden')
    await page.getByLabel('Titel').fill(title)
    await page.locator('#start-day').fill('2027-06-01')
    await page.locator('#start-time').fill('18:00')
    await page.getByLabel('Beschreibung').fill('Ein Termin der Tests.')
    await page.getByRole('button', { name: 'Senden' }).click()
    await expect(page).toHaveURL(`${SITES.kalender}/ok/`)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Vielen Dank!')

    const { pull, files } = await suggestionOf(title)
    expect(pull.head.ref).toMatch(/^submission\/id-[0-9a-z]{26}\/probe-/)
    const event = files.find((file) => file.text.includes(title))
    expect(event.text).toMatch(/type: "?event"?\n/)
    expect(event.text).toMatch(/start: ["']?2027-06-01T18:00/)
    await closeSuggestion(pull)
  })

  test('Eine angemeldete Person schlägt eine Neuigkeit vor, daraus wird eine Fassung für die Redaktion', async ({ page }) => {
    const title = `Probe ${Date.now()}`
    await page.goto(`${SITES.news}/vorschlagen/`)
    await expect(page.locator('nav.account')).toContainText('Abmelden')
    await page.getByLabel('Titel').fill(title)
    await page.getByLabel('Text').fill('Eine Neuigkeit der Tests.')
    await page.getByRole('button', { name: 'Senden' }).click()
    await expect(page).toHaveURL(`${SITES.news}/ok/`)
    await expect(page.getByRole('heading', { level: 1 })).toHaveText('Vielen Dank!')

    const { pull, files } = await suggestionOf(title)
    const news = files.find((file) => file.text.includes(title))
    expect(news.text).toContain('Eine Neuigkeit der Tests.')
    // Personen legt nur das Team an: das Konto wird weder Person noch Autor.
    expect(files.some((file) => /type: "?person/.test(file.text))).toBe(false)
    expect(news.text).not.toContain('authors')
    await closeSuggestion(pull)
  })
})
