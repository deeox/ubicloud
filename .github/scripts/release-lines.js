// The one place that knows how versions, lines, release branches and base tags relate:
//   version        2.2353.3050
//   line           2.2353            (a base version and its hotfixes share it)
//   release branch release/clickgres-ubicloud-2.2353.1
//   base tag       clickgres-ubicloud-2.2353.1
// generate-version.sh carries the same rule for the build; both copies are pinned by their
// own tests.
const VERSION = /^(\d+\.\d+)\.\d+$/;
const RELEASE_BRANCH = /^release\/clickgres-ubicloud-(\d+\.\d+)\.\d+$/;

const lineOf = (version) => (typeof version === "string" ? VERSION.exec(version)?.[1] ?? null : null);
const lineOfBranch = (branch) => RELEASE_BRANCH.exec(branch)?.[1] ?? null;
const releaseBranch = (line) => `release/clickgres-ubicloud-${line}.1`;
const baseTag = (line) => `clickgres-ubicloud-${line}.1`;

module.exports = { lineOf, lineOfBranch, releaseBranch, baseTag };
