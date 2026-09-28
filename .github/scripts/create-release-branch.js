const { lineOf, releaseBranch, baseTag } = require("./release-lines.js");

// Tags are created by the tag workflow with git.createRef pointing at a commit, so a tag ref's
// object sha is the commit sha (lightweight tags).
async function refSha(github, repo, ref) {
  try {
    const { data } = await github.rest.git.getRef({ ...repo, ref });
    return data.object.sha;
  } catch (error) {
    if (error.status === 404) return null;
    throw error;
  }
}

module.exports = async ({ github, context }, version) => {
  const line = lineOf(version);
  if (!line) {
    throw new Error(`version must look like 2.2353.1 (got ${JSON.stringify(version)})`);
  }
  const repo = context.repo;
  const tag = baseTag(line);
  const branch = releaseBranch(line);

  const sha = await refSha(github, repo, `tags/${tag}`);
  if (!sha) throw new Error(`tag ${tag} does not exist; pass the version currently deployed to prod`);

  // Create first and classify the rejection: two runs racing for the same line both get here,
  // and the loser must see the same "already exists" as a run that found the branch up front.
  try {
    await github.rest.git.createRef({ ...repo, ref: `refs/heads/${branch}`, sha });
  } catch (error) {
    if (error.status === 422 && (await refSha(github, repo, `heads/${branch}`))) {
      throw Object.assign(new Error(`branch ${branch} already exists; open hotfix PRs against it`), { code: "branch_exists" });
    }
    throw error;
  }
  return { branch, sha };
};
