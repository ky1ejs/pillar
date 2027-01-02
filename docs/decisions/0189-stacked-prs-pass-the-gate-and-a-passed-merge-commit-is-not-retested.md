# 0189. Stacked pull requests pass the gate, and a passed merge commit isn't tested again

- **Date:** 2027-01-01
- **Source:** Kyle's request to fix both after stacking pull requests: "make a fix that we can merge to main and then rebase the stacks so they work", and that CI "shouldn't" run again if the base did not change. This is Kyle's yes to the change in `ci.yml`.

**Context.** GitHub requires `main`'s checks of every pull request in a stack. The review gate looked only for pull requests that target `main`, so the ones above the bottom never got a `review-gate` status. Adding a pull request to a stack also started its CI again, on a merge commit that had just passed.

**Choice.**

- `review-gate.cjs` judges a pull request that targets `main`, or is in a stack whose base is `main`. Neither gate workflow changes. The script now differs from kstack's template, which the comment in `review-gate.yml` doesn't yet say.
- In `ci.yml`, when `ci-complete` passes on a pull request, it saves a cache entry named for the merge commit. `changes` looks for it, and a hit skips the jobs of all three targets. The repo checks still run.

**Reason.** The same merge commit is the same tree, so a second run can't find anything new but a flaky test. A lost cache entry only means the jobs run.

After such a skip, `scripts/ci-tested` finds no passed macOS job in the newest run, so the push to `main` runs them again.

**Reopen if.** kstack's template learns about stacks, or the repeated `test-scripts` run is worth skipping too.
