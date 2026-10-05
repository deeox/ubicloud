// The one place that knows how versions, lines, release branches and tags relate:
//   version        2.2353.3050
//   line           2.2353            (a base version and its hotfixes share it)
//   release branch release/clickgres-ubicloud-2.2353.1
//   base tag       clickgres-ubicloud-2.2353.1
//   release tag    clickgres-ubicloud-2.2353.3050   (any patch on the line; -pr-N tags are not)
// generate-version.sh carries the same rule for the build; both copies are pinned by their
// own tests.
const BRANCH_PREFIX = "release/clickgres-ubicloud-";
const TAG_PREFIX = "clickgres-ubicloud-";
const VERSION = /^(\d+\.\d+)\.\d+$/;
const RELEASE_BRANCH = /^release\/clickgres-ubicloud-(\d+\.\d+)\.\d+$/;

const lineOf = (version) => (typeof version === "string" ? VERSION.exec(version)?.[1] ?? null : null);
const lineOfBranch = (branch) => RELEASE_BRANCH.exec(branch)?.[1] ?? null;
const releaseBranch = (line) => `${BRANCH_PREFIX}${line}.1`;
const baseTag = (line) => `${TAG_PREFIX}${line}.1`;

// The patch of a release tag on `line`, or null for any other tag name: another line, a -pr-N
// build, a prefix-sharing line such as 2.23530 next to 2.2353.
function patchOfTag(tag, line) {
  const prefix = `${TAG_PREFIX}${line}.`;
  if (!tag.startsWith(prefix)) return null;
  const patch = tag.slice(prefix.length);
  return /^\d+$/.test(patch) ? Number(patch) : null;
}

// Ascending by major, then run.
function compareLines(a, b) {
  const [aMajor, aRun] = a.split(".").map(Number);
  const [bMajor, bRun] = b.split(".").map(Number);
  return aMajor - bMajor || aRun - bRun;
}

module.exports = { BRANCH_PREFIX, TAG_PREFIX, lineOf, lineOfBranch, releaseBranch, baseTag, patchOfTag, compareLines };
