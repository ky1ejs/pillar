// Approves the repository admins' own pull requests through the kylejs-bot app. See docs/approvals.md.
// Copied from ky1ejs/Bugger's .github/scripts/release.cjs.

async function isAdmin(github, context, login) {
  if (!login) return false;
  try {
    const { data } = await github.rest.repos.getCollaboratorPermissionLevel({ ...context.repo, username: login });
    return data.permission === "admin";
  } catch (error) {
    if (error.status === 404) return false;
    throw error;
  }
}

// Every push to a branch since it was last created, newest first, from the repository's activity log.
// Commit authors can be anyone, so the pushes show who changed the branch. Returns null if the log doesn't
// yet show the push that left the branch at sha, or doesn't reach back to the branch's creation.
async function pushesSinceCreation({ github, context }, { branch, sha, attempts, delayMs }) {
  for (let attempt = 1; attempt <= attempts; attempt++) {
    const entries = [];
    let created = false;
    const pages = github.paginate.iterator("GET /repos/{owner}/{repo}/activity", {
      ...context.repo,
      ref: `refs/heads/${branch}`,
      per_page: 100,
    });
    for await (const { data } of pages) {
      for (const entry of data) {
        entries.push(entry);
        if (entry.activity_type === "branch_creation") {
          created = true;
          break;
        }
      }
      if (created) break;
    }
    // GitHub can take a moment to log a push.
    if (entries[0]?.after === sha) return created ? entries : null;
    if (attempt < attempts) await new Promise((resolve) => setTimeout(resolve, delayMs));
  }
  return null;
}

// Approves a PR into main that a repository admin opened from this repository, when admins made every push to its
// branch since the branch was created, the creating push included. An admin who pushes commits vouches for them,
// whoever wrote them. Anyone else's push needs a review.
// github reads with the job's own token; approver is a client with the app's token and only approves.
async function approveAdminPR({ github, context, core }, { approver, appLogin, attempts = 5, delayMs = 3000 }) {
  const pull = context.payload.pull_request;
  const sha = pull.head.sha;
  const needsReview = (reason) => core.info(`${reason}, so this PR needs a review.`);
  try {
    if (pull.head.repo?.full_name !== `${context.repo.owner}/${context.repo.repo}`) return needsReview("This PR comes from a fork");
    if (!(await isAdmin(github, context, pull.user.login))) return needsReview(`${pull.user.login} isn't an admin`);

    const pushes = await pushesSinceCreation({ github, context }, { branch: pull.head.ref, sha, attempts, delayMs });
    if (!pushes) return needsReview(`The activity log doesn't show every push to ${pull.head.ref} up to ${sha.slice(0, 7)}`);
    for (const login of new Set(pushes.map((push) => push.actor?.login))) {
      if (!(await isAdmin(github, context, login))) return needsReview(`${login ?? "An unknown account"} pushed to ${pull.head.ref}`);
    }
    const { data: current } = await github.rest.pulls.get({ ...context.repo, pull_number: pull.number });
    if (current.head.sha !== sha) return needsReview(`The PR moved on to ${current.head.sha.slice(0, 7)} while this ran`);
    const reviews = await github.paginate(github.rest.pulls.listReviews, { ...context.repo, pull_number: pull.number });
    if (reviews.some((review) => review.state === "APPROVED" && review.commit_id === sha && review.user.login === appLogin)) {
      core.info("Already approved at this commit.");
      return;
    }
  } catch (error) {
    core.warning(`Couldn't check this PR (${error.message}), so it needs a review.`);
    return;
  }
  await approver.rest.pulls.createReview({ ...context.repo, pull_number: pull.number, commit_id: sha, event: "APPROVE" });
  core.notice(`Approved #${pull.number} at ${sha.slice(0, 7)}.`);
}

module.exports = { approveAdminPR };
