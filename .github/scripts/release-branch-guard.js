const { lineOfBranch, baseTag } = require("./release-lines.js");

// Returns the released tag name when `sha`, pushed to `branch`, is the sha of the line's
// base tag, and null otherwise. Tags are lightweight (created with git.createRef at a
// commit), so the tag ref's object sha is the commit sha.
module.exports = async ({ github, context }, branch, sha) => {
  const line = lineOfBranch(branch);
  if (!line) return null;
  const tag = baseTag(line);
  try {
    const { data } = await github.rest.git.getRef({ ...context.repo, ref: `tags/${tag}` });
    return data.object.sha === sha ? tag : null;
  } catch (error) {
    if (error.status === 404) return null;
    throw error;
  }
};
