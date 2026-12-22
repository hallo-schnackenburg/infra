// Die Seiten antworten: die Clients, der Editor mit seinem Worker, die Anmeldung. Nur gelesen, auch auf dev und in production.
import { expect, test } from '@playwright/test'
import { DEV, PRODUCTION, SITES } from '../support.js'

const NAMES = { fotos: 'Fotos', news: 'News', kalender: 'Kalender', website: 'Website', id: 'Anmeldung' }

test.describe('Erreichbarkeit', () => {
  for (const [where, sites] of Object.entries({ test: SITES, dev: DEV, production: PRODUCTION })) {
    for (const [site, name] of Object.entries(NAMES)) {
      test(`${name} antwortet (${where})`, async ({ request }) => {
        expect((await request.get(`${sites[site]}/?${Date.now()}`)).status()).toBe(200)
      })
    }

    test(`Der Editor und der api-Worker antworten (${where})`, async ({ request }) => {
      expect(await (await request.get(`${sites.editor}/api/health`)).json()).toEqual({ editor: true, api: true })
    })
  }
})
