const assert = require("node:assert/strict");
const releasedAt = require("./release-branch-guard.js");

const context = { repo: { owner: "ClickHouse", repo: "ubicloud" } };

function fakeGithub(tags) {
  const fetched = [];
  return {
    fetched,
    rest: {
      git: {
        async getRef({ ref }) {
          fetched.push(ref);
          if (ref in tags) return { data: { object: { sha: tags[ref] } } };
          throw Object.assign(new Error("Not Found"), { status: 404 });
        },
      },
    },
  };
}

(async () => {
  // branch cut at the prod tag: skip
  {
    const github = fakeGithub({ "tags/clickgres-ubicloud-2.2353.1": "aaa" });
    const result = await releasedAt({ github, context }, "release/clickgres-ubicloud-2.2353.1", "aaa");
    assert.equal(result, "clickgres-ubicloud-2.2353.1");
    assert.deepEqual(github.fetched, ["tags/clickgres-ubicloud-2.2353.1"]);
  }

  // branch pushed by hand with a new commit on it: build
  {
    const github = fakeGithub({ "tags/clickgres-ubicloud-2.2353.1": "aaa" });
    assert.equal(await releasedAt({ github, context }, "release/clickgres-ubicloud-2.2353.1", "bbb"), null);
  }

  // branch named after a hotfix version still checks the line's base tag
  {
    const github = fakeGithub({ "tags/clickgres-ubicloud-2.2353.1": "aaa" });
    assert.equal(await releasedAt({ github, context }, "release/clickgres-ubicloud-2.2353.3050", "aaa"), "clickgres-ubicloud-2.2353.1");
    assert.deepEqual(github.fetched, ["tags/clickgres-ubicloud-2.2353.1"]);
  }

  // base tag missing: build
  {
    const github = fakeGithub({});
    assert.equal(await releasedAt({ github, context }, "release/clickgres-ubicloud-2.2353.1", "aaa"), null);
  }

  // non-conforming branch name: no lookup, build
  {
    const github = fakeGithub({ "tags/clickgres-ubicloud-2.2353.1": "aaa" });
    assert.equal(await releasedAt({ github, context }, "release/clickhouse-2.2353.1", "aaa"), null);
    assert.deepEqual(github.fetched, []);
  }

  // other API errors propagate
  {
    const github = fakeGithub({});
    github.rest.git.getRef = async () => { throw Object.assign(new Error("boom"), { status: 500 }); };
    await assert.rejects(releasedAt({ github, context }, "release/clickgres-ubicloud-2.2353.1", "aaa"), /boom/);
  }

  console.log("release-branch-guard: all tests passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
