const assert = require("node:assert/strict");
const { BRANCH_PREFIX, TAG_PREFIX, lineOf, lineOfBranch, releaseBranch, baseTag, patchOfTag, compareLines } = require("./release-lines.js");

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
assert.ok(releaseBranch("2.2353").startsWith(BRANCH_PREFIX));
assert.ok(baseTag("2.2353").startsWith(TAG_PREFIX));

assert.equal(patchOfTag("clickgres-ubicloud-2.2353.1", "2.2353"), 1);
assert.equal(patchOfTag("clickgres-ubicloud-2.2353.3050", "2.2353"), 3050);
for (const other of ["clickgres-ubicloud-2.2353.3051-pr-9", "clickgres-ubicloud-2.23530.1", "clickgres-ubicloud-2.2985.1", "clickgres-api-2.2353.1", "clickgres-ubicloud-2.2353."]) {
  assert.equal(patchOfTag(other, "2.2353"), null, `patchOfTag(${JSON.stringify(other)})`);
}

assert.deepEqual(["2.2985", "3.100", "2.2353"].sort(compareLines), ["2.2353", "2.2985", "3.100"], "major before run, numerically");
assert.equal(compareLines("2.2353", "2.2353"), 0);

console.log("release-lines: all tests passed");
