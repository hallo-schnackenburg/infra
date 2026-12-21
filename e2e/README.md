# End-to-end tests

What the sites of Schnackenburg do, written down as scenarios (German sentences) and tried against dev in a real browser.

```bash
npm install
npx playwright install chromium
npm test
```

- `npm test`: everything, also what waits for a build of the site (`@build`, up to 20 minutes)
- `npm run test:quick`: without `@build`
- `npm run list`: the scenarios, as a list

They sign in as the account `testkonto` at `id.dev.schnackenburg.de` (`POST /test-login`, only on dev). The password is `TEST_LOGIN_PASSWORD`:
in CI an Actions secret of this repository, locally read from `id/.secrets/dev` (both made by `bin/infra apply --env dev`).

A scenario touches only what the test account made itself and removes it again; before and after a run every picture of the account goes.

In GitHub Actions (`.github/workflows/e2e.yml`): after a deploy to dev of editor, id or photos without `@build`, every night and by hand with all.
