# End-to-end tests

What the sites of Schnackenburg do, written down as scenarios (German sentences) and tried against the environment `test` in a real browser.

```bash
npm install
npx playwright install chromium
npm test
```

- `npm test`: everything, also what waits for a build of the site (`@build`, up to 20 minutes)
- `npm run test:quick`: without `@build`
- `npm run list`: the scenarios, as a list

They sign in as the account `testkonto` at `id.test.schnackenburg.de` (`POST /test-login`, only there). The password is `TEST_LOGIN_PASSWORD`:
in CI an Actions secret of this repository, locally read from `id/.secrets/test` (both made by `bin/infra apply --env test`).

Uploads by link go into the album `Tests` of database-test (`data/folders`); the link is made with
`UPLOAD_LINK_SECRET` (CI: Actions secret, locally `editor/api/.secrets/test`). Suggestions for Kalender and News are Fassungen in database-test; the
scenario closes them and deletes their branch, with the schnackenburg-deploy app in CI and the sign-in of `gh` locally.

`data/` is what database-test holds: made-up entries. Before every run they are set back to it (`data.js`, by hand `npm run reset`); accounts and the
albums of people stay. A scenario that needs an entry adds it there.

On dev and in production the scenarios only read (`seiten`, `regeln`).

A scenario touches only what the test account (or the browser of the tests) made itself and removes it again; before and after a run every picture
of the account goes.

In GitHub Actions (`.github/workflows/e2e.yml`): after a deploy to test of editor, id or photos without `@build`, every night and by hand with all.
