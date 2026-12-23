# infra

The names of the infrastructure of Schnackenburg (environments, apps, Workers, Pages projects, D1 databases, hosts, buckets) are decided in one
file, `infra.yaml`. This repository carries the tool that keeps the other repositories, Cloudflare and GitHub in line with it. Ruby, no gems besides
minitest and rake. The repositories are expected next to this one (`--root DIR` says otherwise).

    bin/infra check                  # compares the wrangler files and workflows with infra.yaml; exit 1 if something differs
    bin/infra generate               # writes the names into the wrangler files; prints what has to be done by hand, with the line
    bin/infra apply --env dev --dry-run  # looks at the services and lists what is there and what is missing, changes nothing
    bin/infra apply --env dev            # makes what is missing and waits for what has to become true; safe to repeat
    bin/infra apply --env dev --only news,calendar   # only what belongs to these apps
    bin/infra backup --env dev [--dry-run]           # copies dev to its backup at Scaleway (run every night by .github/workflows/backup.yml)
    bin/infra restore photos --env dev [--dry-run]   # brings back what is missing: photos, accounts or data
    bin/infra dashboard [--fast]                     # the state of dev and production as a page (.tmp/dashboard.html), opened in the browser

The environments are `dev`, `test` and `production`. `test` belongs to the end-to-end tests (`e2e/`): the code of dev, made-up data that are set back before
every run, no mails, no assistant, no backup, not in the dashboard (`watched: false`).

Change a name in `infra.yaml` first, then `bin/infra generate`, then `bin/infra apply --env <env> --dry-run`.

## apply

The things it looks at and makes are in groups (Pages, D1, rulesets, DNS, bucket, GitHub Apps, secrets, mail). The groups run at the same time, at most 6; one that waits for another (DNS after Pages) waits. Inside a group the steps go one after the other. A failure stops only its group and what waits for it; the others go on, and all failures are printed at the end. Secrets named in `generated_secrets` of an app (plain random values) are made, written to `.secrets/<env>` and uploaded when missing.

In a terminal `apply` shows one line per group while it works and then lists only what is not `ok`; in a log or a pipe it prints one line per thing: `ok` (it is there), `CREATE` (apply makes it), `WRITE` (apply writes a file), `MANUAL` (only a person can do it,
with the exact values).

| What | How | Needs |
| --- | --- | --- |
| Pages projects (`pages` of an app, production branch `main`) | Cloudflare API | `CLOUDFLARE_ACCOUNT_ID`, `CLOUDFLARE_API_TOKEN` with the permission Pages Write |
| Custom domains of the Pages projects (the `host` of an app); one that Cloudflare has not validated yet (no certificate) is waited for | Cloudflare API | the same |
| D1 databases (`d1` of an app); the `database_id` is written into `wrangler.toml` | `npx wrangler d1 list/create` in the folder of the app | the same variables (wrangler reads them) |
| The Actions secrets `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` of every repository that deploys (once, not per environment; set from the same variables, a name that is there counts as done). The token needs Pages: Edit, Workers Scripts: Edit and D1: Edit | `gh secret list` and `gh secret set` (value through stdin) | `gh` with the right to set secrets in the repositories |
| CNAME records of the hosts, at DNSimple (the zone stays there); one that points to another `pages.dev` address (a renamed project) is pointed to the right one, any other target is only listed | DNSimple API | `DNSIMPLE_ACCOUNT_ID`, `DNSIMPLE_API_TOKEN` |
| A Worker that does not exist yet (dev, production): deployed once with `npm run deploy:<env>` in its folder, so that its secrets have a place (from then on the pushes to `main` deploy it) | `npm run deploy:<env>` | `CLOUDFLARE_*`, installed packages (`npm ci`) |
| The secrets of the Workers (`secrets` in `infra.yaml`): which names the Worker lacks; those with a value in `<worker_dir>/.secrets/<env>` are uploaded (never overwritten, values only through stdin) | `wrangler secret list` and `wrangler secret bulk` | a deployed Worker, the file `.secrets/<env>` |
| The mail domain (`mail_domain`) at Brevo and the DNS records Brevo names for it, then its authentication | Brevo API and DNSimple API (once, with the first environment) | `BREVO_INFRA_API_KEY` (resource Account: read/write), the DNSimple variables |
| The bucket and its CORS rules (the addresses from `wrangler.toml` of the editor Worker) | S3 API of Hetzner, signed in `lib/infra/s3.rb` (safe to repeat) | S3 keys in `editor/server/.secrets/<env>` |
| The backup (`backup` in `infra.yaml`): the bucket at Scaleway, the Actions secrets `SCW_ACCESS_KEY`, `SCW_SECRET_KEY`, `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` of this repository, and `S3_ACCESS_KEY_ID`/`S3_SECRET_ACCESS_KEY` of its environment `<env>` (made when missing) | S3 API of Scaleway, `gh secret set` (values through stdin), `gh api` | `SCW_ACCESS_KEY`, `SCW_SECRET_KEY` in `.env` (an API key of the Scaleway project, made in its console), the S3 keys in `editor/server/.secrets/<env>` |
| Web Analytics (production only): the token of an app's site at Cloudflare (`analytics` in `infra.yaml`) in its repository variable `WEB_ANALYTICS_TOKEN`, which the workflow `build` writes into the pages (not into previews). The sites are made by hand in the dashboard (Web Analytics › Add a site): Cloudflare refuses its API for them to our tokens | `gh variable set` | the token in `infra.yaml` |
| Rulesets: `main` requires the check `test` (apps with `required_check`); apps with `dev_branch` also: `dev` requires `test`, `main` requires `from-staging` (only a pull request from `staging` goes into `main`); admins may bypass | `gh api` | `gh` signed in as an admin; the repository is public or the plan allows rulesets |
| Branches `dev` and `staging` (apps with `dev_branch`), made from `main` and `dev` when missing | `gh api` | `gh` signed in with write access |
| Default branch `dev` (apps with `dev_branch`): new pull requests go there; the rulesets about `main` name it explicitly and are changed first | `gh api` | `gh` signed in as an admin |
| The data repository (`data_repo`): made when missing (public, empty), and allowed to use the secrets of the organization its workflow needs (`data_repo_secrets`). Its workflow is written by `sync-templates` of the editor (`data-repos.yaml`) | `gh api` | `gh` signed in as an owner of the organization |
| What the end-to-end tests need (only `test`): the password of the test sign-in and the secret of the upload links in the environment `test` of this repository, the schnackenburg-deploy app | `gh secret set` | the files `.secrets/test` of `id` and `editor/api` |
| Webhook of the editor's GitHub App (production only: `https://editor.schnackenburg.de/api/hook/github`, with the secret `WEBHOOK_SECRET`); the callback address has no API and is set once by hand | GitHub API as the app itself (token signed with `GITHUB_APP_PRIVATE_KEY`) | `GITHUB_APP_PRIVATE_KEY` in `editor/api/.secrets/<env>`, `WEBHOOK_SECRET` in `editor/server/.secrets/<env>` |
| The other GitHub Apps (`github_apps` in `infra.yaml`: the slug and the repositories each must be installed on): the missing repositories are added to the installation (once, with the first environment). GitHub lets only a GitHub App user token list the repositories of an installation, so when `gh` cannot, `apply` adds all of them (the same call again changes nothing) and `--dry-run` always shows them as CREATE. If `gh` may not add, `apply` names the settings page where it is done by hand. The apps themselves are made by hand | `gh api` | `gh` signed in as an owner of the organization and admin of the repositories |

Apps with `hosts_in` exist only in those environments (the editor of dev is local: no Pages project, no host). Rulesets belong to the repositories,
so they are looked at in the first environment only.

The tokens and account ids are read from the environment or from a file `.env` in this folder (not in git; `.env.example` has the names).

Not done by the tool, listed by `apply` with the values: the S3 credentials at Hetzner (they are made only in the console), the API tokens, the
GitHub App of the editor (it needs a click in the browser: `bin/infra editor-app --env <env>` opens the page and keeps what GitHub gives back; `apply` reads from the installations of the organization whether it is installed with the needed permissions and events, and lists what is lacking with the callback and webhook URLs; those two cannot be read), the values of the Worker secrets (`apply` lists the lines to write into `.secrets/<env>`)
(`editor/api/.secrets/upload-secrets.sh`), and deploying the Workers and Pages sites themselves.

`apply` stops at the first failure and says what was done up to then. Running it again is safe: what exists is `ok`.

## Dashboard

`bin/infra dashboard` asks the services (about 10 s; `--fast` leaves out what `apply` would do, 2 s) and writes `.tmp/dashboard.html`: a map of
the parts and how they hang together (from `infra.yaml`, a part framed red when its address or store fails), the addresses with `/api/health`,
the newest run of every workflow on `main` and `dev` (and the newest scheduled one), how far `dev` is ahead of `main` for `editor` and `id`,
the age of `entries.sqlite`, the buckets and the backup, the usage of the last 30 days (requests and errors of the Workers against the 100,000
a day of the Free plan, D1 queries, accounts and sign-ins counted in D1, changes and open suggestions of the data, uploaded photos, sign-in mails at
Brevo; only counts leave the services), the D1 databases, what `apply --dry-run` would do, and the Workers of short-lived
environments. It changes nothing; a probe that fails shows as failed and the rest of the page stays.

## Backup

Every night (`.github/workflows/backup.yml`, 03:30 UTC) `bin/infra backup` copies dev and production to Scaleway (Paris), one bucket per
environment (`schnackenburg-backup-<env>`):

| Key | What | Kept |
| --- | --- | --- |
| `files/…` | every file of the photo bucket, same key, storage class GLACIER | until `keep_days` (7) after it has left the photo bucket |
| `accounts/<day>.sql` | the D1 database of `id` (accounts, e-mail addresses) as SQL, from the export of the Cloudflare API | `keep_days` days; the copy of the first of a month `keep_months` (12) |
| `data/<day>.bundle` | the data repository with all branches (`git bundle`) | the same |
| `state/gone.json` | the files that have left the photo bucket, with the day they were first missed | |

Only files not yet in the backup are copied (a key never changes its content). When more than a tenth of the backup's files are missing from the
photo bucket at once (or it is empty), the run removes nothing and fails; run the workflow by hand with "allow removals" (or
`bin/infra backup --env <env> --allow-removals`) when they are meant to be gone. The parts run one after the other; one that fails does not stop
the others, the run fails at the end.

`bin/infra restore` never overwrites:

    bin/infra restore photos --env dev     # copies the missing files back; a GLACIER file is asked for first (minutes to 24 hours): run it again
                                           # until it says nothing is on its way (exit 3 while files are missing)
    bin/infra restore accounts --env dev [--date 2026-12-20]   # imports into the D1 database of `id` only if it has no table (a new database)
    bin/infra restore data --env dev [--date 2026-12-20]       # pushes the bundle only into a missing (made, public) or empty repository

A restored photo file keeps `content-type` and `cache-control`. Locally the commands read the Scaleway keys from `.env` and the keys of the photo
bucket from `editor/server/.secrets/<env>`.

## Tests

    bundle exec rake test

The Cloudflare and GitHub parts are tested against fakes (`test/plan_test.rb`, `test/cloudflare_test.rb`); they have never run against the real
services. The first run against the real accounts is the real test, which is why `--dry-run` changes nothing.

## Waiting

An item can have a `ready` check: it returns nothing when the thing outside is in place, and otherwise a sentence on what is awaited (it may also nudge the
service, as the authentication at Brevo does). `--dry-run` shows such an item as `WAIT` (or `CREATE`, when `apply` has something to make first). After the actions,
`apply` checks all of them together every 15 seconds, says for each what it still awaits, and does not stop by itself: Ctrl-C stops it, and running it again
at any time continues where things stand.


## The way of a change

`local` (own machine) → branch `dev` (deployed to dev and test) → `bin/infra stage editor` (branch `staging`, deployed to staging; it stands still in between, for reviews and demos)
→ `bin/infra release editor` (pull request from `staging` into `main`, deployed to production). A fix of what is looked at on staging goes right into the branch `staging`, and from
there back into `dev`; an urgent one for production right into `main` (admins may), and from there into both.

## A developer's own environment

`bin/infra local` runs all apps on this machine (Ctrl-C stops them). The data are a repository of one's own, `database-local-<name>`: a copy of `database-dev`, made by the first run and
checked out in `database/local`. Nothing done there reaches dev. It writes `DATA_REPO` and `KEEP_FILES` into `.secrets/local` of the two Workers of the editor; the pictures are in the
bucket of dev, where a local Worker puts new ones but deletes none (what no entry of dev refers to is swept there after a week). The workflow of the repository is off: it would check
the data with the code of dev. One thing is by hand: the new repository has to be added to the GitHub App schnackenburg-editor-dev (the command says where).

## Short-lived environments

Besides the lasting ones there is `pr-<number>` (a pull request). They have no domains, DNS, rulesets or
global items: `apply --env pr-12 [--only id]` makes only what belongs to them, a D1 database (`schnackenburg-id-pr-12`), the secrets of their Workers
(copied from the files of `dev`, random ones fresh) and a clone of the data repository of dev in `sandbox_org` (`database-pr-12`). The Workers
themselves are made by the deploy of the pull request.

`destroy --env pr-12 [--dry-run] [--only APP]` deletes Workers, D1 databases and the clone of that environment; it refuses `dev` and `production`,
and deletes only names that end in `-pr-12`. Deleting the clone needs the scope `delete_repo` for `gh` (`gh auth refresh -s delete_repo`).
`prune [--dry-run]` finds the `pr-<number>` environments whose pull request is no longer open and takes them down.
