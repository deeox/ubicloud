const assert = require("node:assert/strict");
const { lineOf, lineOfBranch, releaseBranch, baseTag } = require("./release-lines.js");

assert.equal(lineOf("2.2353.1"), "2.2353");
assert.equal(lineOf("2.2353.3050"), "2.2353");
for (const bad of ["v2.2353.1", "2.2353", "2.2353.1-pr-5", "", null, undefined, 42]) {
  assert.equal(lineOf(bad), null, `lineOf(${JSON.stringify(bad)})`);
}

assert.equal(lineOfBranch("release/clickgres-ubicloud-2.2353.1"), "2.2353");
assert.equal(lineOfBranch("release/clickgres-ubicloud-2.2353.3050"), "2.2353");
for (const bad of ["release/clickhouse-2.2353.1", "release-clickgres-ubicloud-2.1976.1", "clickhouse", "release/clickgres-ubicloud-2.2353"]) {
  assert.equal(lineOfBranch(bad), null, `lineOfBranch(${JSON.stringify(bad)})`);
}

assert.equal(releaseBranch("2.2353"), "release/clickgres-ubicloud-2.2353.1");
assert.equal(baseTag("2.2353"), "clickgres-ubicloud-2.2353.1");
assert.equal(lineOfBranch(releaseBranch("2.2985")), "2.2985", "branch names round-trip through their line");

console.log("release-lines: all tests passed");
