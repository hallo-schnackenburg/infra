// Die Seiten von dev antworten: die Clients, der Editor mit seinem Worker, die Anmeldung.
import { expect, test } from '@playwright/test'
import { SITES } from '../support.js'

test.describe('Erreichbarkeit', () => {
  for (const [name, url] of Object.entries({ Fotos: SITES.fotos, News: SITES.news, Kalender: SITES.kalender, Website: SITES.website, Anmeldung: SITES.id })) {
    test(`${name} antwortet`, async ({ request }) => {
      expect((await request.get(`${url}/?${Date.now()}`)).status()).toBe(200)
    })
  }

  test('Der Editor und der api-Worker antworten', async ({ request }) => {
    expect(await (await request.get(`${SITES.editor}/api/health`)).json()).toEqual({ editor: true, api: true })
  })
})
