# 0150. A module's Debug-only pictures are code, and the remote image fetch and tracker list are in `PillarSync`

- **Date:** 2026-12-27
- **Source:** Orca task PILLAR-265, which moves Contacts and the avatars into `PillarContacts` and `PillarAvatars`. Its criteria ask how the Release app leaves out the fake photos and icons. The choices are the task author's, not Kyle's. Follows the graph in [0126](0126-the-apps-code-lives-in-one-local-swift-package-of-13-modules.md), and changes how [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md)'s fake icons are kept, not which there are.

**Context.** The app target left the fake pictures out of its Release build with `EXCLUDED_SOURCE_FILE_NAMES`, and kept Xcode from rewriting the PNGs with `COMPRESS_PNG_FILES`. Neither setting reaches into a package, and a package's manifest can limit a resource to a platform but not to a configuration. The icons' fetch also used code that sat with the mail web view in the app target, where a module can't reach it.

**Choice 1: a module's Debug-only pictures are base64 in a Swift file, inside `#if DEBUG`.** The two photos are in `FakeContactPhotos.swift` and the two icons in `FakeDomainIcons.swift`, 4 KB of PNG in all. The compiler leaves them out of Release, with the fakes that read them. The Debug app gets the same bytes the files had, so the fake sites still serve an icon in the form a site does. To see or replace one, decode or encode it with the `base64` command. This suits a few small files. Larger fixtures, such as the fake Gmail's, need a way of their own when they move.

**Choice 2: `RemoteImageFetcher`, its transport and `TrackerHosts` are in `PillarSync`.** `PillarAvatars` and the mail web view both fetch with them, and both sit above core, where neither may import the other. `PillarSync` already holds the images' cache. The list, `TrackerHosts.txt`, moves with them. What a mail's web view does with images, `RemoteImages.decide` and the scheme handler, stays where it was.

**Choice 3: no image crosses `PillarAvatars`' API.** The app hands it a sender and gets a view, `AvatarView`. Inside, an image is a `CGImage`, which both platforms have. The one colour that came from UIKit, `systemGray5` behind a photo with transparent parts, is written out with its four values, and a hosted test compares them with the system's.

**Also.** `NewestFirstReads` is in `PillarContacts` and not in `PillarAvatars`, as the task has it: only `LiveContacts` uses it, and `PillarContacts` can't import `PillarAvatars`. `PillarSyncTesting` is a target for tests alone, with no product: the loopback server that two modules' tests share, which 0126 allows once two test targets share a helper. The test helpers that the app's tests share with `PillarAvatarsTests` are one folder, `ios/Modules/Tests/PillarAvatarsTests/Shared`, compiled into both, since the app's tests can't link a module without giving it a second copy ([0140](0140-modules-are-static-grdb-is-one-framework-and-the-pins-are-one-file.md)).

**Alternatives for choice 1.** Leave the pictures in the app target and pass them in: the fakes would then work only inside the app, not in a module's tests or the Mac app. Read the configuration from the environment in `Package.swift`: Xcode doesn't set it, so a Release archive could carry them unnoticed. Delete them from the built app in a script: the package's bundle is copied by a step the project doesn't order.

**Reopen if.** SwiftPM lets a resource depend on the configuration, or a module needs Debug-only files too large to keep as text.
