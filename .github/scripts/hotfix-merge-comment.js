// Only the PR merged into `branch` with `merge_commit_sha === sha` qualifies; other PRs that
// GitHub associates with the commit (for example one that later included it) do not.
module.exports = async ({ github, context }, { sha, branch, version, runUrl, repoUrl }) => {
  const repo = context.repo;
  const { data: prs } = await github.rest.repos.listPullRequestsAssociatedWithCommit({ ...repo, commit_sha: sha });
  const merged = prs.filter((pr) => pr.merged_at && pr.base.ref === branch && pr.merge_commit_sha === sha);
  const body = [
    `Merged as hotfix **\`${version}\`** on \`${branch}\`.`,
    "",
    `Images, charts and git tags \`clickgres-*-${version}\` are published: [GitHub release](${repoUrl}/releases/tag/clickgres-ubicloud-${version}), [build run](${runUrl}).`,
    "",
    `Deploy \`${version}\` to the environment running this line in ClickPlane.`,
  ].join("\n");
  // A re-run of the same build (same run_number, so same version) must not comment twice.
  const headline = body.split("\n")[0];
  const commented = [];
  for (const pr of merged) {
    const { data: existing } = await github.rest.issues.listComments({ ...repo, issue_number: pr.number, per_page: 100 });
    if (existing.some((c) => c.body.startsWith(headline))) continue;
    await github.rest.issues.createComment({ ...repo, issue_number: pr.number, body });
    commented.push(pr.number);
  }
  return commented;
};
