const test = require("node:test");
const assert = require("node:assert/strict");
const { approveAdminPR } = require("./auto-approve.cjs");

const context = { repo: { owner: "ky1ejs", repo: "pillar" }, sha: "unused", payload: { repository: { default_branch: "main" } } };
const core = { info() {}, notice() {} };

test("admins' PRs are approved only when admins made every push since the branch was created", async () => {
  const permissions = { kyle: "admin", sam: "write" };
  let activity = [];
  const reviews = [];
  const created = [];
  const refs = [];
  const warnings = [];
  const pull = { number: 7, user: { login: "kyle" }, head: { ref: "feature", sha: "c", repo: { full_name: "ky1ejs/pillar" } } };
  let currentSha = "c";
  const github = {
    paginate: Object.assign(async () => reviews, {
      iterator: async function* (route, { ref }) {
        refs.push(ref);
        // Two pages, to check the walk goes on past the first.
        yield { data: activity.slice(0, 1) };
        yield { data: activity.slice(1) };
      },
    }),
    rest: {
      repos: {
        getCollaboratorPermissionLevel: async ({ username }) => {
          if (!permissions[username]) throw Object.assign(new Error("Not Found"), { status: 404 });
          return { data: { permission: permissions[username] } };
        },
      },
      pulls: { get: async () => ({ data: { head: { sha: currentSha } } }) },
    },
  };
  const approver = { rest: { pulls: { createReview: async (args) => created.push([args.pull_number, args.commit_id]) } } };
  const payload = { pull_request: pull, repository: { default_branch: "main" } };
  const approve = () =>
    approveAdminPR(
      { github, context: { ...context, payload }, core: { ...core, warning: (message) => warnings.push(message) } },
      { approver, appLogin: "kylejs-bot[bot]", attempts: 2, delayMs: 1 },
    );
  const push = (after, login, activity_type = "push") => ({ after, activity_type, actor: login ? { login } : null });

  // The log doesn't show the newest push yet.
  activity = [push("b", "kyle"), push("a", "kyle", "branch_creation")];
  await approve();
  assert.equal(created.length, 0);
  assert.deepEqual(new Set(refs), new Set(["refs/heads/feature"]));

  // A collaborator pushed before the admin's latest push.
  activity = [push("c", "kyle"), push("b", "sam"), push("a", "kyle", "branch_creation")];
  await approve();
  assert.equal(created.length, 0);

  // A collaborator created the branch, even though an admin pushed after.
  activity = [push("c", "kyle"), push("a", "sam", "branch_creation")];
  await approve();
  assert.equal(created.length, 0);

  // The log doesn't reach back to the branch's creation.
  activity = [push("c", "kyle"), push("b", "kyle")];
  await approve();
  assert.equal(created.length, 0);

  // Admins made every push since the branch was created, the creating push carrying new commits as usual.
  // Pushes before an earlier deletion don't matter.
  activity = [push("c", "kyle"), push("b", "kyle", "branch_creation"), push("z", "sam")];
  await approve();
  assert.deepEqual(created, [[7, "c"]]);

  reviews.push({ state: "APPROVED", commit_id: "c", user: { login: "kylejs-bot[bot]" } });
  await approve();
  assert.equal(created.length, 1);
  reviews.length = 0;

  // The PR moved on while this ran.
  currentSha = "d";
  await approve();
  assert.equal(created.length, 1);
  currentSha = "c";

  // A push by an account with no access, a fork, or a non-admin author.
  activity = [push("c", null), push("a", "kyle", "branch_creation")];
  await approve();
  activity = [push("c", "kyle"), push("a", "kyle", "branch_creation")];
  pull.head.repo.full_name = "sam/pillar";
  await approve();
  pull.head.repo.full_name = "ky1ejs/pillar";
  pull.user.login = "sam";
  await approve();
  assert.equal(created.length, 1);

  // A failed read leaves the PR for a review, with a warning, rather than failing the job.
  pull.user.login = "kyle";
  github.rest.pulls.get = async () => {
    throw new Error("Resource not accessible");
  };
  await approve();
  assert.equal(created.length, 1);
  assert.match(warnings.at(-1), /Resource not accessible/);
});
