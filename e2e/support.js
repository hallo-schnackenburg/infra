// What the scenarios share: the addresses of dev, the account of the tests, and the calls to the pictures API as that account.
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

export const SITES = {
  fotos: 'https://fotos.dev.schnackenburg.de',
  news: 'https://news.dev.schnackenburg.de',
  kalender: 'https://kalender.dev.schnackenburg.de',
  website: 'https://neu.dev.schnackenburg.de',
  editor: 'https://editor.dev.schnackenburg.de',
  id: 'https://id.dev.schnackenburg.de',
}

/** The account of the tests at id (id/src/index.ts, TEST_ACCOUNT). */
export const HANDLE = 'testkonto'
export const PERSON_PAGE = `/~/${HANDLE}/`
export const STATE = fileURLToPath(new URL('./.auth/testkonto.json', import.meta.url))

/** The password of the sign-in of the tests: TEST_LOGIN_PASSWORD from the environment (CI), else from id/.secrets/dev (a machine of the team). */
export function password() {
  if (process.env.TEST_LOGIN_PASSWORD) return process.env.TEST_LOGIN_PASSWORD
  try {
    const file = readFileSync(fileURLToPath(new URL('../../id/.secrets/dev', import.meta.url)), 'utf8')
    const value = /^TEST_LOGIN_PASSWORD=(\S+)/m.exec(file)?.[1]
    if (value) return value
  } catch {}
  throw new Error('TEST_LOGIN_PASSWORD is not set (CI) and not in id/.secrets/dev (bin/infra apply --env dev makes it).')
}

/** A call to the pictures API of fotos.dev as the account of the tests (the cookies of the request context); changes need the page as origin. */
export async function api(request, method, path, body) {
  const response = await request.fetch(`${SITES.fotos}/api${path}`, {
    method,
    headers: { origin: SITES.fotos, 'content-type': 'application/json' },
    data: body === undefined ? undefined : JSON.stringify(body),
  })
  if (!response.ok()) throw new Error(`${method} /api${path}: ${response.status()} ${await response.text()}`)
  return response.json()
}

/** The pictures of the account of the tests, as the Worker knows them. */
export const mine = async (request) => (await api(request, 'GET', '/photos/mine')).pictures

/** Removes every picture of the account of the tests: what a run made, and what an earlier run that broke off left behind. */
export async function removeAll(request) {
  for (const picture of await mine(request)) await api(request, 'DELETE', `/photos/pictures/${picture.id}`)
}

/**
 * A picture nobody has uploaded yet: a JPEG drawn in the browser, with the time and a random colour in it, so that its hash is new every time. Returned as
 * the file Playwright hands to an <input type=file>.
 */
export async function freshPicture(page, name = 'e2e.jpg') {
  const base64 = await page.evaluate(async () => {
    const canvas = Object.assign(document.createElement('canvas'), { width: 1200, height: 800 })
    const context = canvas.getContext('2d')
    context.fillStyle = `hsl(${Math.floor(Math.random() * 360)} 60% 50%)`
    context.fillRect(0, 0, 1200, 800)
    context.fillStyle = '#fff'
    context.font = '64px sans-serif'
    context.fillText(`e2e ${new Date().toISOString()} ${Math.random()}`, 40, 400)
    const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/jpeg', 0.9))
    const bytes = new Uint8Array(await blob.arrayBuffer())
    let text = ''
    for (const byte of bytes) text += String.fromCharCode(byte)
    return btoa(text)
  })
  return { name, mimeType: 'image/jpeg', buffer: Buffer.from(base64, 'base64') }
}
