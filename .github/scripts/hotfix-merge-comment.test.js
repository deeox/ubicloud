const assert = require("node:assert/strict");
const commentHotfixVersion = require("./hotfix-merge-comment.js");

const context = { repo: { owner: "ClickHouse", repo: "ubicloud" } };
const repoUrl = "https://github.com/ClickHouse/ubicloud";

function fakeGithub(prs, existingComments = []) {
  const comments = [];
  const asked = [];
  return {
    comments,
    asked,
    rest: {
      repos: {
        async listPullRequestsAssociatedWithCommit(args) {
          asked.push(args);
          return { data: prs };
        },
      },
      issues: {
        async listComments(args) {
          asked.push(args);
          return { data: existingComments };
        },
        async createComment(args) {
          comments.push(args);
          return { data: {} };
        },
      },
    },
  };
}

const input = {
  sha: "ab12cd3ef4567890ab12cd3ef4567890ab12cd3e",
  branch: "release/clickgres-ubicloud-2.2353.1",
  version: "2.2353.3050",
  runUrl: `${repoUrl}/actions/runs/36061515636`,
  repoUrl,
};

(async () => {
  // exactly the PR whose merge commit was built, not others associated with the commit
  {
    const github = fakeGithub([
      { number: 830, merged_at: "2026-09-24T12:00:00Z", base: { ref: input.branch }, merge_commit_sha: input.sha },
      { number: 831, merged_at: "2026-09-24T13:00:00Z", base: { ref: input.branch }, merge_commit_sha: "other" },
      { number: 832, merged_at: null, base: { ref: input.branch }, merge_commit_sha: input.sha },
      { number: 833, merged_at: "2026-09-24T12:00:00Z", base: { ref: "clickhouse" }, merge_commit_sha: input.sha },
    ]);
    const result = await commentHotfixVersion({ github, context }, input);
    assert.deepEqual(result, [830]);
    assert.deepEqual(github.asked, [
      { owner: "ClickHouse", repo: "ubicloud", commit_sha: input.sha },
      { owner: "ClickHouse", repo: "ubicloud", issue_number: 830, per_page: 100 },
    ]);
    assert.equal(github.comments.length, 1);
    const { issue_number, body } = github.comments[0];
    assert.equal(issue_number, 830);
    assert.match(body, /^Merged as hotfix \*\*`2\.2353\.3050`\*\* on `release\/clickgres-ubicloud-2\.2353\.1`\./);
    assert.match(body, /\[GitHub release\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/releases\/tag\/clickgres-ubicloud-2\.2353\.3050\)/);
    assert.match(body, /\[build run\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/actions\/runs\/36061515636\)/);
    assert.match(body, /Deploy `2\.2353\.3050` to the environment running this line in ClickPlane\./);
  }

  // a direct push with no PR comments nothing
  {
    const github = fakeGithub([]);
    assert.deepEqual(await commentHotfixVersion({ github, context }, input), []);
    assert.equal(github.comments.length, 0);
  }

  // a re-run of the same build does not post the same comment twice
  {
    const pr = { number: 830, merged_at: "2026-09-24T12:00:00Z", base: { ref: input.branch }, merge_commit_sha: input.sha };
    const github = fakeGithub([pr], [{ body: "Merged as hotfix **`2.2353.3050`** on `release/clickgres-ubicloud-2.2353.1`.\n\nolder text" }]);
    assert.deepEqual(await commentHotfixVersion({ github, context }, input), []);
    assert.equal(github.comments.length, 0);
  }

  console.log("hotfix-merge-comment: all tests passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
