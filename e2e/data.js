// The data of the tests: the folder data/ is the state database-test has before every run. What a run left behind goes, what changed is set back, in one
// commit; without a difference nothing is written (and no site is built again). Kept are the accounts and the albums of the people, which belong to the
// accounts in the database of id. By hand: `npm run reset`.
import { createHash } from 'node:crypto'
import { readFileSync, readdirSync } from 'node:fs'
import { join, relative } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { DATA_REPO, github } from './support.js'

const ROOT = fileURLToPath(new URL('./data', import.meta.url))
const PEOPLE = '0000000000000000000000pers' // editor/core/src/people.ts

/** The entries of data/: path => text. */
export function seed() {
  const files = readdirSync(ROOT, { recursive: true, withFileTypes: true }).filter((file) => file.isFile() && file.name.endsWith('.yaml'))
  return new Map(files.map((file) => join(file.parentPath, file.name)).map((path) => [relative(ROOT, path), readFileSync(path, 'utf8')]))
}

const blobSha = (text) => createHash('sha1').update(`blob ${Buffer.byteLength(text)}\0${text}`).digest('hex')

/** What has to be written and removed so that `present` (path => sha) becomes `wanted`; `read` gives the text of a file. */
export async function changes(present, wanted, read) {
  const write = [...wanted].filter(([path, text]) => present.get(path) !== blobSha(text)).map(([path, content]) => ({ path, mode: '100644', type: 'blob', content }))
  const remove = []
  for (const path of present.keys()) {
    if (wanted.has(path) || !/^(entities|contents|objects|folders)\//.test(path)) continue
    if (path.startsWith('folders/') && new RegExp(`^parent: "?${PEOPLE}"?$`, 'm').test(await read(path))) continue
    remove.push({ path, mode: '100644', type: 'blob', sha: null })
  }
  return [...write, ...remove]
}

/** Closes every pull request of database-test with its branch and sets the entries back. Returns whether something was written. */
export async function resetData() {
  for (const pull of await github('GET', `repos/${DATA_REPO}/pulls?state=open&per_page=100`)) {
    await github('PATCH', `repos/${DATA_REPO}/pulls/${pull.number}`, { state: 'closed' })
    await github('DELETE', `repos/${DATA_REPO}/git/refs/heads/${pull.head.ref}`)
  }
  const head = (await github('GET', `repos/${DATA_REPO}/git/ref/heads/main`)).object.sha
  const { tree } = await github('GET', `repos/${DATA_REPO}/git/trees/${head}?recursive=1`)
  const present = new Map(tree.filter((file) => file.type === 'blob').map((file) => [file.path, file.sha]))
  const read = async (path) => Buffer.from((await github('GET', `repos/${DATA_REPO}/git/blobs/${present.get(path)}`)).content, 'base64').toString('utf8')
  const list = await changes(present, seed(), read)
  if (list.length === 0) return false
  const made = await github('POST', `repos/${DATA_REPO}/git/trees`, { base_tree: head, tree: list })
  const commit = await github('POST', `repos/${DATA_REPO}/git/commits`, { message: 'Set back', tree: made.sha, parents: [head] })
  await github('PATCH', `repos/${DATA_REPO}/git/refs/heads/main`, { sha: commit.sha })
  return true
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) console.log((await resetData()) ? 'set back' : 'nothing to do')
