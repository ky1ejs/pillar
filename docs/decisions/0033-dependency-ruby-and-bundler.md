# 0033. Dependency: Ruby and Bundler

- **Date:** 2026-12-13
- **Source:** Kyle's choice in an agent session on 2026-12-13 to sign with match as Cut does (0031), which covers adding Ruby and Bundler; task PILLAR-71; `.tool-versions`, `Gemfile.lock`

**Context.** fastlane (0032) is a Ruby gem.

**Choice.** Ruby is pinned in `.tool-versions` (3.4.13), which `mise install` reads on a Mac and `ruby/setup-ruby` reads on the runner. Bundler is the one that ships with that Ruby, and `Gemfile.lock` records its version (`BUNDLED WITH`). Nothing in Ruby is installed globally. Dependabot doesn't read `.tool-versions`, so Ruby is bumped by hand, as Cut's is.

**Reason.** fastlane needs Ruby, and a pinned Ruby and lockfile make the owner's Mac and CI run the same code. The tests of the signing lanes' expiry logic (`ios/fastlane/test/signing_test.rb`) use only Ruby's standard library and minitest, so the scripts job runs them on the runner's own Ruby without a bundle.

**Alternative.** macOS's own Ruby, which Apple has deprecated and is too old for current fastlane.

**License.** Ruby: BSD-2-Clause or Ruby's own conditions, at the user's choice (Ruby's `COPYING`, checked 2026-12-13). Bundler: MIT (`gem specification bundler license`, checked 2026-12-13). Neither puts terms on the app: they run only at build time and never ship in it.

**Reopen if.** (proposed) 0031 is reversed and nothing else needs Ruby.
