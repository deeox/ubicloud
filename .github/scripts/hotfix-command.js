const createReleaseBranch = require("./create-release-branch.js");
const { lineOf, releaseBranch } = require("./release-lines.js");

const COMMAND = /^\/hotfix(?: +(.*))?$/;
const LABEL = "release-hotfix";

const USAGE = "Use `/hotfix` or `/hotfix <version> [<version> ...]` on a merged PR, or `/hotfix unmerged [<version> ...]` on an open one, with versions like `2.2353.1`.";

// `/hotfix` alone resolves versions from ClickPlane; `/hotfix 2.2353.1 2.2985.1` names them. A
// leading `unmerged` picks the open PR's current changes instead of its merge commit. Anything
// else, including a malformed version, is not a command.
function parseCommand(body) {
  const match = COMMAND.exec(body);
  if (!match) return null;
  const words = (match[1] || "").split(/\s+/).filter(Boolean);
  const unmerged = words[0] === "unmerged";
  const versions = unmerged ? words.slice(1) : words;
  if (!versions.every((v) => lineOf(v))) return null;
  return { versions, unmerged };
}

// Values that are not versions (an undeployed component reports "", a PR build carries
// -pr-N) are skipped.
function linesFor(versions) {
  const lines = new Map();
  for (const v of versions) {
    const line = lineOf(v);
    if (line) lines.set(line, line.split(".").map(Number));
  }
  return [...lines.entries()].sort(([, a], [, b]) => a[0] - b[0] || a[1] - b[1]).map(([line]) => line);
}

function ineligible(pr, { unmerged }) {
  if (pr.base.ref !== "clickhouse") return `This PR targets \`${pr.base.ref}\`, not \`clickhouse\`. \`/hotfix\` works on PRs into \`clickhouse\`.`;
  if (unmerged) {
    if (pr.merged_at) return "This PR is already merged; use `/hotfix` without `unmerged` to cherry-pick its merge commit.";
    if (pr.state !== "open") return "This PR is closed without being merged. `/hotfix unmerged` works on open PRs into `clickhouse`.";
    return null;
  }
  if (!pr.merged_at) return "This PR is not merged. `/hotfix` cherry-picks the merge commit of a PR merged into `clickhouse`; `/hotfix unmerged` picks an open PR's current changes instead.";
  return null;
}

function branchesFor(line, prNumber) {
  return { releaseBranch: releaseBranch(line), hotfixBranch: `hotfix/${line}/pr-${prNumber}` };
}

// Unmerged entries of `git status --porcelain -z --no-renames`, by the two status columns
// (--no-renames keeps every entry to one field). `git add` on each stages what the working
// tree holds: the markers for a content conflict (UU, AA), one side's whole file when only
// that side added it (AU the branch, UA the pick, as when each renamed a file differently),
// the picked file when the branch never had it (DU), the branch's file when the pick deleted
// it (UD), the deletion when both sides deleted it (DD).
const UNMERGED = { UU: "content", AA: "content", AU: "added-here", UA: "added-there", DU: "deleted-here", UD: "deleted-there", DD: "deleted-both" };

function unmergedEntries(porcelain) {
  return porcelain.split("\0").filter(Boolean).flatMap((entry) => {
    const kind = UNMERGED[entry.slice(0, 2)];
    return kind ? [{ path: entry.slice(3), kind }] : [];
  });
}

function describeConflict(base, { path, kind }) {
  const file = `\`${path}\``;
  switch (kind) {
    case "deleted-here":
      return `- ${file}: not on \`${base}\`, so the picked version was committed whole; the fix likely builds on an earlier PR this line lacks. Cherry-pick that PR onto this branch first, then redo this file on top.`;
    case "deleted-there":
      return `- ${file}: deleted by the pick but changed on \`${base}\`; the branch's version was kept.`;
    case "deleted-both":
      return `- ${file}: deleted by both the pick and \`${base}\`; the deletion was kept.`;
    case "added-here":
      return `- ${file}: added on \`${base}\` but unknown to the pick; committed as the branch had it. Check whether it duplicates a file the pick added under another name.`;
    case "added-there":
      return `- ${file}: added by the pick but unknown to \`${base}\`; committed as the pick had it. Check whether it duplicates a file the branch has under another name.`;
    default:
      return `- ${file}: conflict markers committed as-is.`;
  }
}

const CONFLICT_NOTE = {
  "deleted-here": " (not on the branch)",
  "deleted-there": " (deleted by the pick)",
  "deleted-both": " (deleted on both sides)",
  "added-here": " (added on the branch)",
  "added-there": " (added by the pick)",
};

// `source` is what was picked: the merge commit ({ merged: true, sha, parents }) or the open
// PR's head ({ merged: false, sha }). `environments` is where ClickPlane runs the line; empty
// for a line named on the command.
function renderPrBody({ line, releaseBranch: base, original, source, environments, runUrl, repoUrl, conflicts }) {
  const out = [];
  if (conflicts.length) {
    out.push("**Conflicts.** The cherry-pick did not apply cleanly. Resolve the files below and push before marking this PR ready.", "");
    out.push(...conflicts.map((c) => describeConflict(base, c)), "");
  }
  const commit = `[\`${source.sha.slice(0, 7)}\`](${repoUrl}/commit/${source.sha})`;
  const picked = source.merged ? `cherry-pick of ${commit}` : `squash of its unmerged changes at ${commit}`;
  const deployed = environments.length ? `, deployed to ${environments.join(" and ")}` : "";
  out.push(`Hotfix of #${original.number} (${original.title}) for line \`${line}\`${deployed}: ${picked} onto \`${base}\`.`, "");
  if (!source.merged) out.push(`#${original.number} is not merged into \`clickhouse\` yet; land it there too, or the fix lives only on this line.`, "");
  out.push(`Opened by the [/hotfix run](${runUrl}). Merging builds and tags \`${line}.<run_number>\`; the version is commented here once it exists.`);
  return out.join("\n") + "\n";
}

const BOOTSTRAP_NOTE = "; the release branch predates the hotfix flow, so this PR gets no build until it also carries the workflows (HOTFIXING.md, Prerequisites)";

// `ignored` names the environments that yielded no usable version, with the reason.
function renderSummary(results, runUrl, ignored) {
  const dropped = ignored.map((i) => `- ${i.environment}: no hotfix PR opened; ${i.reason}`);
  const lines = results.map((r) => {
    const where = r.environments.length ? ` (${r.environments.join(", ")})` : "";
    const head = `- \`${r.line}\`${where}:`;
    if (r.error) return `${head} failed: ${r.error}`;
    if (r.applied) return `${head} already on \`${r.releaseBranch}\`; nothing to do`;
    const note = r.bootstrap ? BOOTSTRAP_NOTE : "";
    if (r.existing) {
      return r.pr
        ? `${head} [#${r.pr.number}](${r.pr.html_url}) already open, left untouched${note}`
        : `${head} branch \`${r.hotfixBranch}\` already exists with no open PR; open one against \`${r.releaseBranch}\`, or delete the branch and run \`/hotfix\` again`;
    }
    const state = r.conflicts.length
      ? `draft with conflicts in ${r.conflicts.map((c) => `\`${c.path}\`${CONFLICT_NOTE[c.kind] ?? ""}`).join(", ")}`
      : "ready for review";
    return `${head} [#${r.pr.number}](${r.pr.html_url}) ${state}${note}`;
  });
  return [`Hotfix PRs ([run](${runUrl})):`, "", ...lines, ...dropped].join("\n");
}

async function git(exec, args, { allowFailure = false } = {}) {
  let stdout = "";
  const code = await exec.exec("git", args, {
    ignoreReturnCode: allowFailure,
    listeners: { stdout: (data) => { stdout += data.toString(); } },
  });
  return { code, stdout };
}

// The commit to pick for an open PR: the tree of `sha`, the head the authorize job read when
// the command was posted, on top of its merge base with clickhouse, so the pick carries
// exactly the PR's diff as a squash merge would. Exactly that sha is fetched (GitHub serves
// any reachable sha), so a push after the command changes nothing. The commit is reachable
// from no ref, so the pick must not record its sha with -x.
async function squashOfHead(exec, { sha, original }) {
  await git(exec, ["fetch", "origin", "clickhouse:refs/remotes/origin/clickhouse", sha]);
  const base = (await git(exec, ["merge-base", "origin/clickhouse", sha])).stdout.trim();
  const message = ["-m", `${original.title} (#${original.number})`, "-m", `Squash of the unmerged PR #${original.number} at ${sha}, picked by /hotfix unmerged.`];
  return (await git(exec, ["commit-tree", `${sha}^{tree}`, "-p", base, ...message])).stdout.trim();
}

// A conflicted pick is committed as the working tree stands (see UNMERGED) so the PR can
// still be opened as a draft. A branch that already exists on origin is left alone. An
// unmerged source arrives with `squash` already built by apply.
async function cherryPick(exec, { releaseBranch: base, hotfixBranch, source }) {
  const remote = await git(exec, ["ls-remote", "--exit-code", "--heads", "origin", hotfixBranch], { allowFailure: true });
  if (remote.code === 0) return { existing: true };
  if (remote.code !== 2) throw new Error(`ls-remote for ${hotfixBranch} failed (exit ${remote.code}); see the run log`);

  await git(exec, ["fetch", "origin", `${base}:refs/remotes/origin/${base}`]);
  await git(exec, ["checkout", "-B", hotfixBranch, `origin/${base}`]);
  const pick = source.merged
    ? ["cherry-pick", "-x", ...(source.parents > 1 ? ["-m", "1"] : []), source.sha]
    : ["cherry-pick", source.squash];
  const { code } = await git(exec, pick, { allowFailure: true });
  let conflicts = [];
  if (code !== 0) {
    conflicts = unmergedEntries((await git(exec, ["status", "--porcelain", "-z", "--no-renames"])).stdout);
    if (conflicts.length === 0) {
      // A pick left in progress with nothing unmerged produced no change: the fix is already
      // on the branch. A pick that never started (bad sha) leaves no CHERRY_PICK_HEAD.
      const inProgress = await git(exec, ["rev-parse", "-q", "--verify", "CHERRY_PICK_HEAD"], { allowFailure: true });
      if (inProgress.code === 0) {
        await git(exec, ["cherry-pick", "--abort"]);
        return { applied: true };
      }
      throw new Error(`cherry-pick of ${source.sha} failed without conflicts (exit ${code}); see the run log`);
    }
    await git(exec, ["add", "--", ...conflicts.map((c) => c.path)]);
    // Without an editor override the continue would open one and the runner would hang.
    await git(exec, ["-c", "core.editor=true", "cherry-pick", "--continue"]);
  }
  // A plain push: the branch was absent a moment ago, so a rejection here means a concurrent
  // run created it first, and that run's PR must not be overwritten.
  await git(exec, ["push", "origin", hotfixBranch]);
  return { conflicts };
}

async function openPrFor({ github, context }, hotfixBranch) {
  const repo = context.repo;
  const { data } = await github.rest.pulls.list({ ...repo, state: "open", head: `${repo.owner}:${hotfixBranch}`, per_page: 1 });
  return data[0] ?? null;
}

// Opens the hotfix PR for a branch cherryPick just created; existing branches never get here.
// The title leads with the environments the line runs in, and each gets a hotfix-<env> label.
async function openHotfixPr({ github, context }, { line, releaseBranch: base, hotfixBranch, original, source, environments, runUrl, repoUrl, conflicts }) {
  const repo = context.repo;
  const where = environments.length ? `[${environments.join("+")}] ` : "";
  const { data } = await github.rest.pulls.create({
    ...repo,
    base,
    head: hotfixBranch,
    title: `${where}[hotfix ${line}] ${original.title}`,
    body: renderPrBody({ line, releaseBranch: base, original, source, environments, runUrl, repoUrl, conflicts }),
    draft: conflicts.length > 0,
  });
  await github.rest.issues.addLabels({ ...repo, issue_number: data.number, labels: [LABEL, ...environments.map((e) => `hotfix-${e}`)] });
  return data;
}

// Versions from the resolve jobs, given as [{ environment, result, json }] where `result` is
// the job's conclusion, returned as [{ version, environment }]. An environment that yields
// no usable version goes to `ignored` with the reason: the job did not succeed, or
// ClickPlane's answer was empty, unparsable or version-free.
function resolvedVersions(resolved) {
  const versions = [];
  const ignored = [];
  for (const { environment, result, json } of resolved) {
    if (result !== "success") {
      ignored.push({ environment, reason: `the ${environment} resolve job did not succeed (${result})` });
      continue;
    }
    if (!json) {
      ignored.push({ environment, reason: "ClickPlane reported nothing" });
      continue;
    }
    let values;
    try {
      values = Object.values(JSON.parse(json));
    } catch {
      ignored.push({ environment, reason: `ClickPlane reported \`${json}\`` });
      continue;
    }
    if (linesFor(values).length === 0) {
      ignored.push({ environment, reason: `ClickPlane reported \`${json}\`` });
      continue;
    }
    versions.push(...values.map((version) => ({ version, environment })));
  }
  return { versions, ignored };
}

// Distinct lines with the environments each runs in, lines ascending, environments in a fixed
// order. Versions named on the command have no environment.
function targetsFor(command, fromClickPlane) {
  if (command.versions.length) return linesFor(command.versions).map((line) => ({ line, environments: [] }));
  const byLine = new Map(linesFor(fromClickPlane.map((v) => v.version)).map((line) => [line, new Set()]));
  for (const { version, environment } of fromClickPlane) byLine.get(lineOf(version))?.add(environment);
  return [...byLine].map(([line, environments]) => ({ line, environments: [...environments].sort() }));
}

async function ensureReleaseBranch({ github, context }, line) {
  try {
    await createReleaseBranch({ github, context }, `${line}.1`);
  } catch (error) {
    if (error.code !== "branch_exists") throw error;
  }
}

// A release branch cut from a version built before this flow landed carries a build workflow
// that does not trigger on release branches, so its PRs build nothing until the workflows are
// cherry-picked onto it (HOTFIXING.md, Prerequisites).
async function hasHotfixFlow({ github, context }, branch) {
  try {
    const { data } = await github.rest.repos.getContent({ ...context.repo, path: ".github/workflows/ch-internal-build-ubicloud.yml", ref: branch });
    return Buffer.from(data.content, "base64").toString().includes("release/clickgres-ubicloud-*");
  } catch (error) {
    if (error.status === 404) return false;
    throw error;
  }
}

// The merge commit's parent count decides whether the pick needs -m 1.
async function mergeSource({ github, context }, pr) {
  const { data: commit } = await github.rest.repos.getCommit({ ...context.repo, ref: pr.merge_commit_sha });
  return { merged: true, sha: pr.merge_commit_sha, parents: commit.parents.length };
}

// Everything decided with the default token: command, PR eligibility, target lines, release
// branches. `resolved` carries the resolve jobs' outputs as [{ environment, result, json }],
// with empty json for jobs that were skipped because the command named versions. `headSha`
// is the PR head the authorize job read when the command was posted; the unmerged form picks
// that, not the head at this later moment.
async function plan({ github, context }, { body, prNumber, resolved, headSha }) {
  const command = parseCommand(body);
  if (!command) return { error: `Unrecognized command. ${USAGE}` };

  const { data: pr } = await github.rest.pulls.get({ ...context.repo, pull_number: prNumber });
  const reason = ineligible(pr, command);
  if (reason) return { error: reason };

  const fromClickPlane = command.versions.length ? { versions: [], ignored: [] } : resolvedVersions(resolved);
  const lines = targetsFor(command, fromClickPlane.versions);
  if (lines.length === 0) {
    const seen = fromClickPlane.ignored.length ? ` ${fromClickPlane.ignored.map((i) => `${i.environment}: ${i.reason}`).join("; ")}.` : "";
    return { error: `No target versions: ClickPlane returned none usable and the command named none.${seen}` };
  }

  // An open PR's merge_commit_sha is GitHub's test merge, not something to pick.
  const source = command.unmerged ? { merged: false, sha: headSha } : await mergeSource({ github, context }, pr);
  const targets = [];
  for (const { line, environments } of lines) {
    const target = { line, environments, ...branchesFor(line, pr.number) };
    try {
      await ensureReleaseBranch({ github, context }, line);
      if (!(await hasHotfixFlow({ github, context }, target.releaseBranch))) target.bootstrap = true;
    } catch (error) {
      target.error = error.message;
    }
    targets.push(target);
  }
  return {
    original: { number: pr.number, title: pr.title },
    source,
    lines: targets,
    ignored: fromClickPlane.ignored,
  };
}

// Everything done with the app token: cherry-pick, push, PR per line. An unmerged source is
// squashed once here so every line picks the same commit.
async function apply({ github, context, exec }, { original, source, lines }, { runUrl, repoUrl }) {
  const results = [];
  let pick = source;
  try {
    if (!source.merged) pick = { ...source, squash: await squashOfHead(exec, { sha: source.sha, original }) };
  } catch (error) {
    return lines.map((target) => ({ line: target.line, environments: target.environments, error: target.error ?? error.message }));
  }
  for (const target of lines) {
    if (target.error) {
      results.push({ line: target.line, environments: target.environments, error: target.error });
      continue;
    }
    try {
      const picked = await cherryPick(exec, { ...target, source: pick });
      if (picked.applied) {
        results.push({ line: target.line, environments: target.environments, releaseBranch: target.releaseBranch, applied: true });
        continue;
      }
      if (picked.existing) {
        results.push({ ...target, existing: true, pr: await openPrFor({ github, context }, target.hotfixBranch) });
        continue;
      }
      const pr = await openHotfixPr({ github, context }, { ...target, original, source, runUrl, repoUrl, conflicts: picked.conflicts });
      results.push({ ...target, pr, conflicts: picked.conflicts });
    } catch (error) {
      // Leaves no cherry-pick in progress for the next line; a no-op when none is.
      await git(exec, ["cherry-pick", "--abort"], { allowFailure: true });
      results.push({ line: target.line, environments: target.environments, error: error.message });
    }
  }
  return results;
}

const failedLines = (results) => results.filter((r) => r.error).map((r) => r.line);

module.exports = { parseCommand, linesFor, ineligible, branchesFor, renderPrBody, renderSummary, squashOfHead, cherryPick, openHotfixPr, plan, apply, failedLines };
