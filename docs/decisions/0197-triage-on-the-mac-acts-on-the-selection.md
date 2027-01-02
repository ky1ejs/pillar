# 0197. Triage on the Mac acts on the selection, with Apple Mail's shortcuts

- **Date:** 2027-01-02
- **Source:** Orca task PILLAR-274. Its criteria name the actions, the shortcuts ("Archive Control-Command-A, Trash Delete, Read/Unread Shift-Command-U") and a swipe on a row. They put the swipes on the other sides, which is out of date: the sides are the iPhone's ([0085](0085-inbox-swipes-keep-the-touched-thread.md)). The rest is the task author's choice, not Kyle's. Adds to [0125](0125-a-native-mac-app-joins-pillar-on-shared-modules.md). Uses the queue of [0082](0082-archive-replay-keeps-retry-state-with-the-intent.md), [0083](0083-replay-trash-and-label-edits-by-message.md) and [0086](0086-batch-bulk-mailbox-edits.md) as it is.

**Context.** The Mac's list selects several conversations, as any Mac list does, and the iPhone's has a mode for that. Nothing in Pillar marked mail unread, or marked several conversations read.

**Choice 1: the shortcuts are Apple Mail's.** Read from Mail's own menus on macOS 27.2 and from [its guide](https://support.apple.com/guide/mail/keyboard-shortcuts-mlhlb94f262b/mac):

| Action | In the Message menu | And |
|---|---|---|
| Mark as Read or Unread | Shift-Command-U | |
| Archive | Control-Command-A | |
| Move to Trash | Command-Delete | Delete, while the list has the focus |

Mail's menu shows Command-Delete too, and its list takes Delete alone. So Delete isn't a menu shortcut here: in the menu it would be taken from every text field in the window.

**Choice 2: one set of actions, in four places.** The toolbar, the Message menu and a row's context menu hold the same three buttons, and a swipe one of them. Each is disabled when it has nothing to act on. The menu and the toolbar act on the selection, the context menu on the row under the pointer or on the selection when that row is in it, and a swipe on its own row. A swipe to the right archives and one to the left trashes, as on the iPhone, where no setting changes it. The Message menu does nothing while another of the app's windows is in front, or while the main one is hidden or minimised.

A menu left open does what it says, to the conversations it was opened on, whatever a sync changes meanwhile. A shortcut goes by the selection at the press. A key held down acts once, since the conversations after the first weren't chosen.

**Choice 3: the selection moves on.** After Archive or Move to Trash it goes to the conversation below the lowest one that left, or above when none is below. It moves at the press, before the store has the edit, so pressing the key again acts on the next conversation. If the edit can't be stored, the selection goes back and an alert says so. An action on a row that isn't selected leaves the selection alone, and so does marking. A conversation that leaves by itself, such as one archived on the iPhone, is only deselected: choosing another would open mail nobody asked for.

**Choice 4: marking unread takes the whole conversation.** With any of the selection unread the action is Mark as Read, and otherwise Mark as Unread. Marking read takes the messages the list showed, so a reply that came after stays unread, as on the iPhone, which marks read only what an open thread shows ([0164](0164-opening-a-thread-marks-it-read.md)). Unread goes on every message the conversation shows, sent ones too, as a label does. Several conversations are one change in the queue, a new kind of 0086's bulk edit.

**What a reading pane has to add.** [0164](0164-opening-a-thread-marks-it-read.md) says it is reopened by a "Mark as Unread" action, "which must keep the open thread from marking itself read again". Nothing opens a conversation on the Mac yet, so this record leaves that rule to PILLAR-273.

**No undo.** The iPhone has none for these actions (0187), and the queue can take back an archive or a mark but not a trash.

**Reopen if (proposed).** A text field joins the main window, where Command-Delete deletes to the start of the line.
