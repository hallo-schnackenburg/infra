// Before the scenarios: the data are set back (data.js), the account of the tests signs in (its cookies are kept for all of them), and what an earlier run left behind goes. On the very
// first run the account has no page on fotos.test yet: opening its pictures makes its entry, and the next build of the site makes the page (minutes).
import { mkdirSync } from 'node:fs'
import { dirname } from 'node:path'
import { request } from '@playwright/test'
import { resetData, seed } from './data.js'
import { PERSON_PAGE, SITES, STATE, password, removeAll } from './support.js'

/** Asks again and again until `ready` says yes: a build of a site takes minutes. */
async function wait(what, ready) {
  for (let tries = 0; !(await ready()); tries++) {
    if (tries >= 40) throw new Error(`${what} is not there after 20 minutes`)
    await new Promise((resolve) => setTimeout(resolve, 30_000))
  }
}

export default async function setup() {
  await resetData()
  const context = await request.newContext()
  const login = await context.post(`${SITES.id}/test-login`, { form: { password: password() }, maxRedirects: 0 })
  if (login.status() !== 303) throw new Error(`The sign-in of the tests answered ${login.status()} (is TEST_LOGIN_PASSWORD the one of id on test?)`)
  await removeAll(context)

  await wait(`${PERSON_PAGE} on fotos.test`, async () => (await context.get(`${SITES.fotos}${PERSON_PAGE}?${Date.now()}`)).ok())
  // The entries with a page of their own on the website: after a change of data/ the next build has to be through.
  const pages = [...seed()].filter(([path]) => /^(entities|contents)\//.test(path)).map(([path]) => path.slice(-31, -5))
  await wait('data/ on neu.test', async () => {
    const answer = await context.get(`${SITES.website}/addresses.json?${Date.now()}`)
    const there = answer.ok() ? await answer.json() : {}
    return pages.every((id) => there[id])
  })

  mkdirSync(dirname(STATE), { recursive: true })
  await context.storageState({ path: STATE })
  await context.dispose()
}
