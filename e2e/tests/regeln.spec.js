// Rules of CLAUDE.md that can be seen from outside: who counts page views, what search engines may index, what exists only on test.
// Only reads, on dev and in production too.
import { expect, test } from '@playwright/test'
import { DEV, PRODUCTION, SITES } from '../support.js'

const CLIENTS = { Fotos: 'fotos', News: 'news', Kalender: 'kalender', Website: 'website' }
const ALL = { ...CLIENTS, Anmeldung: 'id', Editor: 'editor' }
const COLOURS = [['test', SITES, 'rotes', '#c8372d'], ['dev', DEV, 'gelbes', '#e0a100'], ['production', PRODUCTION, 'grünes', '#94b539']]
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
  for (const [where, sites, colour, hex] of COLOURS) {
    for (const [name, site] of Object.entries(ALL)) {
      test(`${name} hat ein ${colour} Icon im Tab (${where})`, async ({ request }) => {
        expect(await iconColour(request, sites[site])).toBe(hex)
      })
    }
  }

  for (const [name, site] of Object.entries(CLIENTS)) {
    test(`${name} zählt in production die Aufrufe der Seiten`, async ({ request }) => {
      expect((await html(request, PRODUCTION[site])).text).toContain(BEACON)
    })
  }

  for (const [where, sites] of [['test', SITES], ['dev', DEV]]) {
    for (const [name, site] of Object.entries(CLIENTS)) {
      test(`${name} zählt nichts und ist nicht für Suchmaschinen (${where})`, async ({ request }) => {
        const page = await html(request, sites[site])
        expect(page.text).not.toContain(BEACON)
        expect(noindex(page)).toBe(true)
      })
    }
  }

  test('Die Seite zum Hochladen zählt auch in production nichts, denn ihr Geheimnis steht in der Adresse', async ({ request }) => {
    const page = await html(request, `${PRODUCTION.fotos}/hochladen/`)
    expect(page.text).not.toContain(BEACON)
    expect(noindex(page)).toBe(true)
  })

  test('Die neue Website ist auch in production noch nicht für Suchmaschinen', async ({ request }) => {
    expect(noindex(await html(request, PRODUCTION.website))).toBe(true)
  })

  test('Die Fotos in production sind für Suchmaschinen', async ({ request }) => {
    expect(noindex(await html(request, PRODUCTION.fotos))).toBe(false)
  })

  for (const [where, sites] of [['dev', DEV], ['production', PRODUCTION]]) {
    test(`Die Anmeldung für die Tests gibt es nicht (${where})`, async ({ request }) => {
      const answer = await request.post(`${sites.id}/test-login`, { form: { password: 'x' }, maxRedirects: 0 })
      expect(answer.status()).toBe(404)
    })
  }

  test('Eine Adresse, die es nicht gibt, bekommt die eigene Seite „Seite nicht gefunden“ mit dem Status 404', async ({ page }) => {
    const response = await page.goto(`${SITES.fotos}/gibt-es-nicht-${Date.now()}/`)
    expect(response.status()).toBe(404)
    await expect(page.getByRole('heading', { name: 'Seite nicht gefunden' })).toBeVisible()
  })

  test('Jede Person mit einem Namen hat eine gebaute Seite, auch ohne Fotos', async ({ request }) => {
    expect((await request.get(`${SITES.fotos}/~/testkonto/?${Date.now()}`)).status()).toBe(200)
  })
})
