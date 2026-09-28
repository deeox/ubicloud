const assert = require("node:assert/strict");
const hotfix = require("./hotfix-command.js");

const context = { repo: { owner: "ClickHouse", repo: "ubicloud" } };
const repoUrl = "https://github.com/ClickHouse/ubicloud";
const runUrl = `${repoUrl}/actions/runs/36070000000`;
const notFound = () => Object.assign(new Error("Not Found"), { status: 404 });

function pureTests() {
  // command parsing: bare command resolves from ClickPlane, arguments are explicit versions
  assert.deepEqual(hotfix.parseCommand("/hotfix"), { versions: [] });
  assert.equal(hotfix.parseCommand("/hotfix  \n"), null, "the workflow gate admits only `/hotfix` or `/hotfix <args>`; the parser is no looser");
  assert.deepEqual(hotfix.parseCommand("/hotfix 2.2353.3050 2.2985.1"), { versions: ["2.2353.3050", "2.2985.1"] });
  assert.equal(hotfix.parseCommand("please /hotfix this"), null);
  assert.equal(hotfix.parseCommand("/hotfixes"), null);
  assert.equal(hotfix.parseCommand("/hotfix v2"), null, "malformed versions reject the whole command");

  // distinct lines, ascending, from any patch
  assert.deepEqual(hotfix.linesFor(["2.2985.1", "2.2353.3050", "2.2353.1"]), ["2.2353", "2.2985"]);
  assert.deepEqual(hotfix.linesFor([]), []);
  assert.deepEqual(hotfix.linesFor(["", null, "2.2353.3051-pr-9", "2.2985.1", undefined]), ["2.2985"], "values ClickPlane may report for an undeployed or PR build are skipped, not thrown on");

  // PR eligibility
  assert.equal(hotfix.ineligible({ merged_at: "2026-09-25T10:00:00Z", base: { ref: "clickhouse" } }), null);
  assert.match(hotfix.ineligible({ merged_at: null, base: { ref: "clickhouse" } }), /not merged/);
  assert.match(hotfix.ineligible({ merged_at: "2026-09-25T10:00:00Z", base: { ref: "release/clickgres-ubicloud-2.2353.1" } }), /targets `release\/clickgres-ubicloud-2\.2353\.1`, not `clickhouse`/);

  // branch names
  assert.deepEqual(hotfix.branchesFor("2.2353", 846), { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" });

  // PR body
  const body = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "Fix walreceiver squatting on pgbouncer ports" }, mergeSha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", runUrl, repoUrl, conflicts: [] });
  assert.match(body, /Hotfix of #846 \(Fix walreceiver squatting on pgbouncer ports\) for line `2\.2353`/);
  assert.match(body, /cherry-pick of \[`c0ffee1`\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/commit\/c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5\) onto `release\/clickgres-ubicloud-2\.2353\.1`/);
  assert.match(body, /\[\/hotfix run\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/actions\/runs\/36070000000\)/);
  assert.doesNotMatch(body, /conflict/i);
  const conflicted = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "t" }, mergeSha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", runUrl, repoUrl, conflicts: ["lib/a.rb", "spec/a_spec.rb"] });
  assert.match(conflicted, /^\*\*Conflicts\.\*\* The cherry-pick did not apply cleanly; the conflict markers are committed as-is in `lib\/a\.rb`, `spec\/a_spec\.rb`\. Resolve them and push before marking this PR ready\.\n\n/, "conflict warning leads the body");

  // summary comment on the original PR
  const summary = hotfix.renderSummary([
    { line: "2.2353", pr: { number: 900, html_url: `${repoUrl}/pull/900`, draft: false }, conflicts: [] },
    { line: "2.2985", pr: { number: 901, html_url: `${repoUrl}/pull/901`, draft: true }, conflicts: ["lib/a.rb"] },
    { line: "2.3000", error: "tag clickgres-ubicloud-2.3000.1 does not exist; pass the version currently deployed to prod" },
    { line: "2.3100", existing: true, pr: { number: 777, html_url: `${repoUrl}/pull/777` } },
    { line: "2.3200", releaseBranch: "release/clickgres-ubicloud-2.3200.1", hotfixBranch: "hotfix/2.3200/pr-846", existing: true, pr: null },
    { line: "2.3300", releaseBranch: "release/clickgres-ubicloud-2.3300.1", applied: true },
    { line: "2.1976", pr: { number: 902, html_url: `${repoUrl}/pull/902` }, conflicts: [], bootstrap: true },
  ], runUrl, []);
  assert.match(summary, /- `2\.3100`: \[#777\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/777\) already open, left untouched\n/);
  assert.match(summary, /- `2\.3200`: branch `hotfix\/2\.3200\/pr-846` already exists with no open PR; open one against `release\/clickgres-ubicloud-2\.3200\.1`, or delete the branch and run `\/hotfix` again/);
  assert.match(summary, /- `2\.2353`: \[#900\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/900\) ready for review\n/);
  assert.match(summary, /- `2\.2985`: \[#901\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/901\) draft with conflicts in `lib\/a\.rb`\n/);
  assert.match(summary, /- `2\.3000`: failed: tag clickgres-ubicloud-2\.3000\.1 does not exist/);
  assert.match(summary, /- `2\.3300`: already on `release\/clickgres-ubicloud-2\.3300\.1`; nothing to do/);
  assert.match(summary, /- `2\.1976`: \[#902\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/902\) ready for review; the release branch predates the hotfix flow, so this PR gets no build until it also carries the workflows \(HOTFIXING\.md, Prerequisites\)/);
  assert.match(summary, /\[run\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/actions\/runs\/36070000000\)/);
  assert.doesNotMatch(summary, /ClickPlane reported/, "no ignored environments, no extra lines");

  const partial = hotfix.renderSummary(
    [{ line: "2.2353", pr: { number: 900, html_url: `${repoUrl}/pull/900` }, conflicts: [] }],
    runUrl,
    [{ environment: "staging", reason: 'ClickPlane reported `{"clickgres-api":""}`' }],
  );
  assert.match(partial, /- `2\.2353`: \[#900\]/);
  assert.match(partial, /- staging: no hotfix PR opened; ClickPlane reported `\{"clickgres-api":""\}`/, "a dropped environment is named in the comment");
}

// exec fake: scripted results keyed by the joined command line; unknown commands succeed silently.
function fakeExec(script) {
  const calls = [];
  return {
    calls,
    async exec(cmd, args = [], options = {}) {
      const line = [cmd, ...args].join(" ");
      calls.push(line);
      const result = script[line] || { code: 0, stdout: "" };
      if (result.stdout && options.listeners?.stdout) options.listeners.stdout(Buffer.from(result.stdout));
      if (result.code !== 0 && !options.ignoreReturnCode) throw new Error(`${line} exited ${result.code}`);
      return result.code;
    },
  };
}

const absent = { "git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846": { code: 2 } };
const noPick = { "git rev-parse -q --verify CHERRY_PICK_HEAD": { code: 1 } };

async function cherryPickTests() {
  // clean pick on a squash merge (one parent): no -m, no conflicts
  {
    const exec = fakeExec({ ...absent });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 });
    assert.deepEqual(result, { conflicts: [] });
    assert.deepEqual(exec.calls, [
      "git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846",
      "git fetch origin release/clickgres-ubicloud-2.2353.1:refs/remotes/origin/release/clickgres-ubicloud-2.2353.1",
      "git checkout -B hotfix/2.2353/pr-846 origin/release/clickgres-ubicloud-2.2353.1",
      "git cherry-pick -x abc",
      "git push origin hotfix/2.2353/pr-846",
    ]);
  }

  // merge commit (two parents) picks with -m 1
  {
    const exec = fakeExec({ ...absent });
    await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 2 });
    assert.ok(exec.calls.includes("git cherry-pick -x -m 1 abc"));
  }

  // conflict: record the files, commit the markers, still push
  {
    const exec = fakeExec({
      ...absent,
      "git cherry-pick -x abc": { code: 1, stdout: "" },
      "git diff --name-only --diff-filter=U": { code: 0, stdout: "lib/a.rb\nspec/a_spec.rb\n" },
    });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 });
    assert.deepEqual(result, { conflicts: ["lib/a.rb", "spec/a_spec.rb"] });
    assert.deepEqual(exec.calls.slice(3), [
      "git cherry-pick -x abc",
      "git diff --name-only --diff-filter=U",
      "git add -- lib/a.rb spec/a_spec.rb",
      "git -c core.editor=true cherry-pick --continue",
      "git push origin hotfix/2.2353/pr-846",
    ]);
  }

  // a re-run never touches a hotfix branch that already exists
  {
    const exec = fakeExec({});
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 });
    assert.deepEqual(result, { existing: true });
    assert.deepEqual(exec.calls, ["git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846"]);
  }

  // an ls-remote that fails for any reason other than "no such branch" is an error, not "absent"
  {
    const exec = fakeExec({ "git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846": { code: 128 } });
    await assert.rejects(hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 }), /ls-remote for hotfix\/2\.2353\/pr-846 failed \(exit 128\)/);
    assert.deepEqual(exec.calls, ["git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846"], "nothing else is attempted");
  }

  // a pick whose changes are already on the branch (exit 1, nothing unmerged, pick left in
  // progress) is aborted and reported as applied, not as a failure
  {
    const exec = fakeExec({
      ...absent,
      "git cherry-pick -x abc": { code: 1 },
      "git diff --name-only --diff-filter=U": { code: 0, stdout: "" },
      "git rev-parse -q --verify CHERRY_PICK_HEAD": { code: 0, stdout: "abc\n" },
    });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 });
    assert.deepEqual(result, { applied: true });
    assert.deepEqual(exec.calls.slice(3), [
      "git cherry-pick -x abc",
      "git diff --name-only --diff-filter=U",
      "git rev-parse -q --verify CHERRY_PICK_HEAD",
      "git cherry-pick --abort",
    ]);
  }

  // a pick that never started (bad sha: no pick in progress) is reported, not committed
  {
    const exec = fakeExec({ ...absent, "git cherry-pick -x abc": { code: 128 }, "git diff --name-only --diff-filter=U": { code: 0, stdout: "" }, ...noPick });
    await assert.rejects(hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", mergeSha: "abc", parents: 1 }), /cherry-pick of abc failed without conflicts/);
    assert.ok(!exec.calls.some((c) => c.startsWith("git push")), "nothing is pushed");
  }
}

function fakeGithub({ existingPrs = [] } = {}) {
  const created = [];
  const labeled = [];
  const comments = [];
  return {
    created,
    labeled,
    comments,
    rest: {
      pulls: {
        async list({ head, state }) {
          assert.equal(state, "open");
          return { data: existingPrs.filter((pr) => `ClickHouse:${pr.head.ref}` === head) };
        },
        async create(args) {
          created.push(args);
          return { data: { number: 900, html_url: `${repoUrl}/pull/900`, draft: args.draft } };
        },
      },
      issues: {
        async addLabels(args) {
          labeled.push(args);
          return { data: {} };
        },
        async createComment(args) {
          comments.push(args);
          return { data: {} };
        },
      },
    },
  };
}

async function openHotfixPrTests() {
  const original = { number: 846, title: "Fix walreceiver squatting on pgbouncer ports", html_url: `${repoUrl}/pull/846` };
  const plan = { line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" };

  // opens a PR against the release branch, draft when conflicted, labeled
  {
    const github = fakeGithub();
    const pr = await hotfix.openHotfixPr({ github, context }, { ...plan, original, mergeSha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", runUrl, repoUrl, conflicts: ["lib/a.rb"] });
    assert.equal(pr.number, 900);
    assert.equal(github.created.length, 1);
    const c = github.created[0];
    assert.equal(c.base, "release/clickgres-ubicloud-2.2353.1");
    assert.equal(c.head, "hotfix/2.2353/pr-846");
    assert.equal(c.title, "[hotfix 2.2353] Fix walreceiver squatting on pgbouncer ports");
    assert.equal(c.draft, true);
    assert.match(c.body, /^\*\*Conflicts\.\*\*/);
    assert.deepEqual(github.labeled, [{ owner: "ClickHouse", repo: "ubicloud", issue_number: 900, labels: ["release-hotfix"] }]);
  }

  // a clean pick opens a ready PR without the conflict warning
  {
    const github = fakeGithub();
    const pr = await hotfix.openHotfixPr({ github, context }, { ...plan, original, mergeSha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", runUrl, repoUrl, conflicts: [] });
    assert.equal(pr.draft, false);
    assert.equal(github.created[0].draft, false);
    assert.doesNotMatch(github.created[0].body, /Conflicts\./);
  }
}

// `flowless` names release branches whose build workflow predates the hotfix flow (no
// release-branch trigger); every other branch carries the current workflow.
function planGithub({ pr, parents = 1, tags = {}, branches = {}, flowless = [] }) {
  const created = [];
  const oldWorkflow = "on:\n  pull_request:\n    branches:\n      - clickhouse\n";
  const newWorkflow = "on:\n  pull_request:\n    branches:\n      - clickhouse\n      - 'release/clickgres-ubicloud-*'\n";
  return {
    created,
    rest: {
      pulls: { async get() { return { data: pr }; } },
      repos: {
        async getCommit() { return { data: { parents: new Array(parents).fill({}) } }; },
        async getContent({ path, ref }) {
          assert.equal(path, ".github/workflows/ch-internal-build-ubicloud.yml");
          const yaml = flowless.includes(ref) ? oldWorkflow : newWorkflow;
          return { data: { content: Buffer.from(yaml).toString("base64") } };
        },
      },
      git: {
        async getRef({ ref }) {
          const table = ref.startsWith("tags/") ? tags : branches;
          const key = ref.replace(/^(tags|heads)\//, "");
          if (!(key in table)) throw notFound();
          return { data: { object: { sha: table[key] } } };
        },
        async createRef(args) {
          const key = args.ref.replace(/^refs\/heads\//, "");
          if (key in branches) throw Object.assign(new Error("Reference already exists"), { status: 422 });
          created.push(args.ref);
          branches[key] = args.sha;
          return { data: {} };
        },
      },
    },
  };
}

async function planTests() {
  const merged = { number: 846, title: "Fix", html_url: `${repoUrl}/pull/846`, merged_at: "2026-09-25T10:00:00Z", base: { ref: "clickhouse" }, merge_commit_sha: "c0ffee" };

  // ClickPlane versions: prod and staging on different lines, one branch missing, one present
  {
    const github = planGithub({ pr: merged, parents: 2, tags: { "clickgres-ubicloud-2.2353.1": "t1", "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2353.1": "b1" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "success", json: '{"clickgres-api":"2.2353.3050"}' }] });
    assert.deepEqual(result, {
      original: { number: 846, title: "Fix" },
      mergeSha: "c0ffee",
      parents: 2,
      lines: [
        { line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
        { line: "2.2985", releaseBranch: "release/clickgres-ubicloud-2.2985.1", hotfixBranch: "hotfix/2.2985/pr-846" },
      ],
      ignored: [],
    });
    assert.deepEqual(github.created, ["refs/heads/release/clickgres-ubicloud-2.2985.1"], "only the missing release branch is created");
  }

  // a release branch whose build workflow predates the flow is flagged so the summary can say
  // its PR will not build; a branch that carries the flow is not
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.1976.1": "t0", "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.1976.1": "b0" }, flowless: ["release/clickgres-ubicloud-2.1976.1"] });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix 2.1976.1 2.2985.1", prNumber: 846, resolved: [] });
    assert.deepEqual(result.lines.map((l) => [l.line, l.bootstrap]), [["2.1976", true], ["2.2985", undefined]]);
  }

  // explicit versions ignore the resolve outputs; a line whose tag is missing is reported, not fatal
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.2353.1": "t1" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix 2.2353.3050 2.3000.1", prNumber: 846, resolved: [{ environment: "production", result: "skipped", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "skipped", json: "" }] });
    assert.deepEqual(result.lines.map((l) => l.line), ["2.2353", "2.3000"]);
    assert.equal(result.lines[0].error, undefined);
    assert.match(result.lines[1].error, /tag clickgres-ubicloud-2\.3000\.1 does not exist/);
  }

  // ineligible PR and unrecognized command stop before any lookup
  {
    const github = planGithub({ pr: { ...merged, merged_at: null } });
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [] })).error, /not merged/);
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix nope", prNumber: 846, resolved: [] })).error, /Unrecognized command/);
    assert.equal(github.created.length, 0);
  }

  // nothing resolved and nothing named
  {
    const github = planGithub({ pr: merged });
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: "" }, { environment: "staging", result: "success", json: "" }] })).error, /No target versions/);
  }

  // ClickPlane output that is not usable is reported in the error, not thrown past the step
  {
    const github = planGithub({ pr: merged });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":""}' }, { environment: "staging", result: "success", json: "not json" }] });
    assert.match(result.error, /No target versions/);
    assert.match(result.error, /production: ClickPlane reported `\{"clickgres-api":""\}`/, "each environment's raw answer is shown");
    assert.match(result.error, /staging: ClickPlane reported `not json`/);
    assert.equal(github.created.length, 0);
  }

  // a resolve job that ran but printed nothing is a dropped environment too
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2985.1": "b2" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "success", json: "" }] });
    assert.deepEqual(result.lines.map((l) => l.line), ["2.2985"]);
    assert.deepEqual(result.ignored, [{ environment: "staging", reason: "ClickPlane reported nothing" }]);
  }

  // a resolve job that failed is reported as such, not as ClickPlane's answer
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2985.1": "b2" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "failure", json: "" }] });
    assert.deepEqual(result.ignored, [{ environment: "staging", reason: "the staging resolve job did not succeed (failure)" }]);
  }

  // one usable environment is enough; the unusable one is carried as ignored
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2985.1": "b2" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "success", json: '{"clickgres-api":null}' }] });
    assert.deepEqual(result.lines.map((l) => l.line), ["2.2985"]);
    assert.deepEqual(result.ignored, [{ environment: "staging", reason: 'ClickPlane reported `{"clickgres-api":null}`' }]);
  }
}

async function applyTests() {
  const original = { number: 846, title: "Fix" };
  const exec = fakeExec({
    ...absent,
    "git cherry-pick -x abc": { code: 1 },
    "git diff --name-only --diff-filter=U": { code: 0, stdout: "lib/a.rb\n" },
    "git ls-remote --exit-code --heads origin hotfix/2.2985/pr-846": { code: 0, stdout: "deadbeef\trefs/heads/hotfix/2.2985/pr-846\n" },
  });
  const github = fakeGithub({ existingPrs: [{ number: 777, head: { ref: "hotfix/2.2985/pr-846" }, html_url: `${repoUrl}/pull/777`, draft: false }] });
  const results = await hotfix.apply({ github, context, exec }, {
    original,
    mergeSha: "abc",
    parents: 1,
    lines: [
      { line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
      { line: "2.2985", releaseBranch: "release/clickgres-ubicloud-2.2985.1", hotfixBranch: "hotfix/2.2985/pr-846" },
      { line: "2.3000", releaseBranch: "release/clickgres-ubicloud-2.3000.1", hotfixBranch: "hotfix/2.3000/pr-846", error: "tag missing" },
    ],
  }, { runUrl, repoUrl });
  assert.equal(results.length, 3);
  assert.deepEqual(results[0].conflicts, ["lib/a.rb"]);
  assert.equal(results[0].pr.number, 900);
  assert.equal(results[0].pr.draft, true);
  assert.equal(results[1].existing, true);
  assert.equal(results[1].pr.number, 777, "the open PR for the existing branch is reported");
  assert.equal(results[1].releaseBranch, "release/clickgres-ubicloud-2.2985.1", "the summary needs the release branch to say where to open a PR by hand");
  assert.equal(github.created.length, 1, "no PR is created for the existing branch");
  assert.deepEqual(results[2], { line: "2.3000", error: "tag missing" });
  assert.ok(!exec.calls.some((c) => c.includes("2.3000")), "a line that failed planning is never touched");
  assert.deepEqual(hotfix.failedLines(results), ["2.3000"], "one failed line is enough to fail the run");
  assert.deepEqual(hotfix.failedLines(results.slice(0, 2)), []);

  // the bootstrap flag planned for a line travels to its result
  {
    const github2 = fakeGithub();
    const results2 = await hotfix.apply({ github: github2, context, exec: fakeExec({ ...absent }) }, {
      original,
      mergeSha: "abc",
      parents: 1,
      lines: [{ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", bootstrap: true }],
    }, { runUrl, repoUrl });
    assert.equal(results2[0].bootstrap, true);
    assert.equal(results2[0].pr.number, 900, "the PR is still opened");
  }

  // a fix already on the line opens no PR and is not a failure
  {
    const exec2 = fakeExec({ ...absent, "git cherry-pick -x abc": { code: 1 }, "git diff --name-only --diff-filter=U": { code: 0, stdout: "" }, "git rev-parse -q --verify CHERRY_PICK_HEAD": { code: 0, stdout: "abc\n" } });
    const github2 = fakeGithub();
    const results2 = await hotfix.apply({ github: github2, context, exec: exec2 }, {
      original,
      mergeSha: "abc",
      parents: 1,
      lines: [{ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" }],
    }, { runUrl, repoUrl });
    assert.deepEqual(results2, [{ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", applied: true }]);
    assert.equal(github2.created.length, 0);
    assert.deepEqual(hotfix.failedLines(results2), []);
  }

  // a pick that fails without conflicts is aborted by apply so the next line starts clean
  {
    const exec2 = fakeExec({ ...absent, ...noPick, "git cherry-pick -x abc": { code: 128 }, "git diff --name-only --diff-filter=U": { code: 0, stdout: "" } });
    const results2 = await hotfix.apply({ github: fakeGithub(), context, exec: exec2 }, {
      original,
      mergeSha: "abc",
      parents: 1,
      lines: [{ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" }],
    }, { runUrl, repoUrl });
    assert.match(results2[0].error, /failed without conflicts/);
    assert.ok(exec2.calls.includes("git cherry-pick --abort"), "apply leaves the tree clean for the next line");
  }
}

(async () => {
  pureTests();
  await cherryPickTests();
  await openHotfixPrTests();
  await planTests();
  await applyTests();
  console.log("hotfix-command: all tests passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
