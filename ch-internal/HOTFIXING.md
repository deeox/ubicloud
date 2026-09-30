# Releases and hotfixes

## Normal flow

Every push to `clickhouse` builds version `2.<run_number>.1`, tags
`clickgres-{ubicloud,api,workers}-2.<run_number>.1`, publishes a GitHub release and deploys
api and workers to dev. Promotion to staging and prod is done manually in ClickPlane with
that version.

## Hotfixing what is in prod

Staging and prod usually run different versions, and whatever is on staging is promoted to
prod later, so a fix goes to every line that is, or will be, in front of customers. There are
two ways to get it there.

### With `/hotfix`: the fix is, or can be, its own PR into `clickhouse`

1. Land the fix on `clickhouse` through a normal PR.
2. Comment `/hotfix` on that merged PR and wait for the bot's summary comment listing the
   hotfix PRs. If the fix cannot wait for the `clickhouse` review, comment `/hotfix unmerged`
   on the open PR instead; see below.

   <details>
   <summary>What /hotfix does</summary>

   A *line* is the `<major>.<run>` prefix a base version shares with its hotfixes: `2.2353.1`
   and `2.2353.3050` are both on line `2.2353`, and its release branch is
   `release/clickgres-ubicloud-2.2353.1`.

   The bot reacts to your comment and edits it with a link to its run. It reads the versions
   running in prod and staging from ClickPlane. For each distinct line it cuts the release
   branch if it does not exist, cherry-picks the merge commit onto a branch named after the
   line and the PR (`hotfix/2.2353/pr-846` for PR #846 on line `2.2353`) and opens a PR
   against the release branch. The PR title leads with the environment the line runs in
   (`[production] [hotfix 2.2353] ...`, or `[production+staging]` when both run it), and it is
   labeled `release-hotfix` plus `hotfix-production` or `hotfix-staging`. A cherry-pick that
   does not apply cleanly is opened as a draft whose body starts with the conflicting files;
   the markers are committed as-is. Resolve them, push, and mark the PR ready.

   Not every conflict has markers. When the pick changes a file the release branch never
   had, git has nothing to merge against, so the picked file is committed whole and the PR
   body says so for that file. That almost always means the fix builds on an earlier PR the
   line lacks: cherry-pick that PR onto the hotfix branch first, then redo the file on top, or
   decide the line does not need the fix. The body likewise says when the pick deleted a file
   the branch had changed (the branch's version is kept) or both sides deleted it.

   To run `/hotfix` again, post a new `/hotfix` comment; editing the old one does nothing. A
   re-run only handles lines whose hotfix branch does not exist yet. Lines that already have
   one are reported and left untouched, so a re-run never overwrites a resolution someone
   pushed. A line that already carries the fix is reported as such and gets no PR.

   A release branch cut from a version built before this flow landed does not build its PRs by
   itself; the summary says so for that line. Do the bootstrap described under Prerequisites
   on that hotfix PR before merging it.

   `/hotfix 2.2353.1 2.2985.1` targets those lines instead of asking ClickPlane; any patch is
   accepted and maps to its line. Nothing says where such a line runs, so those PRs carry no
   environment in the title and no `hotfix-<env>` label.

   `/hotfix unmerged`, optionally followed by versions, works on an open PR into `clickhouse`.
   Instead of a merge commit it picks the PR's changes as they stood when you commented, as
   one squashed commit with the same content a squash merge would land, and the hotfix PR
   body says the `clickhouse` PR is still open and which sha was picked. Everything else is
   the same: same branch names, same summary, same conflict handling. Because the branch
   names are the same, a later `/hotfix` on the PR once it merges reports the existing hotfix
   PRs instead of opening new ones; if the PR changed after the pick, delete those hotfix
   branches and run `/hotfix` again. Land the `clickhouse` PR too, or the fix exists only on
   the hotfixed lines.

   </details>

3. Review and merge each hotfix PR. After the build, the bot comments the version it produced
   on that PR, with a link to a ClickPlane release per environment the PR is labeled for
   (`hotfix-production`, `hotfix-staging`), created but not started. If the build fails, the
   comment says which job did not succeed and links the run; the version is not fully tagged
   or released until the failed jobs are re-run, which keeps the version, or a fix is pushed,
   which mints a new one.

   <details>
   <summary>What the release contains</summary>

   The release carries `clickgres-api` and `clickgres-workers` at the built version, with the
   promote workflow's rollout defaults (staggered, 4 cells, one more per batch). Edit it in
   ClickPlane before starting if the rollout should differ. A PR with neither label gets no
   release; the comment says so. Create it in ClickPlane by hand, or add the label and re-run
   all jobs of the build, which rebuilds the same version.

   </details>

   <details>
   <summary>What a merge builds</summary>

   Each merge builds, pushes images and charts, tags `clickgres-*-2.2353.<run_number>` and
   publishes a GitHub release that is not marked latest. Nothing is deployed automatically.
   Hotfix versions sort above the base version and above each other because
   `github.run_number` only grows, so ClickPlane and semver tooling order them correctly.

   A hotfix PR's own build behaves like any PR build: same version shape, images and charts
   pushed, `-pr-<PR number>` suffixes on the git tags and on a second image tag, none on the
   chart version, no GitHub release. Only merges get a release.

   </details>

4. Review each release the bot linked and start it in ClickPlane, staging's line first when
   it differs from prod's.

   <details>
   <summary>Which versions to deploy</summary>

   Deploy only versions that have a GitHub release: a PR build's version has the same shape
   but was never merged. Never promote a staging version to prod that lacks a fix prod already
   carries; if in doubt, compare the two lines' hotfix tags before promoting.

   </details>

### By hand: the fix cannot be its own PR into `clickhouse`

Use this when the fix is part of a larger PR that should not be cherry-picked whole, when the
old line needs a different change than `clickhouse`, or when `/hotfix` is not working. Do it
for staging's line first when it differs from prod's, then for prod's.

1. Find the version running in that environment, for example `2.2353.1`.
2. Run the [Create release branch](https://github.com/ClickHouse/ubicloud/actions/workflows/ch-internal-create-release-branch.yml)
   workflow with `version = 2.2353.1` if `release/clickgres-ubicloud-2.2353.1` does not exist
   yet.

   <details>
   <summary>What the workflow does</summary>

   It creates the branch at the tagged sha. The creation does not trigger a build. The same
   holds for a branch pushed by hand at the line's base tag sha; a hand-pushed branch at any
   other sha, including a hotfix tag's, builds. A hotfix version such as `2.2353.3050` is
   accepted too and maps to the same line branch, which already exists in that case; the run
   goes red with a summary saying so and creates nothing.

   </details>

3. Branch from the release branch, apply the fix (cherry-pick the commits you need, or write
   it directly), and open a PR against the release branch. It is labeled `release-hotfix`
   automatically and `deploy dev` is disabled on it. Add `hotfix-production` or
   `hotfix-staging` yourself, for each environment running the line, so the merge creates the
   ClickPlane release.
4. Merge, then start the release from the bot's comment on the PR, as in step 4 above.

   <details>
   <summary>If the comment is missing</summary>

   Open the merge commit on the branch, follow its checks to the *Build Push UbiCloud Images*
   run, and read the version from the run summary.

   </details>

## Prerequisites

- A release branch has the hotfix flow only if its `.github` contains it. Versions built after
  these workflows landed on `clickhouse` are fine. For a version built before that, GitHub runs
  `push` workflows from the branch's own copy, so a merge builds nothing, but `pull_request`
  workflows run from the PR's merge commit. So the first hotfix PR into such a branch must also
  cherry-pick `.github/workflows/ch-internal-build-ubicloud.yml`, the
  `ch-internal-reusable-*.yml` workflows it uses,
  `ch-internal-billing-rates-generator-check.yml`, `ch-internal-release-hotfix-label.yml` and
  `.github/scripts/` from `clickhouse`: that PR builds like any other, and once merged the
  branch carries the flow for every later push. The `release-hotfix` label uses
  `pull_request_target`, which runs from the base branch, so it only applies from the second
  PR on. The `deploy dev` refusal is an `issue_comment` workflow, which always runs from the
  default branch, so it applies from the first PR.
- Branch names must match `release/clickgres-ubicloud-<major>.<run>.<patch>`. The build
  workflow only triggers on that pattern, and the version script refuses any other `release/`
  name rather than minting a main-line version for it.
- Protect `release/clickgres-ubicloud-*` so changes land through PRs. Do not restrict branch
  creation on that pattern: the *Create release branch* workflow creates the branch with the
  default `GITHUB_TOKEN`, which is what keeps the creation from triggering a build.
- Make `releaseBranchGuard` a required status check wherever the build's jobs are required. It
  is the entry job of the version chain (`generateVersion`, the image and chart pushes, the tag
  job); if it fails, those are skipped, and a skipped check counts as satisfied unless the guard
  itself is required. `test-render-chart` and `validate-setup-config` do not depend on it and
  run regardless.
- `/hotfix` reads deployed versions through `clickgres-platform`'s
  `reusable-resolve-clickplane-versions.yml`, which needs the ClickPlane and Tailscale secrets
  the deploy workflows already use. It acts through the `WORKFLOW_AUTH` GitHub App, which needs
  contents write (pushing hotfix branches), pull requests write (opening the PRs), issues write
  (labels) and organization members read (the team check). A missing members-read scope makes
  the team lookup return 404, which reads as "not a member" for everyone.

## Housekeeping

Release branches are created only on demand, so there are few of them. Delete a branch once
the next main-line version has reached prod and no further hotfix is expected.
