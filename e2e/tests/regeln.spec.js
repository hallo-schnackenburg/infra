// Rules of CLAUDE.md that can be seen from outside: who counts page views, what search engines may index, what exists only on dev.
// Only reads, also of production.
import { expect, test } from '@playwright/test'
import { SITES } from '../support.js'

const PRODUCTION = {
  Fotos: 'https://fotos.schnackenburg.de',
  News: 'https://news.schnackenburg.de',
  Kalender: 'https://kalender.schnackenburg.de',
  Website: 'https://neu.schnackenburg.de',
}
const DEV = { Fotos: SITES.fotos, News: SITES.news, Kalender: SITES.kalender, Website: SITES.website }
const BEACON = 'static.cloudflareinsights.com/beacon'

const html = async (request, url) => {
  const response = await request.get(`${url}${url.includes('?') ? '&' : '?'}${Date.now()}`)
  expect(response.status()).toBe(200)
  return { text: await response.text(), headers: response.headers() }
}
const noindex = ({ text, headers }) => /<meta name="robots" content="noindex/.test(text) || /noindex/.test(headers['x-robots-tag'] ?? '')

/** The colour of the icon a page has in the tab. */
const iconColour = async (request, url) => {
  const href = /<link rel="icon"[^>]*href="([^"]+)"/.exec((await html(request, url)).text)?.[1]
  expect(href, 'the page names an icon').toBeTruthy()
  return /<rect[^>]*fill="(#\w+)"/.exec(await (await request.get(new URL(href, url).href)).text())?.[1]
}

test.describe('Regeln', () => {
  for (const [name, url] of Object.entries({ ...DEV, Anmeldung: SITES.id, Editor: SITES.editor })) {
    test(`${name} hat auf dev ein gelbes Icon im Tab`, async ({ request }) => {
      expect(await iconColour(request, url)).toBe('#e0a100')
    })
  }

  for (const [name, url] of Object.entries({ ...PRODUCTION, Anmeldung: 'https://id.schnackenburg.de' })) {
    test(`${name} hat in production ein grünes Icon im Tab`, async ({ request }) => {
      expect(await iconColour(request, url)).toBe('#94b539')
    })
  }

  for (const [name, url] of Object.entries(PRODUCTION)) {
    test(`${name} zählt in production die Aufrufe der Seiten`, async ({ request }) => {
      expect((await html(request, url)).text).toContain(BEACON)
    })
  }

  for (const [name, url] of Object.entries(DEV)) {
    test(`${name} zählt auf dev nichts und ist nicht für Suchmaschinen`, async ({ request }) => {
      const page = await html(request, url)
      expect(page.text).not.toContain(BEACON)
      expect(noindex(page)).toBe(true)
    })
  }

  test('Die Seite zum Hochladen zählt auch in production nichts, denn ihr Geheimnis steht in der Adresse', async ({ request }) => {
    const page = await html(request, `${PRODUCTION.Fotos}/hochladen/`)
    expect(page.text).not.toContain(BEACON)
    expect(noindex(page)).toBe(true)
  })

  test('Die neue Website ist auch in production noch nicht für Suchmaschinen', async ({ request }) => {
    expect(noindex(await html(request, PRODUCTION.Website))).toBe(true)
  })

  test('Die Fotos in production sind für Suchmaschinen', async ({ request }) => {
    expect(noindex(await html(request, PRODUCTION.Fotos))).toBe(false)
  })

  test('Die Anmeldung für die Tests gibt es nur auf dev', async ({ request }) => {
    const answer = await request.post('https://id.schnackenburg.de/test-login', { form: { password: 'x' }, maxRedirects: 0 })
    expect(answer.status()).toBe(404)
  })

  test('Eine Adresse, die es nicht gibt, bekommt die eigene Seite „Seite nicht gefunden“ mit dem Status 404', async ({ page }) => {
    const response = await page.goto(`${SITES.fotos}/gibt-es-nicht-${Date.now()}/`)
    expect(response.status()).toBe(404)
    await expect(page.getByRole('heading', { name: 'Seite nicht gefunden' })).toBeVisible()
  })

  test('Jede Person mit einem Namen hat eine gebaute Seite, auch ohne Fotos', async ({ request }) => {
    expect((await request.get(`${SITES.fotos}/~/testkonto/?${Date.now()}`)).status()).toBe(200)
  })
})
