# 0120. `mailto:` links open compose, and the default mail app entitlement waits for Apple

- **Date:** 2026-12-24
- **Source:** Kyle's request that Pillar can be set as the default mail app; Apple's [`com.apple.developer.mail-client`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.mail-client)

**Context.** iOS lists an app under Default Apps, Mail only if it declares the `mailto` scheme and is signed with `com.apple.developer.mail-client`. That entitlement is managed: Apple grants it on request from the Account Holder. An archive that claims it with a profile that lacks it fails to sign, and every push to main that touches `ios/` archives.

**Choice.**

- The app declares `mailto` and opens such a link in compose (`MailtoLink`): To, Cc, Bcc, subject and body are filled in. `from`, attachments and every other field are dropped, and nothing is sent without a tap on Send.
- A link follows 0062's one draft: a kept draft is offered first. Settings, an attachment preview and the snooze picker close for it. An open compose sheet closes with its draft kept, unless it is sending or loading a photo; the link then waits for it. A link tapped while signed out waits for the sign-in.
- The entitlement is not in `Pillar.entitlements` yet. `docs/testflight.md`, "Default mail app", has the steps to add it once Apple grants it.

**Reason.** Apple asks for the `mailto` scheme in the app that applies, so the handling ships first, and main keeps reaching TestFlight meanwhile. Any web page can write a link, so it may fill in only what the sheet shows.

**Reopen if.** Apple grants the entitlement (add it, and nothing here changes), or refuses it.
