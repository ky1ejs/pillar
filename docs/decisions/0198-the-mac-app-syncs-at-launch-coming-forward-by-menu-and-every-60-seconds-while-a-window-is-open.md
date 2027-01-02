# 0198. The Mac app syncs at launch, when it comes forward, by menu, when the network returns and every 60 seconds while a window is open

- **Date:** 2027-01-02
- **Source:** Orca task PILLAR-281, whose criteria name the triggers and the interval. The choices below them are the task author's, not Kyle's. Fills in [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md)'s "a sync at launch, when the app comes forward and every 60 seconds while open", and keeps [0176](0176-a-test-waits-on-a-condition-never-a-fixed-time-unless-time-is-the-proof.md): no test waits for real time.

**Context.** The Mac app has no push in its first version (0125 leaves out "syncing while closed"), so it syncs on its own while it is open. The iPhone syncs at launch, when it returns from the background, on pull to refresh and when the network returns; it has no timer.

**Choice 1: the triggers.**

| Trigger | What starts it |
|---|---|
| Launch | The main window's first sync, once the sign-in's restore has answered, as before. |
| Coming forward | `NSApplication.didBecomeActiveNotification`, read where the sign-in is already retried (0125's #322), so one place serves both: `AuthModel.resume` recovers the session and the sync runs once it has one. Only a coming forward after the app was left (`didResignActiveNotification`) syncs: the first is the launch's, which has synced. |
| Get New Mail, Try Again | Shift-Command-N in the Mailbox menu, as in Apple Mail, and the button beside a failed sync: `resume`, then a sync. Nothing else in the menu bar has that key, which a test checks. |
| The Mac wakes | `NSWorkspace`'s did-wake: `resume`, then a sync, if the network is there by then. It may have returned while the Mac still counted as asleep, or, on Ethernet, never have gone. Otherwise its return syncs. |
| The network returns | `NetworkMonitor`, as on the iPhone: `resume`, then a sync, which also sends what was queued. |
| The timer | `MailSyncTimer`, every `MailSyncTimer.interval`, **60 seconds**, one named constant in `MailFeature`. |

**Choice 2: when none may start.**

- **A sync is running, whoever started it.** The timer skips that interval, and after its own sync it waits a whole interval again, so a slow sync never queues a second one behind it. (The engine would answer a call made during a sync by one more sync; the timer doesn't ask.)
- **No main window is open.** The timer runs in a task tied to the window, and the other triggers check that a window is open. Settings alone is not one: it shows no mail.
- **The Mac sleeps.** The window hears `NSWorkspace`'s will-sleep and did-wake, stops the timer for the one and starts it, with a whole interval to wait, for the other.
- **Nobody is signed in.** Signed out, signing in and not configured have no timer. Signing out ends the sync under way (the sign-out hook cancels the engine) and the timer with it.
- **Missed intervals aren't made up.** A timer that sleeps through ten intervals runs one sync.
- **Gmail refused the last sync.** The timer skips the next five intervals, `SyncEngine.longestRetryDelay`, which is the longest the queue waits before it tries an edit again, or as many as the answer's `Retry-After` fills. That holds for a rate limit (429, or a 403 that says so), a 401, a missing scope, a disabled API, any other refusal and a 5xx. The client has made its own five tries by then for a limit or a 5xx. The timer then asks again, so a refusal that clears by itself needs nobody. Every other trigger still asks at once, and a sync that works ends the wait. With no connection nothing reached Gmail, so the next interval asks.

Nothing registers for push, a login item or background activity.

**Choice 3: what the window shows.** The iPhone's notes, from `MailFeature`: the failed-sync note over the mail, with a **Try Again** button on the Mac (the iPhone pulls to refresh; `InboxSyncNote(onRetry:)` is nil there), which goes after the next sync that works; and the outbox's notes (`OutgoingMailNotes`, which the iPhone now uses too). Queued archives, snoozes and sends replay through `SyncEngine`'s sync, as on the iPhone.

**Choice 4: the clock is passed in.** `MailSyncTimer` and the Mac's `SyncSchedule` take a `Clock`. `ManualClock`, in `MailFeature` for Debug builds, moves only when a test moves it.

**Cost.** An idle sync, with nothing new in Gmail, makes **two requests** to it in the fake's log: `history` and, off the sync's own path, `settings/sendAs`; every tenth also lists the labels. Over a day of open window that is about 1,440 syncs and 2,900 requests, and under one request a second at any time.

**Alternatives.** `NSBackgroundActivityScheduler` or a launch agent: both are background activity, which this goal leaves out. A sync on every wake, whatever the network: with none yet, it would show the offline note at once. A fixed-rate timer that queues missed syncs: it bursts after a sleep.

**Reopen if (proposed).** Push comes to the Mac (M5), which makes the timer a fallback or removes it.
