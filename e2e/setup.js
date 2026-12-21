// Before the scenarios: the account of the tests signs in (its cookies are kept for all of them), and what an earlier run left behind goes. On the very
// first run the account has no page on fotos.dev yet: opening its pictures makes its entry, and the next build of the site makes the page (minutes).
import { mkdirSync } from 'node:fs'
import { dirname } from 'node:path'
import { request } from '@playwright/test'
import { PERSON_PAGE, SITES, STATE, password, removeAll } from './support.js'

export default async function setup() {
  const context = await request.newContext()
  const login = await context.post(`${SITES.id}/test-login`, { form: { password: password() }, maxRedirects: 0 })
  if (login.status() !== 303) throw new Error(`The sign-in of the tests answered ${login.status()} (is TEST_LOGIN_PASSWORD the one of id on dev?)`)
  await removeAll(context)

  for (let tries = 0; ; tries++) {
    const page = await context.get(`${SITES.fotos}${PERSON_PAGE}?${Date.now()}`)
    if (page.ok()) break
    if (tries >= 40) throw new Error(`${PERSON_PAGE} is not on fotos.dev after 20 minutes`)
    await new Promise((resolve) => setTimeout(resolve, 30_000))
  }

  mkdirSync(dirname(STATE), { recursive: true })
  await context.storageState({ path: STATE })
  await context.dispose()
}
