// The review gate, run by .github/workflows/review-gate.yml through actions/github-script. See github.md in the engineering rules (Review gate).
//
// The default branch's ruleset requires the review-gate commit status. It passes when an admin approved the PR's latest commit,
// or when an admin opened the PR from this repository and admins made every push to its branch. In that case the
// approver app also approves the PR, so it can auto-merge once its checks pass. It also passes Dependabot's minor and
// patch updates that change nothing under .github/, which the approver app approves and sets to auto-merge.
//
// Tested by review-gate.test.cjs (`node --test .github/scripts/review-gate.test.cjs`).

const STATUS_CONTEXT = "review-gate";
// Review states that change whether a reviewer approves. A comment-only review leaves their decision as it was.
const DECISIONS = ["APPROVED", "CHANGES_REQUESTED", "DISMISSED"];
const DEPENDABOT = "dependabot[bot]";
// The update types that merge without a person. A major waits for one, to adopt what it changes.
const UNATTENDED_UPDATES = ["version-update:semver-minor", "version-update:semver-patch"];
// Ecosystems whose updates always wait for a person. An action's code runs in the repo's workflows, with its secrets.
const REVIEWED_ECOSYSTEMS = ["github_actions"];

function admins(github, context) {
  const known = new Map();
  return async (login) => {
    if (!login) return false;
    if (!known.has(login)) {
      try {
        const { data } = await github.rest.repos.getCollaboratorPermissionLevel({ ...context.repo, username: login });
        known.set(login, data.permission === "admin");
      } catch (error) {
        if (error.status !== 404) throw error;
        known.set(login, false);
      }
    }
    return known.get(login);
  };
}

// Whether main's rules hold the PR: it targets the default branch, or it is in a stack of PRs that does (decision
// 0189). GitHub requires main's checks of every PR in a stack, whatever branch each one targets.
function headsForDefault(context, pull) {
  const main = context.payload.repository.default_branch;
  return pull.base.ref === main || pull.stack?.base?.ref === main;
}

// The open PR bound for the default branch that a PR events run was for, if any. The run's own list of PRs is empty
// for a fork, so this looks it up by its head branch.
async function pullForRun({ github, context }) {
  const run = context.payload.workflow_run;
  const { data } = await github.rest.pulls.list({
    ...context.repo,
    state: "open",
    head: `${run.head_repository.owner.login}:${run.head_branch}`,
  });
  return data.find((pull) => headsForDefault(context, pull)) ?? null;
}

// Every push to a branch since it was last created, newest first, from the repository's activity log.
// Commit authors can be anyone, so the pushes show who changed the branch. Returns null if the log doesn't
// yet show the push that left the branch at sha, or doesn't reach back to the branch's creation.
async function pushesSinceCreation({ github, context, attempts, delayMs }, branch, sha) {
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

// Whether admins made every push to the PR's branch since it was created, the creating push included, and an
// admin opened the PR from this repository. An admin who pushes commits vouches for them, whoever wrote them.
async function adminsMadeEveryPush(gate, pull) {
  const { context, isAdmin } = gate;
  if (pull.head.repo?.full_name !== `${context.repo.owner}/${context.repo.repo}`) return false;
  if (!(await isAdmin(pull.user.login))) return false;
  const pushes = await pushesSinceCreation(gate, pull.head.ref, pull.head.sha);
  if (!pushes) return false;
  for (const push of pushes) {
    if (!(await isAdmin(push.actor?.login))) return false;
  }
  return true;
}

// The update type of each dependency a Dependabot commit updates, from the metadata block at the end of its
// message. Release links above it come from the dependency, so only the last block counts. null when there is no
// block, or a dependency has no update type, as for a version Dependabot can't compare.
function updateTypes(message) {
  const blocks = [...message.matchAll(/^---\n([\s\S]*?)\n\.\.\.$/gm)];
  const block = blocks.at(-1)?.[1];
  if (!block?.startsWith("updated-dependencies:")) return null;
  const names = block.match(/^- dependency-name: /gm) ?? [];
  const types = [...block.matchAll(/^ {2}update-type: (\S+)$/gm)].map((match) => match[1]);
  return names.length > 0 && types.length === names.length ? types : null;
}

// Whether a PR is Dependabot's minor or patch update outside the reviewed ecosystems and .github/, with every
// push to its branch made by Dependabot. Once anyone else pushes, the PR needs an admin's approval.
async function dependabotUnattended(gate, pull) {
  const { github, context } = gate;
  if (pull.user?.login !== DEPENDABOT) return false;
  if (pull.head.repo?.full_name !== `${context.repo.owner}/${context.repo.repo}`) return false;
  const [prefix, ecosystem] = pull.head.ref.split("/");
  if (prefix !== "dependabot" || !ecosystem || REVIEWED_ECOSYSTEMS.includes(ecosystem)) return false;
  const pushes = await pushesSinceCreation(gate, pull.head.ref, pull.head.sha);
  if (!pushes?.every((push) => push.actor?.login === DEPENDABOT)) return false;
  // An update that touches .github/ changes what CI runs, whatever its branch is called, so it waits for a person.
  const { data: files } = await github.rest.pulls.listFiles({ ...context.repo, pull_number: pull.number, per_page: 100 });
  if (files.length === 100 || files.some((file) => file.filename.startsWith(".github/"))) return false;
  const { data: commits } = await github.rest.pulls.listCommits({ ...context.repo, pull_number: pull.number, per_page: 100 });
  if (commits.length === 0) return false;
  return commits.every((commit) => updateTypes(commit.commit.message)?.every((type) => UNATTENDED_UPDATES.includes(type)));
}

// The gate's verdict on a PR at its latest commit: success, or pending until an admin approves that commit.
// approve says that the approver app should approve the PR too.
async function evaluate(gate, pull) {
  const { github, context, isAdmin } = gate;
  const sha = pull.head.sha;
  if (await adminsMadeEveryPush(gate, pull)) {
    return { state: "success", description: "Admins made every push to this branch.", approve: true };
  }

  // Reviews come oldest first, so each reviewer's last decision wins.
  const reviews = await github.paginate(github.rest.pulls.listReviews, { ...context.repo, pull_number: pull.number });
  const decisions = new Map();
  for (const review of reviews) {
    if (DECISIONS.includes(review.state)) decisions.set(review.user?.login, review);
  }
  let approver = null;
  for (const [login, review] of decisions) {
    if (!(await isAdmin(login))) continue;
    // Also how an admin holds back one Dependabot update: the gate stops passing it and setting it to auto-merge.
    if (review.state === "CHANGES_REQUESTED") return { state: "pending", description: `${login} requested changes.` };
    if (review.state === "APPROVED" && review.commit_id === sha) approver ??= login;
  }
  if (approver) return { state: "success", description: `${approver} approved ${sha.slice(0, 7)}.` };
  if (await dependabotUnattended(gate, pull)) {
    return { state: "success", description: "Dependabot's minor or patch update.", approve: true, merge: true };
  }
  return { state: "pending", description: `Waiting for an admin to approve ${sha.slice(0, 7)}.` };
}

// Sets the review-gate status on the PR the triggering run was for. Returns the PR's number and commit when
// the approver app should approve it, with merge set when it should also set the PR to auto-merge, and null otherwise.
async function runGate({ github, context, core }, { attempts = 5, delayMs = 3000 } = {}) {
  const pull = await pullForRun({ github, context });
  if (!pull) {
    core.info("No open PR bound for the default branch matches this run.");
    return null;
  }
  const gate = { github, context, isAdmin: admins(github, context), attempts, delayMs };
  let verdict;
  try {
    verdict = await evaluate(gate, pull);
    // A status belongs to the commit, not the PR, so another open PR at the same commit, such as a fork's copy
    // of an admin's branch, must not undo that commit's pass. The commit passes if any of its PRs does.
    if (verdict.state !== "success") {
      const others = await github.paginate(github.rest.pulls.list, {
        ...context.repo,
        state: "open",
        per_page: 100,
      });
      const same = (p) => p.head.sha === pull.head.sha && p.number !== pull.number && headsForDefault(context, p);
      for (const other of others.filter(same)) {
        const passed = await evaluate(gate, other);
        if (passed.state === "success") {
          verdict = { state: "success", description: `Passed as #${other.number}: ${passed.description}` };
          break;
        }
      }
    }
  } catch (error) {
    core.warning(`Couldn't check #${pull.number}: ${error.message}`);
    verdict = { state: "error", description: "Couldn't check this PR. Re-run the Review gate workflow." };
  }
  await github.rest.repos.createCommitStatus({
    ...context.repo,
    sha: pull.head.sha,
    state: verdict.state,
    context: STATUS_CONTEXT,
    description: verdict.description,
    target_url: `${context.serverUrl}/${context.repo.owner}/${context.repo.repo}/actions/runs/${context.runId}`,
  });
  core.info(`#${pull.number} at ${pull.head.sha.slice(0, 7)}: ${verdict.state}. ${verdict.description}`);
  if (!verdict.approve) return null;
  return verdict.merge ? { number: pull.number, sha: pull.head.sha, merge: true } : { number: pull.number, sha: pull.head.sha };
}

// How the approver app merges Dependabot's updates. It must be one of the merge methods the repository's settings
// and the default branch's ruleset allow: "MERGE", "SQUASH" or "REBASE".
const MERGE_METHOD = "MERGE";

// Approves a PR at sha as the approver app, unless the PR has moved on or the app already approved that commit.
// With merge, it also sets the PR to auto-merge at that commit, so the merge waits for the PR's checks.
// github reads with the job's own token; approver is a client with the app's token.
async function approve({ github, context, core }, { approver, appLogin, number, sha, merge = false }) {
  const { data: pull } = await github.rest.pulls.get({ ...context.repo, pull_number: number });
  if (pull.head.sha !== sha) return core.info(`#${number} moved on to ${pull.head.sha.slice(0, 7)}, so its own run approves it.`);
  const reviews = await github.paginate(github.rest.pulls.listReviews, { ...context.repo, pull_number: number });
  if (reviews.some((review) => review.state === "APPROVED" && review.commit_id === sha && review.user?.login === appLogin)) {
    core.info(`#${number} is already approved at ${sha.slice(0, 7)}.`);
  } else {
    await approver.rest.pulls.createReview({ ...context.repo, pull_number: number, commit_id: sha, event: "APPROVE" });
    core.notice(`Approved #${number} at ${sha.slice(0, 7)}.`);
  }
  if (!merge || pull.auto_merge) return;
  try {
    // expectedHeadOid makes GitHub refuse if the PR moved on after the read above.
    await approver.graphql(
      `mutation($id: ID!, $sha: GitObjectID!, $method: PullRequestMergeMethod!) {
        enablePullRequestAutoMerge(input: { pullRequestId: $id, expectedHeadOid: $sha, mergeMethod: $method }) { clientMutationId }
      }`,
      { id: pull.node_id, sha, method: MERGE_METHOD },
    );
    core.notice(`Set #${number} to auto-merge at ${sha.slice(0, 7)}.`);
  } catch (error) {
    // GitHub won't set auto-merge on a PR that can already merge, as when its checks passed before this approval.
    // Merge it now instead, at the commit the gate checked.
    if (!/clean status/i.test(error.message)) throw error;
    await approver.rest.pulls.merge({ ...context.repo, pull_number: number, sha, merge_method: MERGE_METHOD.toLowerCase() });
    core.notice(`Merged #${number} at ${sha.slice(0, 7)}.`);
  }
}

module.exports = { runGate, approve };
