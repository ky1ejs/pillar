# 0170. A logo's time limit counts work, and a lookup the app's suspension may have cut off never keeps "none"

- **Date:** 2026-12-29
- **Source:** PILLAR-386 (goal: sender avatars), found from a failed CI run on a busy Mac.
- **Supersedes** what the time limit counts and where it is checked, in "Bounds" of [0135](0135-a-companys-published-logo-comes-before-its-websites-icon.md) and [0156](0156-the-logo-reader-takes-arcs-smooth-curves-circles-transforms-and-opacity.md). Adds a condition to when "none" is kept in 0135, [0106](0106-domain-icons-come-once-from-the-senders-own-domain.md), [0124](0124-a-redirect-to-a-missing-host-is-no-image-at-that-path.md), [0131](0131-a-companys-main-domain-is-asked-for-its-icon-first.md), [0155](0155-a-companys-logo-record-is-looked-up-at-its-main-domain-only-by-the-systems-resolver.md) and [0161](0161-a-companys-home-page-is-read-for-its-icon-as-a-last-resort.md). The rest of each stays.

**Context.** The reader stopped 2 seconds after it began, by a clock that goes on while the app is suspended or waits for a processor. A file it stops at is refused, and "no logo" is kept until sign-out. So a good logo, which takes a few milliseconds, was lost for good when the app was held part way.

## The logo reader's limit

- **2 seconds of the reading thread's processor time,** for the reading and the drawing together. Time in which the thread doesn't run doesn't count. The whole read stays on one thread, the system's XML parser and Core Graphics' scaling included: in the measurements below, the app's other threads used less than 0.1 milliseconds. Core Graphics' part is of a fixed size, whatever the file.
- **Checked** at every element, path command and transform, as before, and at every row of the drawing, no longer at each shape in it. A row of the costliest file takes about 0.6 milliseconds. Reading this clock takes about 0.1 microseconds, and at each shape the checks made one file take 1.7 times as long.
- **Why still 2 seconds.** The costliest file found, 0156's, takes 0.26 to 0.28 seconds of processor time, and 0.54 to 0.90 at background priority (an optimised build on the Mac Studio, an M5 Max, 2026-12-29, load average about 15). An ordinary logo takes 1 to 4 milliseconds. So a phone whose cores are half as fast still draws every allowed file, and a good logo has room for hundreds of times its cost. No iPhone was measured.

## An app that is left

- **"None" isn't kept if the app was out of use for 5 seconds or longer** between the start of a request and its answer. That goes for "no such record" and "no such host" too. The system may have suspended the app then. It doesn't say so, and some of the errors it may give count as a site's answer. The logo or the icon stays unknown, as after a timeout, and is asked for again a day later at the earliest. A picture that came is kept.
- **Nor does a site's answer after such a time settle what DNS didn't find before it.** The network may have changed.
- **A day on which that happens** isn't one of the three after which "no such record" or a page's failing icon counts as none. A logo's lookup that times out or that the app's absence spoils does count towards the three days without an answer in 0161, after which the home page is asked for though the logo is still unknown.
- **Left for less than 5 seconds,** a lookup runs on and keeps what it finds, as [0157](0157-verified-mail-in-the-inbox-has-its-companys-main-domain-looked-up.md) has it.

**Alternatives.** A longer limit by the same clock still loses a logo to a long suspension. Keeping nothing of a read that ran out of time would ask for a hostile file each day. Sorting the system's errors by whether a suspension can cause them needs a list nobody publishes, and doesn't cover DNS. Keeping nothing after any time out of use would drop the answers of lookups that end just after the app is left.

## Limits

- A real "none" that comes more than 5 seconds after the app is left is asked for once more. Before an open it uses one of 0157's three tries.
- A suspension of less than 5 seconds isn't noticed. What its requests then give is judged as on any network.
- What the system does to a request or a DNS lookup of a suspended app wasn't tried on a phone.
- Companies already kept as having no logo by the old limit stay so.

**Reopen if.** (proposed) Logos are still lost, or a file that is no logo reaches the limit on a phone.
