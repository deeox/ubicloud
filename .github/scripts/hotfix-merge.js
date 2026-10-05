// Only the PR merged into `branch` with `merge_commit_sha === sha` qualifies; other PRs that
// GitHub associates with the commit (for example one that later included it) do not.
async function mergedPrFor({ github, context }, { sha, branch }) {
  const { data: prs } = await github.rest.repos.listPullRequestsAssociatedWithCommit({ ...context.repo, commit_sha: sha });
  return prs.find((pr) => pr.merged_at && pr.base.ref === branch && pr.merge_commit_sha === sha) ?? null;
}

// The build workflow's jobs this module reads from `needs` by id, besides generateVersion: the
// label lookup and the release job per environment. Their results are reported on the release
// side of the comment, not as chain jobs, because none of them decides whether the version was
// published. hotfix-merge.test.js checks the ids against the workflow. The release jobs'
// `release` and `release_url` outputs are clickgres-platform's reusable-deploy-clickplane.yml
// contract, which nothing here can pin; a success without them is rendered as such.
const LOOKUP_JOB = "hotfixEnvironments";
const RELEASE_JOBS = { production: "releaseProduction", staging: "releaseStaging" };

// Where the line runs, from the hotfix-<env> labels /hotfix put on the PR (the by-hand path
// adds them itself). Fixed order, matching the hotfix PR title's, so comments read the same
// every time.
function environmentsOf(pr) {
  const names = new Set(pr.labels.map((label) => label.name));
  return Object.keys(RELEASE_JOBS).filter((environment) => names.has(`hotfix-${environment}`));
}

// `needs` is the comment job's toJSON(needs): every job of the build chain with its result and
// outputs, in the order of the comment job's needs list. `lookup` is the label lookup's
// result, `environments` what it read from the PR, and `releases` the release job's result
// for each of them.
function outcomeFromNeeds(needs) {
  const aside = new Set([LOOKUP_JOB, ...Object.values(RELEASE_JOBS)]);
  const environments = JSON.parse(needs[LOOKUP_JOB].outputs.environments || "[]");
  return {
    version: needs.generateVersion.outputs.VERSION_TAG ?? "",
    jobs: Object.entries(needs).filter(([name]) => !aside.has(name)).map(([name, job]) => ({ name, result: job.result })),
    lookup: needs[LOOKUP_JOB].result,
    environments,
    releases: environments.map((environment) => {
      const job = needs[RELEASE_JOBS[environment]];
      return { environment, result: job.result, id: job.outputs.release ?? "", url: job.outputs.release_url ?? "" };
    }),
  };
}

function renderRelease(r, runUrl) {
  if (r.result === "success" && r.id && r.url) return `- ${r.environment}: ClickPlane release [\`${r.id}\`](${r.url}) created, not started. Review it and start it there.`;
  if (r.result === "success") return `- ${r.environment}: ClickPlane release created, not started, but the release job returned no id or link; find it in ClickPlane's release list or the [build run](${runUrl}).`;
  return `- ${r.environment}: ClickPlane release not created (${r.result}); see the [build run](${runUrl}) and create it by hand, or re-run the failed job.`;
}

function renderReleases({ runUrl, lookup, environments, releases }) {
  if (lookup !== "success") return [`- The PR's environment labels could not be read (${lookup}), so no ClickPlane release was created. Re-run the failed job, which re-runs the release jobs behind it, or create the release in ClickPlane by hand.`];
  if (environments.length === 0) return ["- No `hotfix-production` or `hotfix-staging` label on this PR, so no ClickPlane release was created. Create it in ClickPlane by hand, or add the label and re-run all jobs, which rebuilds the same version."];
  return releases.map((r) => renderRelease(r, runUrl));
}

// Every chain job green means every tagVersion leg ran, so images, charts, the three tags and
// the GitHub release exist and the version is published whatever happened on the release
// side. Anything short of that and the version is not fully tagged: tagVersion was skipped or
// one of its legs failed. Re-running the failed jobs completes it, since tag creation updates
// an existing tag.
function renderOutcome({ branch, runUrl, repoUrl, version, jobs, lookup, environments, releases }) {
  const notGreen = jobs.filter((j) => j.result !== "success");
  if (notGreen.length === 0) {
    const where = renderReleases({ runUrl, lookup, environments, releases });
    return [
      `Merged as hotfix **\`${version}\`** on \`${branch}\`.`,
      "",
      `Images, charts and git tags \`clickgres-*-${version}\` are published: [GitHub release](${repoUrl}/releases/tag/clickgres-ubicloud-${version}), [build run](${runUrl}).`,
      "",
      ...where,
    ].join("\n");
  }
  const built = version ? `Hotfix build of **\`${version}\`** on \`${branch}\` failed.` : `Hotfix build on \`${branch}\` failed.`;
  return [
    built,
    "",
    ...notGreen.map((j) => `- ${j.name}: ${j.result}`),
    "",
    `Not fully tagged or released. See the [build run](${runUrl}): re-run the failed jobs to finish this version, or push again for a new one.`,
  ].join("\n");
}

// Posts the outcome on the merged PR and returns its number, or null when there is no such PR
// or the same outcome is already there. A different outcome for the same run (a re-run that
// went green) is posted.
async function commentOutcome({ github, context }, { sha, branch, runUrl, repoUrl, needs }) {
  const pr = await mergedPrFor({ github, context }, { sha, branch });
  if (!pr) return null;
  const body = renderOutcome({ branch, runUrl, repoUrl, ...outcomeFromNeeds(needs) });
  const { data: existing } = await github.rest.issues.listComments({ ...context.repo, issue_number: pr.number, per_page: 100 });
  if (existing.some((c) => c.body === body)) return null;
  await github.rest.issues.createComment({ ...context.repo, issue_number: pr.number, body });
  return pr.number;
}

module.exports = { LOOKUP_JOB, RELEASE_JOBS, mergedPrFor, environmentsOf, outcomeFromNeeds, renderOutcome, commentOutcome };
