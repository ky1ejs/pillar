# 0192. Bug reports carry the app's log

- **Date:** 2027-01-01
- **Source:** Kyle in an agent session on 2027-01-01: "We should make it so that pillar can include logs like cut can on bugger reports"
- **Supersedes:** [0091](0091-dependency-bugger-2-1-0.md)'s "no log provider". The pin at Bugger 2.1.0 stands.

**Context.** 0091 left Bugger's logs off until there was a log known to hold no mail, a service that keeps text files and Kyle's yes. Orca's task intake now takes text attachments.

**Choice.** The app passes Bugger a log provider (`AppLog`): this launch's `os.Logger` entries under the app's two subsystems, read back with `OSLogStore`. The reporter can read them and leave them out. The service keeps one `logs.txt` that Orca would take and attaches it to the task. A log line never prints an error's own description: `logDescription(of:)` gives its type, domain and code, or the codes of a `LogSafeError`.

**Reason.** Kyle asked for it. The log ends up in Orca (0041), so it must hold no mail. Another SDK's subsystem is left out because nothing here controls what it logs.

**What it costs.** A log line says less about an unexpected error. The log starts at this launch, so a report after a crash and relaunch doesn't show what came before. Cut keeps the last day in its own log files.

**Not chosen.** (proposed) Log files that persist across launches, as Cut's `LoggingService` does: a second logging path and logs stored on disk.

**Reopen if.** (proposed) A report needs what an earlier launch logged.
