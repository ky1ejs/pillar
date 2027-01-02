# 0193. The Mac upload runs with every release, with no variable of its own, and makes no GitHub deployment

- **Date:** 2027-01-02
- **Source:** Kyle on 2027-01-02, asked about the variable `TESTFLIGHT_MAC_READY`: "Let's just remove dependence on that env var", as the loop of PILLAR-261 passed it on to PILLAR-284. Choice 2 is the task author's, not Kyle's. Supersedes the variable in [0127](0127-mac-builds-reach-kyle-through-testflight-with-the-iphone-apps-bundle-id.md) ("Off until Kyle turns it on") and [0128](0128-three-workflows-change-for-the-mac-app.md) (`testflight.yml`); the rest of both holds. Builds on [0146](0146-testflight-releases-at-most-once-an-hour.md).

**Choice 1: no switch.** `upload-mac` runs with every release, under the same conditions as `upload`. `TESTFLIGHT_READY`, which is `true`, still turns both off together. Mac uploads alone stop with a pull request that removes the job.

**Choice 2: `upload-mac` names the `testflight` environment with `deployment: false`.** It needs the environment's secrets, but `scripts/testflight-decide` takes the environment's newest successful deployment for the last upload. With a deployment of its own, a Mac upload that passed while the iPhone's failed would count as the release, and the iPhone's fix would wait. [GitHub's documentation](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/control-deployments) says a job with `deployment: false` has the environment's secrets, makes no deployment, and still follows its wait timers and reviewers. So every deployment, old or new, is the iPhone upload's, and the script's logic doesn't change. `scripts/test-testflight-decide` fails if another job in the workflow makes one.

**What it costs.** The first release after the merge is the Mac upload's first real run. The hour counts from the iPhone's upload, so a failed Mac upload isn't tried again until the next release, unless someone re-runs the failed job.

**Alternative.** Have `scripts/testflight-decide` tell the two jobs' deployments apart by their log links: more code and more calls to GitHub, for what one line of the workflow does.

**Reopen if (proposed).** The Mac app needs releases of its own, or the environment gains a custom protection rule, with which a `deployment: false` job fails.
