// What the scenarios share: the addresses, the account of the tests, and the calls to the pictures API as that account.
import { execFileSync } from 'node:child_process'
import { createHmac } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'

const HOSTS = { fotos: 'fotos', news: 'news', kalender: 'kalender', website: 'neu', editor: 'editor', id: 'id' }
const sites = (domain) => Object.fromEntries(Object.entries(HOSTS).map(([name, host]) => [name, `https://${host}.${domain}`]))

/** The sites the scenarios work on. */
export const SITES = sites('test.schnackenburg.de')
/** The sites of people: only read. */
export const DEV = sites('dev.schnackenburg.de')
export const PRODUCTION = sites('schnackenburg.de')

/** The account of the tests at id (id/src/index.ts, TEST_ACCOUNT). */
export const HANDLE = 'testkonto'
export const PERSON_PAGE = `/~/${HANDLE}/`
export const STATE = fileURLToPath(new URL('./.auth/testkonto.json', import.meta.url))

/** The password of the sign-in of the tests: TEST_LOGIN_PASSWORD from the environment (CI), else from id/.secrets/test (a machine of the team). */
export const password = () => secret('TEST_LOGIN_PASSWORD', 'id/.secrets/test')

/** A call to the pictures API of fotos.test as the account of the tests (the cookies of the request context); changes need the page as origin. */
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

/** A value of a secrets file of the team (`<folder>/.secrets/test`, made by bin/infra apply), or of the environment (CI). */
function secret(name, file) {
  if (process.env[name]) return process.env[name]
  try {
    const value = new RegExp(`^${name}=(\\S+)`, 'm').exec(readFileSync(fileURLToPath(new URL(`../../${file}`, import.meta.url)), 'utf8'))?.[1]
    if (value) return value
  } catch {}
  throw new Error(`${name} is not set (CI) and not in ${file} (bin/infra apply --env test makes it).`)
}

/**
 * The album of the tests in database-test (data/folders): always open, its link of the version `e2e`.
 * The link is made here as the api Worker makes it (editor/lib/src/album-link.ts), with UPLOAD_LINK_SECRET of api.
 */
export const TEST_ALBUM = { id: '0000000000000000000000test', name: 'Tests', version: 'e2e' }

export function albumToken() {
  const chars = 'abcdefghjkmnpqrstuvwxyz23456789'
  const mac = createHmac('sha256', secret('UPLOAD_LINK_SECRET', 'editor/api/.secrets/test')).update(`${TEST_ALBUM.id}:${TEST_ALBUM.version}`).digest()
  return `tests-${Array.from(mac.subarray(0, 4), (byte) => chars[byte % chars.length]).join('')}`
}

/** The secret of the browser of the tests for what it uploads without an account (upload.js keeps it as `photos-batch`): fixed, so a run can remove what an earlier one left. */
export const BATCH = 'e2e0e2e0e2e0e2e0e2e0e2e0e2e0e2e0'

/** A call to the album routes of the pictures API, by the link of the album of the tests, without an account. */
export async function albumApi(request, path, body = {}) {
  const response = await request.fetch(`${SITES.fotos}/api/photos/album/${path}`, {
    method: 'POST',
    headers: { origin: SITES.fotos, 'content-type': 'application/json' },
    data: JSON.stringify({ token: albumToken(), batch: BATCH, ...body }),
  })
  if (!response.ok()) throw new Error(`/api/photos/album/${path}: ${response.status()} ${await response.text()}`)
  return response.json()
}

/** Removes what the browser of the tests put into the album of the tests. */
export async function emptyAlbum(request) {
  for (const picture of (await albumApi(request, 'mine')).pictures) await albumApi(request, 'remove', { id: picture.id })
}

// --- the suggestions: each is a Fassung (branch and pull request) in database-test, which the tests close again ---

export const DATA_REPO = 'hallo-schnackenburg/database-test'

/** A token for the data repository: DATA_REPO_TOKEN (CI: the deploy app), else the sign-in of `gh` (a machine of the team). */
function githubToken() {
  if (process.env.DATA_REPO_TOKEN) return process.env.DATA_REPO_TOKEN
  try {
    return execFileSync('gh', ['auth', 'token'], { encoding: 'utf8' }).trim()
  } catch {
    throw new Error('DATA_REPO_TOKEN is not set (CI) and `gh auth token` gives none.')
  }
}

/** A call to the API of GitHub. */
export async function github(method, path, body) {
  const response = await fetch(`https://api.github.com/${path}`, {
    method,
    headers: { authorization: `Bearer ${githubToken()}`, accept: 'application/vnd.github+json', 'x-github-api-version': '2022-11-28', ...(body ? { 'content-type': 'application/json' } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  })
  if (!response.ok && !(method === 'DELETE' && response.status === 422)) throw new Error(`${method} ${path}: ${response.status} ${await response.text()}`)
  return response.status === 204 ? null : response.json().catch(() => null)
}

/** The open suggestions of the account of the tests (the api Worker writes "Vorschlag von <name> (Konto <id>)." into each). */
export async function openSuggestions() {
  const pulls = await github('GET', `repos/${DATA_REPO}/pulls?state=open&per_page=100`)
  return pulls.filter((pull) => pull.head.ref.startsWith('submission/id-') && /^Vorschlag von Testkonto \(Konto [0-9a-z]{26}\)\.$/.test(pull.body ?? ''))
}

/** The files of a suggestion, with what they say. */
export async function suggestionFiles(pull) {
  const files = await github('GET', `repos/${DATA_REPO}/pulls/${pull.number}/files`)
  return Promise.all(files.map(async (file) => ({ path: file.filename, text: Buffer.from((await github('GET', `repos/${DATA_REPO}/contents/${file.filename}?ref=${encodeURIComponent(pull.head.ref)}`)).content, 'base64').toString('utf8') })))
}

/** Closes a suggestion and deletes its branch, as an editor would who turns it down. */
export async function closeSuggestion(pull) {
  await github('PATCH', `repos/${DATA_REPO}/pulls/${pull.number}`, { state: 'closed' })
  await github('DELETE', `repos/${DATA_REPO}/git/refs/heads/${pull.head.ref}`)
}

export async function closeSuggestions() {
  for (const pull of await openSuggestions()) await closeSuggestion(pull)
}
