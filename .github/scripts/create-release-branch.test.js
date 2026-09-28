const assert = require("node:assert/strict");
const createReleaseBranch = require("./create-release-branch.js");

const repo = { owner: "ClickHouse", repo: "ubicloud" };
const context = { repo };

// `branchExists` makes createRef reject the way GitHub does for a ref that is already there;
// `createRefError` injects any other rejection.
function fakeGithub({ tagSha, branchExists, createRefError }) {
  const created = [];
  const fetched = [];
  const notFound = () => Object.assign(new Error("Not Found"), { status: 404 });
  return {
    created,
    fetched,
    rest: {
      git: {
        async getRef({ ref }) {
          fetched.push(ref);
          if (ref.startsWith("tags/")) {
            if (!tagSha) throw notFound();
            return { data: { object: { sha: tagSha } } };
          }
          if (ref.startsWith("heads/")) {
            if (!branchExists) throw notFound();
            return { data: { object: { sha: "deadbeef" } } };
          }
          throw new Error(`unexpected ref ${ref}`);
        },
        async createRef(args) {
          if (createRefError) throw createRefError;
          if (branchExists) throw Object.assign(new Error("Reference already exists"), { status: 422 });
          created.push(args);
          return { data: {} };
        },
      },
    },
  };
}

async function rejects(promise, pattern) {
  await assert.rejects(promise, (err) => {
    assert.match(err.message, pattern);
    return true;
  });
}

(async () => {
  for (const bad of ["v2.2353.1", "2.2353", "2.2353.1-pr-5", "", "clickgres-ubicloud-2.2353.1"]) {
    const github = fakeGithub({ tagSha: "abc" });
    await rejects(createReleaseBranch({ github, context }, bad), /version must look like/);
    assert.equal(github.created.length, 0, `created a ref for ${JSON.stringify(bad)}`);
  }

  // a hotfix version maps to its line's branch; only the tag is looked up before creating
  {
    const github = fakeGithub({ tagSha: "abc123", branchExists: false });
    const result = await createReleaseBranch({ github, context }, "2.2353.3050");
    assert.deepEqual(result, { branch: "release/clickgres-ubicloud-2.2353.1", sha: "abc123" });
    assert.deepEqual(github.fetched, ["tags/clickgres-ubicloud-2.2353.1"]);
  }

  {
    const github = fakeGithub({ tagSha: null });
    await rejects(createReleaseBranch({ github, context }, "2.2353.1"), /tag clickgres-ubicloud-2\.2353\.1 does not exist/);
    assert.equal(github.created.length, 0);
  }

  // an existing branch, whether it was there all along or a concurrent run won the race, is
  // the same typed error
  {
    const github = fakeGithub({ tagSha: "abc123", branchExists: true });
    await assert.rejects(createReleaseBranch({ github, context }, "2.2353.1"), (err) => {
      assert.match(err.message, /release\/clickgres-ubicloud-2\.2353\.1 already exists/);
      assert.equal(err.code, "branch_exists", "callers classify this case by code, not message text");
      return true;
    });
    assert.equal(github.created.length, 0);
    assert.deepEqual(github.fetched, ["tags/clickgres-ubicloud-2.2353.1", "heads/release/clickgres-ubicloud-2.2353.1"], "the branch is looked up only to classify the rejection");
  }

  // any other createRef rejection propagates untouched
  {
    const createRefError = Object.assign(new Error("Object does not exist"), { status: 422 });
    const github = fakeGithub({ tagSha: "abc123", branchExists: false, createRefError });
    await assert.rejects(createReleaseBranch({ github, context }, "2.2353.1"), (err) => {
      assert.equal(err, createRefError);
      assert.equal(err.code, undefined);
      return true;
    });
  }

  {
    const github = fakeGithub({ tagSha: "abc123", branchExists: false });
    const result = await createReleaseBranch({ github, context }, "2.2353.1");
    assert.deepEqual(result, { branch: "release/clickgres-ubicloud-2.2353.1", sha: "abc123" });
    assert.deepEqual(github.created, [
      { owner: "ClickHouse", repo: "ubicloud", ref: "refs/heads/release/clickgres-ubicloud-2.2353.1", sha: "abc123" },
    ]);
  }

  console.log("create-release-branch: all tests passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
