const createReleaseBranch = require("./create-release-branch.js");
const { lineOf, releaseBranch } = require("./release-lines.js");

const COMMAND = /^\/hotfix(?: +(.*))?$/;
const LABEL = "release-hotfix";

// `/hotfix` alone resolves versions from ClickPlane; `/hotfix 2.2353.1 2.2985.1` names them.
// Anything else, including a malformed version, is not a command.
function parseCommand(body) {
  const match = COMMAND.exec(body);
  if (!match) return null;
  const versions = (match[1] || "").split(/\s+/).filter(Boolean);
  if (!versions.every((v) => lineOf(v))) return null;
  return { versions };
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

function ineligible(pr) {
  if (!pr.merged_at) return "This PR is not merged. `/hotfix` cherry-picks the merge commit of a PR merged into `clickhouse`.";
  if (pr.base.ref !== "clickhouse") return `This PR targets \`${pr.base.ref}\`, not \`clickhouse\`. \`/hotfix\` works on PRs merged into \`clickhouse\`.`;
  return null;
}

function branchesFor(line, prNumber) {
  return { releaseBranch: releaseBranch(line), hotfixBranch: `hotfix/${line}/pr-${prNumber}` };
}

function renderPrBody({ line, releaseBranch: base, original, mergeSha, runUrl, repoUrl, conflicts }) {
  const out = [];
  if (conflicts.length) {
    const files = conflicts.map((path) => `\`${path}\``).join(", ");
    out.push(`**Conflicts.** The cherry-pick did not apply cleanly; the conflict markers are committed as-is in ${files}. Resolve them and push before marking this PR ready.`, "");
  }
  out.push(
    `Hotfix of #${original.number} (${original.title}) for line \`${line}\`: cherry-pick of [\`${mergeSha.slice(0, 7)}\`](${repoUrl}/commit/${mergeSha}) onto \`${base}\`.`,
    "",
    `Opened by the [/hotfix run](${runUrl}). Merging builds and tags \`${line}.<run_number>\`; the version is commented here once it exists.`,
  );
  return out.join("\n") + "\n";
}

const BOOTSTRAP_NOTE = "; the release branch predates the hotfix flow, so this PR gets no build until it also carries the workflows (HOTFIXING.md, Prerequisites)";

// `ignored` names the environments that yielded no usable version, with the reason.
function renderSummary(results, runUrl, ignored) {
  const dropped = ignored.map((i) => `- ${i.environment}: no hotfix PR opened; ${i.reason}`);
  const lines = results.map((r) => {
    if (r.error) return `- \`${r.line}\`: failed: ${r.error}`;
    if (r.applied) return `- \`${r.line}\`: already on \`${r.releaseBranch}\`; nothing to do`;
    const note = r.bootstrap ? BOOTSTRAP_NOTE : "";
    if (r.existing) {
      return r.pr
        ? `- \`${r.line}\`: [#${r.pr.number}](${r.pr.html_url}) already open, left untouched${note}`
        : `- \`${r.line}\`: branch \`${r.hotfixBranch}\` already exists with no open PR; open one against \`${r.releaseBranch}\`, or delete the branch and run \`/hotfix\` again`;
    }
    const state = r.conflicts.length
      ? `draft with conflicts in ${r.conflicts.map((c) => `\`${c}\``).join(", ")}`
      : "ready for review";
    return `- \`${r.line}\`: [#${r.pr.number}](${r.pr.html_url}) ${state}${note}`;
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

// A conflicted pick is committed with its markers so the PR can still be opened as a draft.
// A branch that already exists on origin is left alone.
async function cherryPick(exec, { releaseBranch: base, hotfixBranch, mergeSha, parents }) {
  const remote = await git(exec, ["ls-remote", "--exit-code", "--heads", "origin", hotfixBranch], { allowFailure: true });
  if (remote.code === 0) return { existing: true };
  if (remote.code !== 2) throw new Error(`ls-remote for ${hotfixBranch} failed (exit ${remote.code}); see the run log`);

  await git(exec, ["fetch", "origin", `${base}:refs/remotes/origin/${base}`]);
  await git(exec, ["checkout", "-B", hotfixBranch, `origin/${base}`]);
  const pick = ["cherry-pick", "-x", ...(parents > 1 ? ["-m", "1"] : []), mergeSha];
  const { code } = await git(exec, pick, { allowFailure: true });
  let conflicts = [];
  if (code !== 0) {
    const { stdout } = await git(exec, ["diff", "--name-only", "--diff-filter=U"]);
    conflicts = stdout.split("\n").map((s) => s.trim()).filter(Boolean);
    if (conflicts.length === 0) {
      // A pick left in progress with nothing unmerged produced no change: the fix is already
      // on the branch. A pick that never started (bad sha) leaves no CHERRY_PICK_HEAD.
      const inProgress = await git(exec, ["rev-parse", "-q", "--verify", "CHERRY_PICK_HEAD"], { allowFailure: true });
      if (inProgress.code === 0) {
        await git(exec, ["cherry-pick", "--abort"]);
        return { applied: true };
      }
      throw new Error(`cherry-pick of ${mergeSha} failed without conflicts (exit ${code}); see the run log`);
    }
    await git(exec, ["add", "--", ...conflicts]);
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
async function openHotfixPr({ github, context }, { line, releaseBranch: base, hotfixBranch, original, mergeSha, runUrl, repoUrl, conflicts }) {
  const repo = context.repo;
  const { data } = await github.rest.pulls.create({
    ...repo,
    base,
    head: hotfixBranch,
    title: `[hotfix ${line}] ${original.title}`,
    body: renderPrBody({ line, releaseBranch: base, original, mergeSha, runUrl, repoUrl, conflicts }),
    draft: conflicts.length > 0,
  });
  await github.rest.issues.addLabels({ ...repo, issue_number: data.number, labels: [LABEL] });
  return data;
}

// Versions from the resolve jobs, given as [{ environment, result, json }] where `result` is
// the job's conclusion. An environment that yields no usable version goes to `ignored` with
// the reason: the job did not succeed, or ClickPlane's answer was empty, unparsable or
// version-free.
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
    versions.push(...values);
  }
  return { versions, ignored };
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

// Everything decided with the default token: command, PR eligibility, target lines, release
// branches. `resolved` carries the resolve jobs' outputs as [{ environment, result, json }],
// with empty json for jobs that were skipped because the command named versions.
async function plan({ github, context }, { body, prNumber, resolved }) {
  const command = parseCommand(body);
  if (!command) return { error: "Unrecognized command. Use `/hotfix` or `/hotfix <version> [<version> ...]` with versions like `2.2353.1`." };

  const { data: pr } = await github.rest.pulls.get({ ...context.repo, pull_number: prNumber });
  const reason = ineligible(pr);
  if (reason) return { error: reason };

  const fromClickPlane = command.versions.length ? { versions: [], ignored: [] } : resolvedVersions(resolved);
  const lines = linesFor(command.versions.length ? command.versions : fromClickPlane.versions);
  if (lines.length === 0) {
    const seen = fromClickPlane.ignored.length ? ` ${fromClickPlane.ignored.map((i) => `${i.environment}: ${i.reason}`).join("; ")}.` : "";
    return { error: `No target versions: ClickPlane returned none usable and the command named none.${seen}` };
  }

  const { data: commit } = await github.rest.repos.getCommit({ ...context.repo, ref: pr.merge_commit_sha });
  const targets = [];
  for (const line of lines) {
    const target = { line, ...branchesFor(line, pr.number) };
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
    mergeSha: pr.merge_commit_sha,
    parents: commit.parents.length,
    lines: targets,
    ignored: fromClickPlane.ignored,
  };
}

// Everything done with the app token: cherry-pick, push, PR per line.
async function apply({ github, context, exec }, { original, mergeSha, parents, lines }, { runUrl, repoUrl }) {
  const results = [];
  for (const target of lines) {
    if (target.error) {
      results.push({ line: target.line, error: target.error });
      continue;
    }
    try {
      const picked = await cherryPick(exec, { ...target, mergeSha, parents });
      if (picked.applied) {
        results.push({ line: target.line, releaseBranch: target.releaseBranch, applied: true });
        continue;
      }
      if (picked.existing) {
        results.push({ ...target, existing: true, pr: await openPrFor({ github, context }, target.hotfixBranch) });
        continue;
      }
      const pr = await openHotfixPr({ github, context }, { ...target, original, mergeSha, runUrl, repoUrl, conflicts: picked.conflicts });
      results.push({ ...target, pr, conflicts: picked.conflicts });
    } catch (error) {
      // Leaves no cherry-pick in progress for the next line; a no-op when none is.
      await git(exec, ["cherry-pick", "--abort"], { allowFailure: true });
      results.push({ line: target.line, error: error.message });
    }
  }
  return results;
}

const failedLines = (results) => results.filter((r) => r.error).map((r) => r.line);

module.exports = { parseCommand, linesFor, ineligible, branchesFor, renderPrBody, renderSummary, cherryPick, openHotfixPr, plan, apply, failedLines };
