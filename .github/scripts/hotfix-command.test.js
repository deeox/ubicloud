const assert = require("node:assert/strict");
const hotfix = require("./hotfix-command.js");

const context = { repo: { owner: "ClickHouse", repo: "ubicloud" } };
const repoUrl = "https://github.com/ClickHouse/ubicloud";
const runUrl = `${repoUrl}/actions/runs/36070000000`;
const notFound = () => Object.assign(new Error("Not Found"), { status: 404 });

function pureTests() {
  // command parsing: bare command resolves from ClickPlane, arguments are explicit versions
  assert.deepEqual(hotfix.parseCommand("/hotfix"), { versions: [], unmerged: false });
  assert.equal(hotfix.parseCommand("/hotfix  \n"), null, "the workflow gate admits only `/hotfix` or `/hotfix <args>`; the parser is no looser");
  assert.deepEqual(hotfix.parseCommand("/hotfix 2.2353.3050 2.2985.1"), { versions: ["2.2353.3050", "2.2985.1"], unmerged: false });
  assert.equal(hotfix.parseCommand("please /hotfix this"), null);
  assert.equal(hotfix.parseCommand("/hotfixes"), null);
  assert.equal(hotfix.parseCommand("/hotfix v2"), null, "malformed versions reject the whole command");
  assert.deepEqual(hotfix.parseCommand("/hotfix unmerged"), { versions: [], unmerged: true });
  assert.deepEqual(hotfix.parseCommand("/hotfix unmerged 2.2353.1"), { versions: ["2.2353.1"], unmerged: true });
  assert.equal(hotfix.parseCommand("/hotfix 2.2353.1 unmerged"), null, "the keyword leads; anywhere else it is a malformed version");
  assert.equal(hotfix.parseCommand("/hotfix unmerged unmerged"), null);

  // distinct lines, ascending, from any patch
  assert.deepEqual(hotfix.linesFor(["2.2985.1", "2.2353.3050", "2.2353.1"]), ["2.2353", "2.2985"]);
  assert.deepEqual(hotfix.linesFor([]), []);
  assert.deepEqual(hotfix.linesFor(["", null, "2.2353.3051-pr-9", "2.2985.1", undefined]), ["2.2985"], "values ClickPlane may report for an undeployed or PR build are skipped, not thrown on");

  // PR eligibility
  const mergedPr = { state: "closed", merged_at: "2026-09-25T10:00:00Z", base: { ref: "clickhouse" } };
  const openPr = { state: "open", merged_at: null, base: { ref: "clickhouse" } };
  const closedPr = { state: "closed", merged_at: null, base: { ref: "clickhouse" } };
  assert.equal(hotfix.ineligible(mergedPr, { unmerged: false }), null);
  assert.match(hotfix.ineligible(openPr, { unmerged: false }), /not merged.*`\/hotfix unmerged`/, "the refusal names the command that would work");
  assert.match(hotfix.ineligible({ ...mergedPr, base: { ref: "release/clickgres-ubicloud-2.2353.1" } }, { unmerged: false }), /targets `release\/clickgres-ubicloud-2\.2353\.1`, not `clickhouse`/);
  assert.equal(hotfix.ineligible(openPr, { unmerged: true }), null);
  assert.match(hotfix.ineligible(mergedPr, { unmerged: true }), /already merged.*`\/hotfix` without `unmerged`/);
  assert.match(hotfix.ineligible(closedPr, { unmerged: true }), /closed without being merged/);
  assert.match(hotfix.ineligible({ ...openPr, base: { ref: "release/clickgres-ubicloud-2.2353.1" } }, { unmerged: true }), /targets `release\/clickgres-ubicloud-2\.2353\.1`, not `clickhouse`/, "the base check comes first in both modes");

  // branch names
  assert.deepEqual(hotfix.branchesFor("2.2353", 846), { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" });

  // PR body
  const body = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "Fix walreceiver squatting on pgbouncer ports" }, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, environments: ["production"], runUrl, repoUrl, conflicts: [] });
  assert.match(body, /Hotfix of #846 \(Fix walreceiver squatting on pgbouncer ports\) for line `2\.2353`, deployed to production: cherry-pick of/);
  assert.match(body, /cherry-pick of \[`c0ffee1`\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/commit\/c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5\) onto `release\/clickgres-ubicloud-2\.2353\.1`/);
  assert.match(body, /\[\/hotfix run\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/actions\/runs\/36070000000\)/);
  assert.doesNotMatch(body, /conflict/i);
  assert.doesNotMatch(body, /unmerged/);
  const conflicted = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "t" }, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, environments: ["staging"], runUrl, repoUrl, conflicts: [{ path: "lib/a.rb", kind: "content" }, { path: "spec/a_spec.rb", kind: "content" }] });
  assert.match(conflicted, /^\*\*Conflicts\.\*\* The cherry-pick did not apply cleanly\. Resolve the files below and push before marking this PR ready\.\n\n- `lib\/a\.rb`: conflict markers committed as-is\.\n- `spec\/a_spec\.rb`: conflict markers committed as-is\.\n\nHotfix of/, "conflict warning leads the body");
  const missing = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "t" }, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, environments: [], runUrl, repoUrl, conflicts: [{ path: "prog/x.rb", kind: "deleted-here" }, { path: "lib/y.rb", kind: "deleted-there" }, { path: "gone.rb", kind: "deleted-both" }, { path: "rel.rb", kind: "added-here" }, { path: "pr.rb", kind: "added-there" }] });
  assert.match(missing, /- `rel\.rb`: added on `release\/clickgres-ubicloud-2\.2353\.1` but unknown to the pick; committed as the branch had it\. Check whether it duplicates a file the pick added under another name\.\n/);
  assert.match(missing, /- `pr\.rb`: added by the pick but unknown to `release\/clickgres-ubicloud-2\.2353\.1`; committed as the pick had it\. Check whether it duplicates a file the branch has under another name\.\n\n/);
  assert.doesNotMatch(missing, /markers/, "no file in this set has markers");
  assert.match(missing, /- `prog\/x\.rb`: not on `release\/clickgres-ubicloud-2\.2353\.1`, so the picked version was committed whole; the fix likely builds on an earlier PR this line lacks\. Cherry-pick that PR onto this branch first, then redo this file on top\.\n/);
  assert.match(missing, /- `lib\/y\.rb`: deleted by the pick but changed on `release\/clickgres-ubicloud-2\.2353\.1`; the branch's version was kept\.\n/);
  assert.match(missing, /- `gone\.rb`: deleted by both the pick and `release\/clickgres-ubicloud-2\.2353\.1`; the deletion was kept\.\n/);
  const unmerged = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "Fix" }, source: { merged: false, sha: "head1234567890abcdef1234567890abcdef1234" }, environments: [], runUrl, repoUrl, conflicts: [] });
  assert.match(unmerged, /Hotfix of #846 \(Fix\) for line `2\.2353`: squash of its unmerged changes at \[`head123`\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/commit\/head1234567890abcdef1234567890abcdef1234\) onto `release\/clickgres-ubicloud-2\.2353\.1`\./);
  assert.match(unmerged, /#846 is not merged into `clickhouse` yet; land it there too, or the fix lives only on this line\./);
  assert.match(unmerged, /for line `2\.2353`: squash/, "a line named on the command has no environment to show");
  const both = hotfix.renderPrBody({ line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", original: { number: 846, title: "Fix" }, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, environments: ["production", "staging"], runUrl, repoUrl, conflicts: [] });
  assert.match(both, /for line `2\.2353`, deployed to production and staging: cherry-pick of/);

  // summary comment on the original PR
  const summary = hotfix.renderSummary([
    { line: "2.2353", environments: ["production"], pr: { number: 900, html_url: `${repoUrl}/pull/900`, draft: false }, conflicts: [] },
    { line: "2.2985", environments: ["production", "staging"], pr: { number: 901, html_url: `${repoUrl}/pull/901`, draft: true }, conflicts: [{ path: "lib/a.rb", kind: "content" }, { path: "prog/x.rb", kind: "deleted-here" }, { path: "lib/y.rb", kind: "deleted-there" }, { path: "gone.rb", kind: "deleted-both" }, { path: "rel.rb", kind: "added-here" }, { path: "pr.rb", kind: "added-there" }] },
    { line: "2.3000", environments: [], error: "tag clickgres-ubicloud-2.3000.1 does not exist; pass the version currently deployed to prod" },
    { line: "2.3100", environments: ["staging"], existing: true, pr: { number: 777, html_url: `${repoUrl}/pull/777` } },
    { line: "2.3200", environments: [], releaseBranch: "release/clickgres-ubicloud-2.3200.1", hotfixBranch: "hotfix/2.3200/pr-846", existing: true, pr: null },
    { line: "2.3300", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.3300.1", applied: true },
    { line: "2.1976", environments: [], pr: { number: 902, html_url: `${repoUrl}/pull/902` }, conflicts: [], bootstrap: true },
  ], runUrl, []);
  assert.match(summary, /- `2\.3100` \(staging\): \[#777\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/777\) already open, left untouched\n/);
  assert.match(summary, /- `2\.3200`: branch `hotfix\/2\.3200\/pr-846` already exists with no open PR; open one against `release\/clickgres-ubicloud-2\.3200\.1`, or delete the branch and run `\/hotfix` again/);
  assert.match(summary, /- `2\.2353` \(production\): \[#900\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/900\) ready for review\n/);
  assert.match(summary, /- `2\.2985` \(production, staging\): \[#901\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/901\) draft with conflicts in `lib\/a\.rb`, `prog\/x\.rb` \(not on the branch\), `lib\/y\.rb` \(deleted by the pick\), `gone\.rb` \(deleted on both sides\), `rel\.rb` \(added on the branch\), `pr\.rb` \(added by the pick\)\n/);
  assert.match(summary, /- `2\.3000`: failed: tag clickgres-ubicloud-2\.3000\.1 does not exist/, "a line named on the command has no environment");
  assert.match(summary, /- `2\.3300` \(production\): already on `release\/clickgres-ubicloud-2\.3300\.1`; nothing to do/);
  assert.match(summary, /- `2\.1976`: \[#902\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/pull\/902\) ready for review; the release branch predates the hotfix flow, so this PR gets no build until it also carries the workflows \(HOTFIXING\.md, Prerequisites\)/);
  assert.match(summary, /\[run\]\(https:\/\/github\.com\/ClickHouse\/ubicloud\/actions\/runs\/36070000000\)/);
  assert.doesNotMatch(summary, /ClickPlane reported/, "no ignored environments, no extra lines");

  const partial = hotfix.renderSummary(
    [{ line: "2.2353", environments: ["production"], pr: { number: 900, html_url: `${repoUrl}/pull/900` }, conflicts: [] }],
    runUrl,
    [{ environment: "staging", reason: 'ClickPlane reported `{"clickgres-api":""}`' }],
  );
  assert.match(partial, /- `2\.2353` \(production\): \[#900\]/);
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
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } });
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
    await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 2 } });
    assert.ok(exec.calls.includes("git cherry-pick -x -m 1 abc"));
  }

  // the squash of an unmerged PR: exactly the planned head sha is fetched, so a push after
  // the command changes nothing, and the commit is the head's tree over its merge base with
  // clickhouse, which is what a squash merge would land
  {
    const exec = fakeExec({
      "git merge-base origin/clickhouse head1": { code: 0, stdout: "base1\n" },
      "git commit-tree head1^{tree} -p base1 -m Fix (#846) -m Squash of the unmerged PR #846 at head1, picked by /hotfix unmerged.": { code: 0, stdout: "squash1\n" },
    });
    assert.equal(await hotfix.squashOfHead(exec, { sha: "head1", original: { number: 846, title: "Fix" } }), "squash1");
    assert.deepEqual(exec.calls, [
      "git fetch origin clickhouse:refs/remotes/origin/clickhouse head1",
      "git merge-base origin/clickhouse head1",
      "git commit-tree head1^{tree} -p base1 -m Fix (#846) -m Squash of the unmerged PR #846 at head1, picked by /hotfix unmerged.",
    ]);
  }

  // an unmerged source is picked by its prebuilt squash, without -x: the squash commit is
  // reachable from nothing, so its sha would point nowhere
  {
    const exec = fakeExec({ ...absent });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: false, sha: "head1", squash: "squash1" } });
    assert.deepEqual(result, { conflicts: [] });
    assert.deepEqual(exec.calls.slice(3), ["git cherry-pick squash1", "git push origin hotfix/2.2353/pr-846"]);
  }

  // conflict: record the files, commit the markers, still push
  {
    const exec = fakeExec({
      ...absent,
      "git cherry-pick -x abc": { code: 1, stdout: "" },
      "git status --porcelain -z --no-renames": { code: 0, stdout: "UU lib/a.rb\0M  lib/b.rb\0UU spec/a_spec.rb\0" },
    });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } });
    assert.deepEqual(result, { conflicts: [{ path: "lib/a.rb", kind: "content" }, { path: "spec/a_spec.rb", kind: "content" }] }, "a cleanly merged file is not a conflict");
    assert.deepEqual(exec.calls.slice(3), [
      "git cherry-pick -x abc",
      "git status --porcelain -z --no-renames",
      "git add -- lib/a.rb spec/a_spec.rb",
      "git -c core.editor=true cherry-pick --continue",
      "git push origin hotfix/2.2353/pr-846",
    ]);
  }

  // conflicts without markers: a file one side deleted or only one side added leaves the
  // working tree holding that side's whole file, or nothing when both deleted it, so the kind
  // is recorded for the PR body to explain what was committed
  {
    const exec = fakeExec({
      ...absent,
      "git cherry-pick -x abc": { code: 1 },
      "git status --porcelain -z --no-renames": { code: 0, stdout: "DU prog/x.rb\0UD lib/y.rb\0DD gone.rb\0AU rel.rb\0UA pr.rb\0" },
    });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } });
    assert.deepEqual(result, { conflicts: [
      { path: "prog/x.rb", kind: "deleted-here" },
      { path: "lib/y.rb", kind: "deleted-there" },
      { path: "gone.rb", kind: "deleted-both" },
      { path: "rel.rb", kind: "added-here" },
      { path: "pr.rb", kind: "added-there" },
    ] });
    assert.ok(exec.calls.includes("git add -- prog/x.rb lib/y.rb gone.rb rel.rb pr.rb"));
  }

  // a re-run never touches a hotfix branch that already exists
  {
    const exec = fakeExec({});
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } });
    assert.deepEqual(result, { existing: true });
    assert.deepEqual(exec.calls, ["git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846"]);
  }

  // an ls-remote that fails for any reason other than "no such branch" is an error, not "absent"
  {
    const exec = fakeExec({ "git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846": { code: 128 } });
    await assert.rejects(hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } }), /ls-remote for hotfix\/2\.2353\/pr-846 failed \(exit 128\)/);
    assert.deepEqual(exec.calls, ["git ls-remote --exit-code --heads origin hotfix/2.2353/pr-846"], "nothing else is attempted");
  }

  // a pick whose changes are already on the branch (exit 1, nothing unmerged, pick left in
  // progress) is aborted and reported as applied, not as a failure
  {
    const exec = fakeExec({
      ...absent,
      "git cherry-pick -x abc": { code: 1 },
      "git status --porcelain -z --no-renames": { code: 0, stdout: "" },
      "git rev-parse -q --verify CHERRY_PICK_HEAD": { code: 0, stdout: "abc\n" },
    });
    const result = await hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } });
    assert.deepEqual(result, { applied: true });
    assert.deepEqual(exec.calls.slice(3), [
      "git cherry-pick -x abc",
      "git status --porcelain -z --no-renames",
      "git rev-parse -q --verify CHERRY_PICK_HEAD",
      "git cherry-pick --abort",
    ]);
  }

  // a pick that never started (bad sha: no pick in progress) is reported, not committed
  {
    const exec = fakeExec({ ...absent, "git cherry-pick -x abc": { code: 128 }, "git status --porcelain -z --no-renames": { code: 0, stdout: "" }, ...noPick });
    await assert.rejects(hotfix.cherryPick(exec, { releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", source: { merged: true, sha: "abc", parents: 1 } }), /cherry-pick of abc failed without conflicts/);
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
  const plan = { line: "2.2353", releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", environments: ["production"] };

  // opens a PR against the release branch, draft when conflicted, titled and labeled with
  // the environment the line runs in
  {
    const github = fakeGithub();
    const pr = await hotfix.openHotfixPr({ github, context }, { ...plan, original, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, runUrl, repoUrl, conflicts: [{ path: "lib/a.rb", kind: "content" }] });
    assert.equal(pr.number, 900);
    assert.equal(github.created.length, 1);
    const c = github.created[0];
    assert.equal(c.base, "release/clickgres-ubicloud-2.2353.1");
    assert.equal(c.head, "hotfix/2.2353/pr-846");
    assert.equal(c.title, "[production] [hotfix 2.2353] Fix walreceiver squatting on pgbouncer ports");
    assert.equal(c.draft, true);
    assert.match(c.body, /^\*\*Conflicts\.\*\*/);
    assert.deepEqual(github.labeled, [{ owner: "ClickHouse", repo: "ubicloud", issue_number: 900, labels: ["release-hotfix", "hotfix-production"] }]);
  }

  // a line in both environments names both; a line named on the command names none
  {
    const github = fakeGithub();
    await hotfix.openHotfixPr({ github, context }, { ...plan, environments: ["production", "staging"], original, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, runUrl, repoUrl, conflicts: [] });
    assert.equal(github.created[0].title, "[production+staging] [hotfix 2.2353] Fix walreceiver squatting on pgbouncer ports");
    assert.deepEqual(github.labeled[0].labels, ["release-hotfix", "hotfix-production", "hotfix-staging"]);
    const github2 = fakeGithub();
    await hotfix.openHotfixPr({ github: github2, context }, { ...plan, environments: [], original, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, runUrl, repoUrl, conflicts: [] });
    assert.equal(github2.created[0].title, "[hotfix 2.2353] Fix walreceiver squatting on pgbouncer ports");
    assert.deepEqual(github2.labeled[0].labels, ["release-hotfix"]);
  }

  // a clean pick opens a ready PR without the conflict warning
  {
    const github = fakeGithub();
    const pr = await hotfix.openHotfixPr({ github, context }, { ...plan, original, source: { merged: true, sha: "c0ffee1d00d5eed5eed5eed5eed5eed5eed5eed5", parents: 1 }, runUrl, repoUrl, conflicts: [] });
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
        async getCommit({ ref }) {
          assert.equal(ref, pr.merge_commit_sha, "only the merge commit is ever looked up");
          return { data: { parents: new Array(parents).fill({}) } };
        },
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
  const merged = { number: 846, title: "Fix", html_url: `${repoUrl}/pull/846`, state: "closed", merged_at: "2026-09-25T10:00:00Z", base: { ref: "clickhouse" }, merge_commit_sha: "c0ffee", head: { sha: "head1" } };
  const open = { ...merged, state: "open", merged_at: null, merge_commit_sha: "tmp0" };

  // ClickPlane versions: prod and staging on different lines, one branch missing, one present
  {
    const github = planGithub({ pr: merged, parents: 2, tags: { "clickgres-ubicloud-2.2353.1": "t1", "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2353.1": "b1" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }, { environment: "staging", result: "success", json: '{"clickgres-api":"2.2353.3050"}' }] });
    assert.deepEqual(result, {
      original: { number: 846, title: "Fix" },
      source: { merged: true, sha: "c0ffee", parents: 2 },
      lines: [
        { line: "2.2353", environments: ["staging"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
        { line: "2.2985", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2985.1", hotfixBranch: "hotfix/2.2985/pr-846" },
      ],
      ignored: [],
    });
    assert.deepEqual(github.created, ["refs/heads/release/clickgres-ubicloud-2.2985.1"], "only the missing release branch is created");
  }

  // both environments on one line: one target, both environments, in a fixed order
  {
    const github = planGithub({ pr: merged, tags: { "clickgres-ubicloud-2.2985.1": "t2" }, branches: { "release/clickgres-ubicloud-2.2985.1": "b2" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [{ environment: "staging", result: "success", json: '{"clickgres-api":"2.2985.3100"}' }, { environment: "production", result: "success", json: '{"clickgres-api":"2.2985.1"}' }] });
    assert.deepEqual(result.lines.map((l) => [l.line, l.environments]), [["2.2985", ["production", "staging"]]]);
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
    assert.deepEqual(result.lines.map((l) => l.environments), [[], []], "versions named on the command carry no environment");
    assert.equal(result.lines[0].error, undefined);
    assert.match(result.lines[1].error, /tag clickgres-ubicloud-2\.3000\.1 does not exist/);
  }

  // an unmerged PR is planned from the head the authorize job read when the command was
  // posted, not from this later read of the PR; GitHub's merge_commit_sha for an open PR is a
  // test merge that does not exist as a branch, so it is never consulted
  {
    const github = planGithub({ pr: open, tags: { "clickgres-ubicloud-2.2353.1": "t1" }, branches: { "release/clickgres-ubicloud-2.2353.1": "b1" } });
    const result = await hotfix.plan({ github, context }, { body: "/hotfix unmerged 2.2353.1", prNumber: 846, resolved: [], headSha: "head0" });
    assert.deepEqual(result.source, { merged: false, sha: "head0" });
    assert.deepEqual(result.lines.map((l) => l.line), ["2.2353"]);
  }

  // ineligible PR and unrecognized command stop before any lookup
  {
    const github = planGithub({ pr: open });
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix", prNumber: 846, resolved: [] })).error, /not merged/);
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix nope", prNumber: 846, resolved: [] })).error, /Unrecognized command/);
    assert.match((await hotfix.plan({ github, context }, { body: "/hotfix nope", prNumber: 846, resolved: [] })).error, /`\/hotfix unmerged \[<version> \.\.\.\]` on an open one/, "the usage line covers both forms");
    assert.equal(github.created.length, 0);
    const github2 = planGithub({ pr: merged });
    assert.match((await hotfix.plan({ github: github2, context }, { body: "/hotfix unmerged", prNumber: 846, resolved: [] })).error, /already merged/);
    assert.equal(github2.created.length, 0);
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
    "git status --porcelain -z --no-renames": { code: 0, stdout: "UU lib/a.rb\0" },
    "git ls-remote --exit-code --heads origin hotfix/2.2985/pr-846": { code: 0, stdout: "deadbeef\trefs/heads/hotfix/2.2985/pr-846\n" },
  });
  const github = fakeGithub({ existingPrs: [{ number: 777, head: { ref: "hotfix/2.2985/pr-846" }, html_url: `${repoUrl}/pull/777`, draft: false }] });
  const results = await hotfix.apply({ github, context, exec }, {
    original,
    source: { merged: true, sha: "abc", parents: 1 },
    lines: [
      { line: "2.2353", environments: ["staging"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
      { line: "2.2985", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2985.1", hotfixBranch: "hotfix/2.2985/pr-846" },
      { line: "2.3000", environments: [], releaseBranch: "release/clickgres-ubicloud-2.3000.1", hotfixBranch: "hotfix/2.3000/pr-846", error: "tag missing" },
    ],
  }, { runUrl, repoUrl });
  assert.equal(results.length, 3);
  assert.deepEqual(results[0].conflicts, [{ path: "lib/a.rb", kind: "content" }]);
  assert.equal(results[0].pr.number, 900);
  assert.equal(results[0].pr.draft, true);
  assert.equal(results[1].existing, true);
  assert.equal(results[1].pr.number, 777, "the open PR for the existing branch is reported");
  assert.equal(results[1].releaseBranch, "release/clickgres-ubicloud-2.2985.1", "the summary needs the release branch to say where to open a PR by hand");
  assert.equal(github.created.length, 1, "no PR is created for the existing branch");
  assert.deepEqual(results[1].environments, ["production"], "the summary names the environment for an existing branch too");
  assert.deepEqual(results[2], { line: "2.3000", environments: [], error: "tag missing" });
  assert.ok(!exec.calls.some((c) => c.includes("2.3000")), "a line that failed planning is never touched");
  assert.deepEqual(hotfix.failedLines(results), ["2.3000"], "one failed line is enough to fail the run");
  assert.deepEqual(hotfix.failedLines(results.slice(0, 2)), []);

  // the bootstrap flag planned for a line travels to its result
  {
    const github2 = fakeGithub();
    const results2 = await hotfix.apply({ github: github2, context, exec: fakeExec({ ...absent }) }, {
      original,
      source: { merged: true, sha: "abc", parents: 1 },
      lines: [{ line: "2.2353", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846", bootstrap: true }],
    }, { runUrl, repoUrl });
    assert.equal(results2[0].bootstrap, true);
    assert.equal(results2[0].pr.number, 900, "the PR is still opened");
  }

  // a fix already on the line opens no PR and is not a failure
  {
    const exec2 = fakeExec({ ...absent, "git cherry-pick -x abc": { code: 1 }, "git status --porcelain -z --no-renames": { code: 0, stdout: "" }, "git rev-parse -q --verify CHERRY_PICK_HEAD": { code: 0, stdout: "abc\n" } });
    const github2 = fakeGithub();
    const results2 = await hotfix.apply({ github: github2, context, exec: exec2 }, {
      original,
      source: { merged: true, sha: "abc", parents: 1 },
      lines: [{ line: "2.2353", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" }],
    }, { runUrl, repoUrl });
    assert.deepEqual(results2, [{ line: "2.2353", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", applied: true }]);
    assert.equal(github2.created.length, 0);
    assert.deepEqual(hotfix.failedLines(results2), []);
  }

  // a pick that fails without conflicts is aborted by apply so the next line starts clean
  {
    const exec2 = fakeExec({ ...absent, ...noPick, "git cherry-pick -x abc": { code: 128 }, "git status --porcelain -z --no-renames": { code: 0, stdout: "" } });
    const results2 = await hotfix.apply({ github: fakeGithub(), context, exec: exec2 }, {
      original,
      source: { merged: true, sha: "abc", parents: 1 },
      lines: [{ line: "2.2353", environments: ["production"], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" }],
    }, { runUrl, repoUrl });
    assert.match(results2[0].error, /failed without conflicts/);
    assert.deepEqual(results2[0].environments, ["production"], "a failed line is still named with its environment");
    assert.ok(exec2.calls.includes("git cherry-pick --abort"), "apply leaves the tree clean for the next line");
  }

  // an unmerged source is squashed once and that squash reaches every line's pick and PR body
  {
    const exec2 = fakeExec({
      ...absent,
      "git ls-remote --exit-code --heads origin hotfix/2.2985/pr-846": { code: 2 },
      "git merge-base origin/clickhouse head1": { code: 0, stdout: "base1\n" },
      "git commit-tree head1^{tree} -p base1 -m Fix (#846) -m Squash of the unmerged PR #846 at head1, picked by /hotfix unmerged.": { code: 0, stdout: "squash1\n" },
    });
    const github2 = fakeGithub();
    const results2 = await hotfix.apply({ github: github2, context, exec: exec2 }, {
      original,
      source: { merged: false, sha: "head1" },
      lines: [
        { line: "2.2353", environments: [], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
        { line: "2.2985", environments: [], releaseBranch: "release/clickgres-ubicloud-2.2985.1", hotfixBranch: "hotfix/2.2985/pr-846" },
      ],
    }, { runUrl, repoUrl });
    assert.equal(results2[0].pr.number, 900);
    assert.equal(results2[1].pr.number, 900);
    assert.equal(exec2.calls.filter((c) => c.startsWith("git commit-tree")).length, 1, "one squash for all lines");
    assert.equal(exec2.calls.filter((c) => c === "git cherry-pick squash1").length, 2);
    assert.match(github2.created[0].body, /squash of its unmerged changes at \[`head1`\]/);
  }

  // a squash that cannot be built fails every line before any branch is touched; a line that
  // already failed planning keeps its own reason
  {
    const exec2 = fakeExec({ "git fetch origin clickhouse:refs/remotes/origin/clickhouse head1": { code: 128 } });
    const results2 = await hotfix.apply({ github: fakeGithub(), context, exec: exec2 }, {
      original,
      source: { merged: false, sha: "head1" },
      lines: [
        { line: "2.2353", environments: [], releaseBranch: "release/clickgres-ubicloud-2.2353.1", hotfixBranch: "hotfix/2.2353/pr-846" },
        { line: "2.3000", environments: [], releaseBranch: "release/clickgres-ubicloud-2.3000.1", hotfixBranch: "hotfix/2.3000/pr-846", error: "tag missing" },
      ],
    }, { runUrl, repoUrl });
    assert.match(results2[0].error, /exited 128/);
    assert.equal(results2[1].error, "tag missing");
    assert.deepEqual(exec2.calls, ["git fetch origin clickhouse:refs/remotes/origin/clickhouse head1"], "no checkout, no pick, no push");
    assert.deepEqual(hotfix.failedLines(results2), ["2.2353", "2.3000"]);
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
