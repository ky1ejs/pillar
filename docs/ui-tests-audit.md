# UI tests audit

One verdict for each of the 110 UI tests in `ios/PillarUITests` at commit `917fd8bb2a503dac9614cca66e1a6cd5c32f30a2`, under decision [0133](decisions/0133-a-new-behaviour-is-proved-by-a-hosted-test-unless-it-needs-xcuitest.md): a behaviour is proved by a hosted test on fake data unless it needs what only XCUITest can drive, which is the system keyboard, a sheet or alert the system presents, a real gesture, or the app being terminated and launched again. Task PILLAR-308. No test is changed here: Kyle decides which leave the suite.

- **keep**: the test has one of the four needs.
- **convert**: a hosted test on fake data in `ios/PillarTests` can prove the same thing; the row says where it would live.
- **delete**: an existing unit or hosted test already proves the same thing; the row names its file and test, under `ios/PillarTests/` unless the path starts with another target.

Each verdict comes from reading the test and the app code it drives. Typing into the keyboard only to fill a field, or a tap that only gets to the screen under test, is not a need; a check of where a view sits while the keyboard is up, or of what a drag does, is. Alerts and dialogs the app presents itself (SwiftUI `alert` and `confirmationDialog`) and the fakes' Contacts and Google answers are not system sheets. A row's last column says why where the call is close.

## Durations

Each test's time is its median over the five newest passing `test-ios` jobs on main, read from the jobs' logs (`✔ testName (12.345 seconds)` under each `Test Suite 'Class' started` line inside `PillarUITests.xctest`):

| Run | `test-ios` job | Commit |
|---|---|---|
| 52104075831 | 161111635159 | `de93c46` |
| 52101836408 | 161104447669 | `d885072` |
| 52091118596 | 161070038347 | `8ae79eb` |
| 52091004662 | 161069641852 | `0caf533` |
| 52090827951 | 161069024808 | `a5096b3` |

Run 52114902149, main's newest, skipped `test-ios`, so it has no times. Two tests were added after the oldest two jobs and have three samples each; their rows say so. A test's time includes its share of the shared launch (`SharedApp`), and a test that launches the app afresh carries that launch.

## Totals

| Verdict | Tests | Seconds |
|---|---:|---:|
| keep | 38 | 559.5 |
| convert | 36 | 301.5 |
| delete | 36 | 271.9 |
| all | 110 | 1,132.9 |

| Class | Tests | Seconds | keep | convert | delete |
|---|---:|---:|---|---|---|
| AppLaunchTests | 1 | 6.9 | 1, 6.9 s | 0, 0.0 s | 0, 0.0 s |
| AvatarTests | 8 | 71.1 | 0, 0.0 s | 4, 38.7 s | 4, 32.4 s |
| ComposeTests | 27 | 510.5 | 12, 317.1 s | 7, 82.5 s | 8, 110.9 s |
| InboxTests | 39 | 275.2 | 21, 197.6 s | 11, 60.6 s | 7, 17.0 s |
| RecipientSuggestionTests | 5 | 75.8 | 1, 13.5 s | 1, 19.9 s | 3, 42.4 s |
| ReplyTests | 4 | 51.0 | 0, 0.0 s | 1, 20.6 s | 3, 30.4 s |
| ReportTests | 1 | 11.2 | 0, 0.0 s | 1, 11.2 s | 0, 0.0 s |
| SearchTests | 11 | 72.6 | 2, 17.5 s | 3, 19.7 s | 6, 35.4 s |
| SignInTests | 9 | 9.3 | 0, 0.0 s | 4, 5.9 s | 5, 3.4 s |
| SnoozedTests | 5 | 49.3 | 1, 6.9 s | 4, 42.4 s | 0, 0.0 s |

With every convert and delete done, the UI suite would take about **559.5 s** (9.3 min) of the 1,132.9 s (18.9 min) it takes now, 573.4 s less. That counts the kept tests' medians only: the converted tests' own hosted time is not in it (decision 0133 estimates it as a small fraction of a UI test's), and a kept test that now shares a launch may pay for one of its own once the tests before it go.

## Proposed order of the conversions

By seconds saved: `ComposeTests` first, then the other tests of 20 s or more, then the rest. A delete needs no new test, so the deletes can go in one pull request of their own (below), apart from the one whose row asks for a check to move first.

| # | Class | Test | Seconds | Hosted test in |
|---:|---|---|---:|---|
| 1 | ComposeTests | `testFocusToAndSubjectFitIn88PointsWithTheKeyboardUp` | 18.1 | `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`) |
| 2 | ComposeTests | `testToIsASummaryOfAKeptDraftsRecipientsAndExpandsOnATap` | 14.8 | `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`) |
| 3 | ComposeTests | `testABccWithTheCursorStaysWhenTheControlClosesTheRows` | 12.4 | `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`) |
| 4 | ComposeTests | `testAMailtoLinkOpensOverSettingsAndTheDraftDialog` | 11.3 | `ios/PillarTests/RootViewTests.swift` |
| 5 | ComposeTests | `testSendsWhileSignInHandoffToTheMailServiceIsUnavailable` | 10.2 | `ios/PillarTests/Compose/ComposeSendTests.swift` |
| 6 | ComposeTests | `testMailtoLinksOpenOverAnAttachmentPreview` | 8.1 | `ios/PillarTests/RootViewTests.swift` |
| 7 | ComposeTests | `testTheFromAddressReadsAsFromWithTheAddressAsItsValue` | 7.6 | `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`) |
| 8 | ReplyTests | `testAReplyWithADraftKeptOffersTheDraftFirst` | 20.6 | `ios/PillarTests/RootViewTests.swift` |
| 9 | RecipientSuggestionTests | `testTwoMayaChensShowOfflineAndTheFirstCanBeEditedWithoutLosingTheBody` | 19.9 | `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`) |
| 10 | InboxTests | `testBulkLabelAppliesToBothConversationsAndSingleRemovalStaysLocal` | 13.4 | `ios/PillarTests/Mail/MailModelTests.swift` |
| 11 | AvatarTests | `testSettingsAsksForContactsAndTheirPhotosShow` | 13.3 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |
| 12 | SnoozedTests | `testOfflineSchedulesAreSortedRescheduledAndRestored` | 13.1 | `ios/PillarSyncTests/SnoozeTests.swift` |
| 13 | SnoozedTests | `testSnoozedReportRedactsRows` | 11.5 | `ios/PillarTests/Reporting/MailScreenshotTests.swift` |
| 14 | ReportTests | `testAReportFromSettingsReachesTheService` | 11.2 | `ios/PillarTests/Reporting/BugReportingTests.swift` |
| 15 | InboxTests | `testAnHTMLMailRendersInAWebView` | 10.5 | `ios/PillarTests/Mail/MailWebViewTests.swift` |
| 16 | AvatarTests | `testAllowingContactsInComposeShowsPhotosToo` | 9.4 | `ios/PillarTests/Avatars/ContactPhotosTests.swift` |
| 17 | SnoozedTests | `testDelayedGmailReplyKeepsLatestLocalScheduleThenCancellation` | 9.4 | `ios/PillarSyncTests/SnoozeTests.swift` |
| 18 | InboxTests | `testASyncedInlineImageShowsOffline` | 9.2 | `ios/PillarTests/Mail/MailWebViewTests.swift` |
| 19 | SearchTests | `testSnoozeLeavesInboxSearchAndCanBeCancelledFromAllMail` | 9.0 | `ios/PillarTests/Mail/SearchModelTests.swift` |
| 20 | SnoozedTests | `testSnoozePickerReportShowsPickerWhileThreadIsCovered` | 8.4 | `ios/PillarTests/Reporting/MailScreenshotTests.swift` |
| 21 | AvatarTests | `testAnInboxRowAndASearchResultShowTheAvatar` | 8.0 | `ios/PillarTests/Avatars/InboxRowAvatarTests.swift` |
| 22 | AvatarTests | `testDeniedContactsAreExplainedInSettingsOnly` | 8.0 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |
| 23 | SearchTests | `testGmailSnoozedLabelIsReadOnlyInThreadLabels` | 7.2 | `ios/PillarTests/Mail/ThreadViewTests.swift` (new) |
| 24 | InboxTests | `testACachedInboxShowsWhileTheRestoreNeverAnswers` | 6.3 | `ios/PillarTests/RootViewTests.swift` |
| 25 | InboxTests | `testArchiveFromThreadDetail` | 6.0 | `ios/PillarTests/Mail/ThreadViewTests.swift` (new) |
| 26 | InboxTests | `testSignInSyncsAndOpensAFixtureThread` | 5.1 | `ios/PillarTests/RootViewTests.swift` |
| 27 | SearchTests | `testArchivingFromInboxSearchRefreshesItsResults` | 3.5 | `ios/PillarTests/Mail/SearchModelTests.swift` |
| 28 | InboxTests | `testBulkTrashRemovesTwoCachedThreadsWhileOffline` | 2.9 | `ios/PillarTests/Mail/MailModelTests.swift` |
| 29 | InboxTests | `testParkedArchiveCanBeRetriedFromTheInbox` | 2.0 | `ios/PillarTests/Mail/MailModelTests.swift` |
| 30 | InboxTests | `testTrashFromThreadDetail` | 2.0 | `ios/PillarTests/Mail/ThreadViewTests.swift` (new) |
| 31 | InboxTests | `testReturningToTheForegroundSyncs` | 1.9 | `ios/PillarTests/Mail/MailModelTests.swift` |
| 32 | SignInTests | `testRefusedHandOffCanBeLinkedAgain` | 1.8 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |
| 33 | SignInTests | `testSignInReachesTheSignedInRootView` | 1.7 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |
| 34 | InboxTests | `testALongPlainTextMailHasItsLinks` | 1.3 | `ios/PillarTests/Mail/MessageTextTests.swift` |
| 35 | SignInTests | `testNotLinkedSurvivesARelaunchAndCanBeLinked` | 1.3 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |
| 36 | SignInTests | `testUnreachableServiceStillSignsIn` | 1.1 | `ios/PillarTests/Settings/SettingsViewTests.swift` (new) |

One convert outside `ComposeTests` takes 20 s or more, at 8. The 8 tests of 20 s or more, 289.8 s together:

| Test | Class | Seconds | Verdict |
|---|---|---:|---|
| `testFR24SendAndCancelStayWhileTypingAtLargeTextSizes` | ComposeTests | 61.7 | keep |
| `testFocusSendAndCancelStayWhileScrollingALongMessage` | ComposeTests | 61.1 | keep |
| `testAllFiveOfflineActionsSurviveTerminationAndReconnect` | ComposeTests | 51.5 | keep |
| `testAttachingUnderALongMessageScrollsThePreviewsIntoView` | ComposeTests | 29.8 | keep |
| `testAPastedListDropsADuplicateKeepsAMalformedEntryAndSurvivesReopen` | RecipientSuggestionTests | 23.4 | delete |
| `testCachedMailTriageAndSendDuringSchedulerOutage` | ComposeTests | 21.7 | delete |
| `testAReplyWithADraftKeptOffersTheDraftFirst` | ReplyTests | 20.6 | convert |
| `testNextMovesThroughTheVisibleFieldsAndKeepsWhatWasTyped` | ComposeTests | 20.0 | keep |

The deletes, by seconds saved:

| Test | Class | Seconds |
|---|---|---:|
| `testAPastedListDropsADuplicateKeepsAMalformedEntryAndSurvivesReopen` | RecipientSuggestionTests | 23.4 |
| `testCachedMailTriageAndSendDuringSchedulerOutage` | ComposeTests | 21.7 |
| `testFR24ANewMailIsSent` | ComposeTests | 17.6 |
| `testAContactsPhotoReplacesTheirCompanysIcon` | AvatarTests | 15.4 |
| `testFR24ANewMailWithTwoAttachmentsIsSentWithTheirBytes` | ComposeTests | 14.7 |
| `testCcBccOpensClosesAndReadsWhatItHolds` | ComposeTests | 12.4 |
| `testFR24AReplyToTheAliasGoesFromTheAliasIntoItsThread` | ReplyTests | 12.3 |
| `testAGmailRefusalKeepsTheSheetAndItsText` | ComposeTests | 12.2 |
| `testAnInvalidBccStaysShownWhenCcAndBccClose` | ComposeTests | 12.2 |
| `testToStaysExpandedWhileItHoldsAnEntryThatIsNotAnAddress` | ComposeTests | 11.0 |
| `testRightSwipeArchivesAndLeftSwipeMovesToTrash` | SearchTests | 10.8 |
| `testSuggestFromContactsAsksAndAddsContacts` | RecipientSuggestionTests | 10.1 |
| `testSearchFindsInboxMailAndAllMailAddsArchivedMail` | SearchTests | 10.1 |
| `testFR24AForwardGoesToANewAddressAsANewThread` | ReplyTests | 9.4 |
| `testFR21ThePickerListsTheVerifiedAddresses` | ComposeTests | 9.1 |
| `testContactsDeniedKeepsStoredMailsPeople` | RecipientSuggestionTests | 8.9 |
| `testFR24AForwardCarriesTheOriginalsAttachmentsByteForByte` | ReplyTests | 8.7 |
| `testACompanysIconShowsOnceItsMailIsOpened` | AvatarTests | 8.4 |
| `testACachedHTMLThreadOpensOffline` | InboxTests | 7.9 |
| `testEachMessageInAThreadShowsTheAvatar` | AvatarTests | 6.1 |
| `testAllMailFindsAndOpensArchivedMailOnlyGmailHolds` | SearchTests | 5.5 |
| `testMissingGmailAccessAsksGoogleAgainThenSyncs` | InboxTests | 5.0 |
| `testAllMailOfflineKeepsStoredResults` | SearchTests | 3.3 |
| `testSearchFindsCachedMailOffline` | SearchTests | 3.1 |
| `testALinkInAPlainTextMailOpensTheBrowser` | InboxTests | 2.6 |
| `testClearingTheSearchShowsTheInbox` | SearchTests | 2.6 |
| `testACompanysSubdomainShowsTheMainDomainsIcon` | AvatarTests | 2.5 |
| `testLinkWithAnotherAccountIsRefused` | SignInTests | 1.2 |
| `testRestoredSessionOpensOnTheRootView` | SignInTests | 1.0 |
| `testFailedSignInShowsTheError` | SignInTests | 0.6 |
| `testTheFirstSyncShowsProgressThenTheInbox` | InboxTests | 0.5 |
| `testADisabledGmailAPISaysSo` | InboxTests | 0.4 |
| `testAFailedFirstSyncShowsTheErrorAndRetry` | InboxTests | 0.3 |
| `testAnEmptyInboxSaysSo` | InboxTests | 0.3 |
| `testNotConfiguredSaysSo` | SignInTests | 0.3 |
| `testOfflineLaunchWithAKeptSessionOpensOnTheRootView` | SignInTests | 0.3 |

## Every test

Seconds is the median; *n = 3* marks a test with three samples. Needs lists which of the four the test has.

| Class | Test | Seconds | What it asserts | Needs | Verdict | Where, or why |
|---|---|---:|---|---|---|---|
| AppLaunchTests | `testLaunchShowsSignIn` | 6.9 | a cold launch on signed-out fakes shows the sign-in screen | relaunch | **keep** | The one real launch, which every later test shares; deleting it moves its cost to the next class |
| AvatarTests | `testACompanysIconShowsOnceItsMailIsOpened` | 8.4 | a verified company's icon shows in the thread, then on its row and a search result, only once opened; failed mail keeps initials | none | **delete** | Proved by `Avatars/OpenedDomainTests.swift` openingAVerifiedCompanysMailRecordsItsDomain; `Avatars/InboxRowAvatarTests.swift` onlyVerifiedMailShowsItsDomainsIcon; `Avatars/ThreadAvatarTests.swift` onlyAMessageThatPassedShowsItsDomainsIcon. A search result is the same `InboxRow`; typing in search only fills the field |
| AvatarTests | `testACompanysSubdomainShowsTheMainDomainsIcon` | 2.5 | a subdomain's opened mail and an unopened sibling subdomain's row show the main domain's icon | none | **delete** | Proved by `Avatars/ThreadAvatarTests.swift` aSubdomainsMailShowsItsMainDomainsIcon; `Avatars/DomainIconWalkTests.swift` anUnopenedSubdomainShowsItsMainDomainsIcon |
| AvatarTests | `testAContactsPhotoReplacesTheirCompanysIcon` | 15.4 | allowing Contacts in Settings puts a contact's photo in place of the company icon in inbox, thread and search | none | **delete** | Proved by `Avatars/AvatarSourcesTests.swift` aPhotoReplacesWhatWasThereAndGivesItBack; `Avatars/ContactPhotosTests.swift` askingShowsThePromptOnceAndAvatarsLookAgain. The Contacts answer comes from `FakeContacts`, not a system alert |
| AvatarTests | `testAllowingContactsInComposeShowsPhotosToo` | 9.4 | allowing Contacts from compose's suggestion row makes photos show in the inbox | none | **convert** | In `ios/PillarTests/Avatars/ContactPhotosTests.swift`. Close: no test ties compose's ask to the inbox's photos; the fake answers, no system alert |
| AvatarTests | `testAnInboxRowAndASearchResultShowTheAvatar` | 8.0 | an inbox row and a search row each hold one 40 pt avatar and are read without its initials | none | **convert** | In `ios/PillarTests/Avatars/InboxRowAvatarTests.swift`. The read label isn't asserted by a hosted test yet |
| AvatarTests | `testDeniedContactsAreExplainedInSettingsOnly` | 8.0 | denied Contacts: Settings says where to turn it on, with no alert, and rows keep initials | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). The denial is the fake's; Settings' contact-photo states have no hosted test |
| AvatarTests | `testEachMessageInAThreadShowsTheAvatar` | 6.1 | each message of an open thread has one 40 pt avatar | none | **delete** | Proved by `Avatars/ThreadAvatarTests.swift` everyMessageHasAnAvatarAtTheLeadingEdge |
| AvatarTests | `testSettingsAsksForContactsAndTheirPhotosShow` | 13.3 | Settings' row asks for Contacts, goes once allowed, Close reads Close, and photos show in inbox, thread and search | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). The photos are proved (`ContactPhotosTests`); Settings' row and Close label aren't |
| ComposeTests | `testABccWithTheCursorStaysWhenTheControlClosesTheRows` | 12.4 | closing Cc/Bcc keeps an invalid Bcc that has the cursor, with the cursor, while it is corrected | none | **convert** | In `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`). Close: the model side is `ComposeModelTests` aRowWithTheCursorStaysWhenTheControlClosesTheRowsAroundIt; what's left is the text view keeping first responder, which a hosted window can check |
| ComposeTests | `testAGmailRefusalKeepsTheSheetAndItsText` | 12.2 | Gmail's refusal shows a message and keeps the sheet and its subject | none | **delete** | Proved by `Compose/ComposeModelTests.swift` eachFailureHasItsOwnMessage; `Compose/ComposeSendTests.swift` aRefusedSendReopensForRetryOrCanBeCleared. Typing only fills the fields |
| ComposeTests | `testAMailtoLinkOpensComposeFilledIn` | 14.9 | a mailto link launches the app into a filled compose; a second, through the system, offers the kept draft first | relaunch | **keep** | Close: parsing and the draft offer are `MailtoLinkTests`; `open(_:)` relaunches the app on the link, which only XCUITest drives |
| ComposeTests | `testAMailtoLinkOpensOverSettingsAndTheDraftDialog` | 11.3 | a link to the running app closes Settings, and one that arrives over the kept-draft dialog takes it over | none | **convert** | In `ios/PillarTests/RootViewTests.swift`. Close: the link reaches the running app as `onOpenURL`, which a hosted test can call with Settings and the dialog up; the dialog is the app's own |
| ComposeTests | `testANewMailOpensWithTheCursorInTo` | 11.0 | a new mail opens with To focused and the keyboard up | keyboard | **keep** | Asserts the system keyboard is up on open |
| ComposeTests | `testAllFiveOfflineActionsSurviveTerminationAndReconnect` | 51.5 | five offline actions and a queued send survive the app being terminated, and reconnecting sends the mail once | relaunch | **keep** | `PillarSyncTests/OfflineJourneyTests.swift` allFiveOfflineActionsSurviveReopeningAndReachAnotherClientOnce proves the same over a reopened store; only the process kill is this test's own |
| ComposeTests | `testAnInvalidBccStaysShownWhenCcAndBccClose` | 12.2 | a Bcc holding a non-address stays shown, with its line, when the control closes the rows | none | **delete** | Proved by `Compose/ComposeModelTests.swift` aFieldWithAnEntryThatIsNotAnAddressIsNeverHidden; `Compose/ComposeModelTests.swift` anEntryThatIsNotAnAddressIsMarkedAndBlocksSend |
| ComposeTests | `testAttachingUnderALongMessageScrollsThePreviewsIntoView` | 29.8 | with the keyboard up the long message's last line sits above the bar; previews scroll into view and read name and size | keyboard | **keep** | Asserts positions against the keyboard; the preview labels alone are `ComposeAttachmentTests` aPreviewsLabelHasItsNameSizeAndState |
| ComposeTests | `testCachedMailTriageAndSendDuringSchedulerOutage` | 21.7 | with the snooze scheduler unreachable, archive, snooze and send still work on cached mail | none | **delete** | Proved by `PillarSyncTests/OfflineJourneyTests.swift` onlyTheSchedulerWaitsDuringServiceOutage. The relaunch only sets launch arguments; nothing is asserted across it |
| ComposeTests | `testCcBccOpensClosesAndReadsWhatItHolds` | 12.4 | Cc/Bcc open on a tap, hide once empty without the cursor, and the control reads "Cc 2" when closed | none | **delete** | Proved by `Compose/ComposeModelTests.swift` ccAndBccOpenOnATapAndCloseOnceEmptyWithoutTheCursor; `Compose/ComposeModelTests.swift` theCcBccIndicatorReadsWhichHoldAddressesAndHowMany |
| ComposeTests | `testFR21ThePickerListsTheVerifiedAddresses` | 9.1 | the From menu lists the primary and accepted alias, not the pending one, with the primary chosen; Send is off | none | **delete** | Proved by `Compose/ComposeModelTests.swift` fr21ThePickerListsTheSendableAddressesWithTheDefaultChosen; `Compose/ComposeModelTests.swift` sendIsOffWithNoRecipient. Its "From" label check is the same as testTheFromAddressReadsAsFromWithTheAddressAsItsValue's |
| ComposeTests | `testFR24ANewMailIsSent` | 17.6 | a filled mail from the alias reaches the fake Gmail once, the sheet closes and no draft is kept | none | **delete** | Proved by `Compose/ComposeSendTests.swift` fr24ANewMailReachesTheFakeGmailAsWritten; `Compose/ComposeModelTests.swift` theDraftStoreKeepsOneDraftUntilDeleted. Typing only fills the fields |
| ComposeTests | `testFR24ANewMailWithTwoAttachmentsIsSentWithTheirBytes` | 14.7 | two attachments show as rows, one is removed, and Gmail gets both with their bytes, types and names | none | **delete** | Proved by `Compose/ComposeSendTests.swift` fr24ANewMailsAttachmentReachesTheFakeGmailWithItsBytesTypeAndName; `Compose/ComposeAttachmentTests.swift` fr24APickedFileIsAttachedBesideTheDraftAndRemoved. Close: its one keyboard check (attaching puts the keyboard away) has no other test; move it into testAttachingUnderALongMessageScrollsThePreviewsIntoView first |
| ComposeTests | `testFR24SendAndCancelStayWhileTypingAtLargeTextSizes` | 61.7 | at four text sizes, with the keyboard up, Send, Cancel and the From address stay on the bar with room to read | keyboard | **keep** | The bar must stay on screen while the keyboard is up; its layout at each size alone could be a hosted render, which would save three of its four launches |
| ComposeTests | `testFocusAReplyWrittenAboveItsQuoteKeepsTheTypedLineAboveTheKeyboard` | 14.1 | a long reply typed above its quote keeps the line with the cursor above the keyboard | keyboard | **keep** |  |
| ComposeTests | `testFocusAReplyWrittenAboveItsQuoteScrollsBackToTheToRow` | 15.3 | with the keyboard up, swiping down scrolls the sheet back to the To row | keyboard, gesture | **keep** |  |
| ComposeTests | `testFocusSendAndCancelStayWhileScrollingALongMessage` | 61.1 | at two sizes a long message scrolls the rows away, the bar stays put, and the last line stays above the keyboard | keyboard | **keep** |  |
| ComposeTests | `testFocusToAndSubjectFitIn88PointsWithTheKeyboardUp` | 18.1 | the To and subject rows take at most 88 pt together at the default size and grow at XXL | none | **convert** | In `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`). Close: it measures the rows' heights, which the keyboard doesn't change; a hosted render at two sizes measures the same |
| ComposeTests | `testMailtoLinksOpenOverAnAttachmentPreview` | 8.1 | a link closes an open attachment preview, and a second straight after isn't lost | none | **convert** | In `ios/PillarTests/RootViewTests.swift`. Close: what is asserted is which link wins, the app's routing; Quick Look is only open around it |
| ComposeTests | `testNextMovesThroughTheVisibleFieldsAndKeepsWhatWasTyped` | 20.0 | the keyboard's return key reads Next and walks the shown fields, keeping what was typed | keyboard | **keep** | Close: the order is `ComposeModelTests` nextFollowsTheRowsTheSheetShows; the return key's label is the system keyboard's |
| ComposeTests | `testNextWithToSelectedKeepsItsAddress` | 9.4 | Return with To's text selected by a double-tap keeps the address and moves on | keyboard, gesture | **keep** |  |
| ComposeTests | `testSendsWhileSignInHandoffToTheMailServiceIsUnavailable` | 10.2 | after signing in with the service unreachable, a new mail still reaches Gmail | none | **convert** | In `ios/PillarTests/Compose/ComposeSendTests.swift`. No test sends with the hand-off owed; `AuthModel` on `FakeMailServiceClient` can be the token provider |
| ComposeTests | `testTheAttachmentBarIsHiddenWhileARecipientOrTheSubjectIsWritten` | 14.0 | with the keyboard up in To, Cc or the subject the bar is hidden, and it comes back in the message | keyboard | **keep** | Close: `showsAttachmentBar` reads the keyboard's frame (`keyboardIsUp`), so it needs the real keyboard up |
| ComposeTests | `testTheAttachmentBarSitsAboveTheKeyboardWhileTheMessageIsWritten` | 14.3 | the bar sits 10 pt above the keyboard with Photos, Files and dismiss, and drops to the sheet's bottom when it goes | keyboard | **keep** |  |
| ComposeTests | `testTheFromAddressReadsAsFromWithTheAddressAsItsValue` | 7.6 | the From control is one element labelled From with the address as its value | none | **convert** | In `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`). An accessibility check of the view |
| ComposeTests | `testToIsASummaryOfAKeptDraftsRecipientsAndExpandsOnATap` | 14.8 | a kept draft's To is a summary button read as every address; a tap expands it to wrapped chips; it collapses when the cursor leaves | none | **convert** | In `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`). Most is proved (`ComposeModelTests` toCollapsesWhileNoRecipientFieldHasTheCursor, aKeptDraftOpensAsItWasLeft; `RecipientChipTests` theChipsWrapWithinTheFieldsWidth); the summary's accessibility isn't |
| ComposeTests | `testToStaysExpandedWhileItHoldsAnEntryThatIsNotAnAddress` | 11.0 | To with a non-address entry stays expanded with its error line | none | **delete** | Proved by `Compose/ComposeModelTests.swift` aFieldWithAnEntryThatIsNotAnAddressIsNeverHidden |
| InboxTests | `testACachedHTMLThreadOpensOffline` | 7.9 | a cached HTML thread opens and renders its text with Gmail offline | none | **delete** | Proved by `Mail/MailModelTests.swift` cachedThreadsOpenAndReadWithTheNetworkDown; `Mail/MailWebViewTests.swift` onlyTheMailsOwnDocumentLoads. Close: the web view loads only the stored markup, online or not |
| InboxTests | `testACachedInboxOpensAndReadsOffline` | 5.9 | a cold launch offline shows the cached inbox, times launch to inbox, says Gmail is unreachable and opens a thread | relaunch | **keep** | The launch time is measured from the process's start |
| InboxTests | `testACachedInboxShowsWhileTheRestoreNeverAnswers` | 6.3 | with the restore hung, the cached inbox shows with no sync error, triage is off and swipes change nothing | none | **convert** | In `ios/PillarTests/RootViewTests.swift`. `RootViewTests` aCachedInboxShowsWhileTheLaunchRestoreWaits proves the inbox; triage being off isn't. The swipes only check nothing happens |
| InboxTests | `testADisabledGmailAPISaysSo` | 0.4 | Gmail API disabled reads as the setup step with its codes and no access button | none | **delete** | Proved by `Mail/SyncFailureTests.swift` aDisabledGmailAPIReadsAsTheProjectsSetupStep |
| InboxTests | `testAFailedFirstSyncShowsTheErrorAndRetry` | 0.3 | a failed first sync shows the error state and Retry | none | **delete** | Proved by `Mail/MailModelTests.swift` aFailedFirstSyncShowsTheError |
| InboxTests | `testALinkInAPlainTextMailOpensTheBrowser` | 2.6 | a web address in plain text mail is a link, and a tap opens Safari | none | **delete** | Proved by `Mail/MessageTextTests.swift` webAddressesInPlainTextAreLinks. Close: handing the link to Safari is the system's own `openURL`, not one of the four needs |
| InboxTests | `testALongPlainTextMailHasItsLinks` | 1.3 | a long plain text mail, linked off the main thread, still gets its links | none | **convert** | In `ios/PillarTests/Mail/MessageTextTests.swift`. Render `PlainMailText` with odd mail 21 and wait for the link |
| InboxTests | `testASecondSwipeCanStayHeldWhileTheFirstRowIsRemoved` | 11.4 | a second finger held on a row while the first row's swipe removes it, then two rapid swipes, each remove the right row | gesture | **keep** |  |
| InboxTests | `testASyncFailureDuringATapStillOpensTheTouchedThread` | 7.0 | a sync error banner that lands during a held touch waits for finger-up, and the touched thread opens | gesture | **keep** |  |
| InboxTests | `testASyncedInlineImageShowsOffline` | 9.2 | the sync fetches the newsletter's inline logo unopened, and the thread shows it offline | none | **convert** | In `ios/PillarTests/Mail/MailWebViewTests.swift`. The fetch is `PillarSyncTests/InlineImageFetchTests.swift` FR27_syncPutsInboxInlineImagesInTheCacheWithNoMessageOpened; showing it from the cache offline isn't |
| InboxTests | `testATapDuringASyncOpensTheTappedThread` | 2.3 | a row tapped while a sync is about to put a thread above it opens the tapped thread | gesture | **keep** | Close: the row's touch-down freezes the list (`RowTouchView`); `RootViewTests` checks only the hit-test |
| InboxTests | `testAnAttachmentListsAndOpensInQuickLook` | 6.0 | the receipt lists its attachments with name and size, and a tap opens Quick Look titled and showing the image | sheet | **keep** | Close: the list and fetch are `AttachmentListTests`; Quick Look is the system's previewer, and what it shows only XCUITest sees |
| InboxTests | `testAnEmptyInboxSaysSo` | 0.3 | an empty mailbox shows the empty state | none | **delete** | Proved by `Mail/MailModelTests.swift` anEmptyStoreShowsTheFirstSyncThenTheEmptyInbox |
| InboxTests | `testAnHTMLMailRendersInAWebView` | 10.5 | a newsletter renders in a web view, whole, without running its script, each of three opens | none | **convert** | In `ios/PillarTests/Mail/MailWebViewTests.swift`. Script and height are proved (scriptsInMailNeverRun, theWebViewIsAsTallAsTheMail); rendering again on each reopen isn't |
| InboxTests | `testAnimatedSwipesCloseTheGapInBothDirections` | 11.6 | with animations on, a swiped row goes and the next row closes the gap | gesture | **keep** |  |
| InboxTests | `testArchiveFromThreadDetail` | 6.0 | Archive in a thread closes it and removes its row | none | **convert** | In `ios/PillarTests/Mail/ThreadViewTests.swift` (new). The archive itself is `PillarSyncTests/SyncEngineTests.swift` archivesLocallyAndDeliversBothWhileHistoryIsHeld; the button's wiring isn't |
| InboxTests | `testBulkArchiveKeepsSelectedIDsThroughReordering` | 10.1 | in selection, a held touch during a reorder, ignored swipes and Archive remove exactly the selected threads | gesture | **keep** |  |
| InboxTests | `testBulkLabelAppliesToBothConversationsAndSingleRemovalStaysLocal` | 13.4 | a bulk label lands on two threads, removing it from one leaves the other, and it is there after an offline relaunch | none | **convert** | In `ios/PillarTests/Mail/MailModelTests.swift`. Close: the relaunch only reopens the store, which a second `MailModel` on it does |
| InboxTests | `testBulkTrashRemovesTwoCachedThreadsWhileOffline` | 2.9 | bulk trash removes two cached threads offline | none | **convert** | In `ios/PillarTests/Mail/MailModelTests.swift`. The engine is `SyncEngineTests` bulk tests; the inbox model's offline bulk trash isn't |
| InboxTests | `testDiagonalSwipesInEitherDirection` | 17.6 | diagonal drags in four directions claim the list's pan and remove their rows | gesture | **keep** |  |
| InboxTests | `testDraggingARowDoesNotOpenItOrKeepTheInboxFrozen` | 7.1 | a cancelled drag on a row opens nothing, releases the held sync, and the next tap opens its own thread | gesture | **keep** |  |
| InboxTests | `testFirstCachedInputDuringHeldColdLaunchSync` | 18.5 (*n = 3*) | after a cold launch with the sync held, a first tap or swipe acts on the touched thread | gesture, relaunch | **keep** |  |
| InboxTests | `testFirstCachedInputDuringHeldForegroundSync` | 12.7 (*n = 3*) | after returning to the foreground with the sync held, a first tap or swipe acts on the touched thread | gesture | **keep** |  |
| InboxTests | `testHorizontalSwipePausesVerticalPanUntilRelease` | 11.2 | a horizontal swipe with vertical drift keeps the list still, and a later vertical drag scrolls | gesture | **keep** |  |
| InboxTests | `testInboxSwipesRequestLightImpactInBothDirections` | 15.8 | committed swipes request a light haptic; short swipes and swipes in selection request none | gesture | **keep** |  |
| InboxTests | `testMissingGmailAccessAsksGoogleAgainThenSyncs` | 5.0 | a session without the Gmail scope says access is needed; its button asks again and the inbox fills | none | **delete** | Proved by `Mail/SyncFailureTests.swift` aMissingScopeFromGmailOffersToAskGoogleAgain; `Mail/SyncFailureTests.swift` aGrantFromTheSheetKeepsTheButtonAndARefusedRequestRunsNoSync. Google's sheet is the fake's |
| InboxTests | `testOpeningAScrolledRowKeepsTheInboxAnchor` | 9.6 | after scrolling, opening a row and coming back restores the list's exact position | gesture | **keep** | Close: the scroll is a real drag, and the position kept across the navigation pop is UIKit's |
| InboxTests | `testParkedArchiveCanBeRetriedFromTheInbox` | 2.0 | a refused archive is parked with a banner, and Retry delivers it | none | **convert** | In `ios/PillarTests/Mail/MailModelTests.swift`. The engine side is `SyncEngineTests` batchRefusalIsolatesGoneAndParkedRowsWithoutHoldingBackOtherMail; the banner and Retry aren't |
| InboxTests | `testPartialSwipesInBothDirectionsLeaveTheCachedInboxIntact` | 5.0 | short swipes either way at either speed remove nothing and change nothing stored | gesture | **keep** |  |
| InboxTests | `testPullToRefreshSyncs` | 2.5 | pulling the list down starts a sync that lands a new thread | gesture | **keep** | Close: `RootViewTests` calls pullToRefresh() directly; the pull itself is the gesture |
| InboxTests | `testReturningToTheForegroundSyncs` | 1.9 | coming back from the background starts a sync | none | **convert** | In `ios/PillarTests/Mail/MailModelTests.swift`. Background and foreground aren't termination; a hosted test can send the scene phase change |
| InboxTests | `testSignInSyncsAndOpensAFixtureThread` | 5.1 | sign in, sync, see the fixture thread, open it and read its plain and HTML bodies | none | **convert** | In `ios/PillarTests/RootViewTests.swift`. Close: the goal's Done-when journey; every step is the app's own views on fakes, which a hosted journey over `RootView` drives |
| InboxTests | `testSuccessiveSwipesTargetTheVisibleRowsAfterScrolling` | 9.1 | after scrolling, successive swipes remove the rows under the finger | gesture | **keep** |  |
| InboxTests | `testSuccessiveSwipesUpdateTheInboxWithGmailStillHeld` | 9.1 | slow and fast swipes past and under the thresholds remove the right rows before Gmail answers | gesture | **keep** |  |
| InboxTests | `testSuccessiveTapsKeepTheirThreadIdentityDuringReordering` | 10.2 | a held touch during an insert and reorder opens the touched thread, and later taps open their own | gesture | **keep** |  |
| InboxTests | `testSwipeKeepsItsThreadWhenHistoryInsertsAndReordersRows` | 7.4 | a swipe held while history reorders the rows trashes the thread it started on | gesture | **keep** |  |
| InboxTests | `testTheFirstSyncShowsProgressThenTheInbox` | 0.5 | a held first sync shows its progress state, then the inbox | none | **delete** | Proved by `Mail/MailModelTests.swift` anEmptyStoreShowsTheFirstSyncThenTheEmptyInbox; `Mail/MailModelTests.swift` syncedThreadsAppearThroughTheObservation |
| InboxTests | `testTrashFromThreadDetail` | 2.0 | Trash from a thread's menu closes it and removes its row | none | **convert** | In `ios/PillarTests/Mail/ThreadViewTests.swift` (new). The trash itself is `SyncEngineTests` trashTargetsOnlyTheOriginalMessages; the menu's wiring isn't |
| InboxTests | `testTrashSwipePreservesTheReplyThatArrivesWhileTheRowIsHeld` | 7.5 | a trash swipe held while a reply arrives keeps the thread and the reply | gesture | **keep** |  |
| RecipientSuggestionTests | `testAPastedListDropsADuplicateKeepsAMalformedEntryAndSurvivesReopen` | 23.4 | a pasted list makes chips in order, refuses a repeat with a notice, keeps a malformed entry with Send off, and reopens the same | none | **delete** | Proved by `Compose/ComposeModelTests.swift` aPastedListBecomesChipsInOrderWithItsNamesAndKeepsAMalformedEntryWithSendOff; `Compose/ComposeModelTests.swift` noAddressIsInTheMailTwice; `Compose/ComposeModelTests.swift` aDraftWithADuplicateOpensAsItIsWithNoMessage. The paste goes through an app hook, not the system's edit menu |
| RecipientSuggestionTests | `testContactsDeniedKeepsStoredMailsPeople` | 8.9 | denying at the fake prompt removes the row and keeps stored mail's people, with no alert | none | **delete** | Proved by `Compose/ContactsSuggestionTests.swift` deniedAtThePromptRemovesOnlyTheRow. The prompt is the fake's |
| RecipientSuggestionTests | `testNextFromEachFieldWithTheListShowingMovesOn` | 13.5 | Next from To, Cc and Bcc with the list up moves on and keeps the entry as a chip, twice | keyboard | **keep** | Close: it presses the keyboard's Next in each field's own text view with the list in the subject's place, and Next from Bcc must bring the subject back and focus it (PILLAR-208); the hosted tests call the model or bare `UITextView`s with no list up. Kept for the same key as testNextMovesThroughTheVisibleFieldsAndKeepsWhatWasTyped |
| RecipientSuggestionTests | `testSuggestFromContactsAsksAndAddsContacts` | 10.1 | the list ends with Suggest from Contacts; a tap asks, and contacts follow stored mail's people, each address once | none | **delete** | Proved by `Compose/ContactsSuggestionTests.swift` aTapAsksAndAllowedAddsContacts; `Compose/ContactsSuggestionTests.swift` storedMailKeepsItsRankAndContactsFollowByName; `Compose/ContactsSuggestionTests.swift` aContactIsPickedLikeAnyone. The prompt is the fake's |
| RecipientSuggestionTests | `testTwoMayaChensShowOfflineAndTheFirstCanBeEditedWithoutLosingTheBody` | 19.9 | offline, "may" lists three people under To in place of the subject; picks, backspace, chip edit; the message is unchanged | none | **convert** | In `ios/PillarTests/Compose/ComposeViewTests.swift` (new, renders `ComposeView` with `render(_:)`). Close: picks, backspace and edits are `RecipientChipTests` and `RecipientSuggestionModelTests`; the list's place under To isn't |
| ReplyTests | `testAReplyWithADraftKeptOffersTheDraftFirst` | 20.6 | Reply with a draft kept offers it first; Discard opens the reply, Continue the kept mail | none | **convert** | In `ios/PillarTests/RootViewTests.swift`. Close: the `ComposeModelTests` draft-offer tests start from a `DraftOffer` built by hand; the choice to offer it is `RootView.startReply`'s, which no hosted test calls. A hosted test renders `RootView` with a kept draft and replies; the dialog is the app's own |
| ReplyTests | `testFR24AForwardCarriesTheOriginalsAttachmentsByteForByte` | 8.7 | a forward of the receipt carries its two attachments to Gmail byte for byte | none | **delete** | Proved by `Compose/ComposeSendTests.swift` fr24AForwardCarriesTheOriginalsAttachmentsByteForByte |
| ReplyTests | `testFR24AForwardGoesToANewAddressAsANewThread` | 9.4 | a forward opens with the original under its headers and reaches Gmail as a new thread | none | **delete** | Proved by `Compose/ComposeSendTests.swift` fr24AForwardReachesTheFakeGmailAsANewThread; `Compose/ReplyRulesTests.swift` aForwardHoldsTheOriginalUnderItsHeaders |
| ReplyTests | `testFR24AReplyToTheAliasGoesFromTheAliasIntoItsThread` | 12.3 | a reply to the alias opens from it with the cursor above the quote, reaches Gmail threaded, and joins its thread | none | **delete** | Proved by `Compose/ComposeSendTests.swift` fr24AReplyReachesTheFakeGmailFromTheAliasInItsThread; `Compose/ComposeModelTests.swift` fr22AReplyOpensFromTheAliasWithTheCursorInItsBody; `Mail/MailModelTests.swift` aReplyAppearsInsideItsThread. Close: typing above the quote with the real keyboard stays proved by the kept testFocusAReplyWrittenAboveItsQuoteKeepsTheTypedLineAboveTheKeyboard |
| ReportTests | `testAReportFromSettingsReachesTheService` | 11.2 | Settings opens Bugger with photos and dictation, its screenshot has no black bar, and Submit reaches the stub service | none | **convert** | In `ios/PillarTests/Reporting/BugReportingTests.swift`. Close: Bugger's screen is a dependency's, not the system's; the post is `BugReportingTests` aReportIsOnePostWithTheClientHeader and the masks `MailScreenshotTests`; the keyboard and swipe only reach Submit |
| SearchTests | `testAllMailFindsAndOpensArchivedMailOnlyGmailHolds` | 5.5 | with All Mail on, Gmail's search finds and opens an archived thread the store lacks, which never enters the inbox | none | **delete** | Proved by `Mail/SearchModelTests.swift` allMailShowsStoredResultsFirstAndMergesGmailsIn; `Mail/ThreadFetchTests.swift` aThreadTheStoreDoesntHoldIsFetchedAndShown; `PillarSyncTests/GmailSearchTests.swift` fetchStoresAnArchivedThreadWholeOutOfTheInbox. Typing only fills the search field |
| SearchTests | `testAllMailOfflineKeepsStoredResults` | 3.3 | offline, All Mail keeps the stored results, says they are this iPhone's only, and shows no error | none | **delete** | Proved by `Mail/SearchModelTests.swift` whenGmailFailsTheStoredResultsStay |
| SearchTests | `testArchivingFromInboxSearchRefreshesItsResults` | 3.5 | archiving a search result's thread refreshes the inbox search to no results, keeping the text | none | **convert** | In `ios/PillarTests/Mail/SearchModelTests.swift` |
| SearchTests | `testClearingTheSearchShowsTheInbox` | 2.6 | clearing the search text shows the inbox again | none | **delete** | Proved by `Mail/SearchModelTests.swift` typingShowsMatchingThreadsNewestFirstAndClearingShowsTheInbox |
| SearchTests | `testGmailSnoozedLabelIsReadOnlyInThreadLabels` | 7.2 | a snoozed thread's labels menu shows Gmail's Snoozed label disabled | none | **convert** | In `ios/PillarTests/Mail/ThreadViewTests.swift` (new). The menu's items are the app's own |
| SearchTests | `testReportsRedactFocusedSearchAndItsResult` | 9.3 | with the search field focused and the keyboard up, Bugger's screenshot blacks out the field and the result | keyboard | **keep** | Close: `MailScreenshotTests` theSearchMaskFollowsTheSessionAndCoveringSheet proves the mask, not over the system's search field at its on-screen place |
| SearchTests | `testReportsRedactFocusedSearchWhenNothingMatches` | 8.2 | the same with no results: the focused field is blacked out | keyboard | **keep** | The previous test with another query; the two could share one launch |
| SearchTests | `testRightSwipeArchivesAndLeftSwipeMovesToTrash` | 10.8 | after a right and left swipe, the archived thread is found only in All Mail and the trashed one nowhere | none | **delete** | Proved by `Mail/SearchModelTests.swift` theStoredSearchFindsArchivedMailOnlyInAllMail; `PillarSyncTests/GmailSearchTests.swift` searchMasksQueuedAndDeliveredTrashTargetsButShowsARemoteReply. Close: the swipes only get there, and InboxTests' kept swipe tests prove them; what it asserts is the search |
| SearchTests | `testSearchFindsCachedMailOffline` | 3.1 | offline, a search finds a cached thread, which opens | none | **delete** | Proved by `PillarStoreTests/SearchTests.swift` findsMailBySubjectSenderRecipientsAndBody; `Mail/MailModelTests.swift` cachedThreadsOpenAndReadWithTheNetworkDown |
| SearchTests | `testSearchFindsInboxMailAndAllMailAddsArchivedMail` | 10.1 | search finds inbox mail, back returns to the results, All Mail adds archived mail, and is off again next session | none | **delete** | Proved by `Mail/SearchModelTests.swift` typingShowsMatchingThreadsNewestFirstAndClearingShowsTheInbox; `Mail/SearchModelTests.swift` theAllMailSwitchWidensTheSearch; `Mail/SearchModelTests.swift` theAllMailSwitchIsOffAtEveryNewSession. Close: back returning to the same results is the navigation stack's, not tested elsewhere |
| SearchTests | `testSnoozeLeavesInboxSearchAndCanBeCancelledFromAllMail` | 9.0 | snoozing a result removes it from inbox search; All Mail finds it and cancelling the snooze brings it back | none | **convert** | In `ios/PillarTests/Mail/SearchModelTests.swift` |
| SignInTests | `testFailedSignInShowsTheError` | 0.6 | a failed sign-in shows the error and leaves the button on | none | **delete** | Proved by `Auth/AuthModelTests.swift` otherSignInFailureShowsAnError |
| SignInTests | `testLinkWithAnotherAccountIsRefused` | 1.2 | linking with another account is refused, naming it, and Link stays | none | **delete** | Proved by `Auth/AuthModelTests.swift` linkWithADifferentAccountIsRefusedAndLeavesTheSessionAlone |
| SignInTests | `testNotConfiguredSaysSo` | 0.3 | an unconfigured build says so and disables sign-in | none | **delete** | Proved by `Auth/AuthModelTests.swift` notConfiguredSaysSoAndIgnoresSignIn |
| SignInTests | `testNotLinkedSurvivesARelaunchAndCanBeLinked` | 1.3 | a restored session whose code expired reads not linked, expired, and Link links it | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). The state is `AuthModelTests` relaunchAfterTheCodeExpiredStillShowsNotLinkedAndOffersLink; Settings' Link button, shown only when not linked, has no hosted test. Despite its name it switches scenario, not relaunches |
| SignInTests | `testOfflineLaunchWithAKeptSessionOpensOnTheRootView` | 0.3 | offline with a kept session opens on the inbox | none | **delete** | Proved by `Auth/AuthModelTests.swift` offlineLaunchStaysSignedInThenRecovers |
| SignInTests | `testRefusedHandOffCanBeLinkedAgain` | 1.8 | a refused hand-off reads not linked, and Link links it | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). The state and the link are `AuthModelTests` refusedCodeIsForgottenAndTheServiceIsNotLinked and linkServiceGetsAFreshCodeInteractively; a tap on Settings' Link button isn't |
| SignInTests | `testRestoredSessionOpensOnTheRootView` | 1.0 | a restored session opens on the inbox and Settings reads linked | none | **delete** | Proved by `Auth/AuthModelTests.swift` restoredSessionIsSignedIn; `Auth/AuthModelTests.swift` relaunchAfterLinkingStillShowsLinked |
| SignInTests | `testSignInReachesTheSignedInRootView` | 1.7 | sign-in reaches the inbox, Settings reads linked, and sign-out shows sign-in | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). Sign-in and sign-out are `AuthModelTests` signInPostsTheServerCodeAndForgetsIt and signOutForgetsEverythingAndCallsTheHook; Settings' Sign out button, which signs out and closes Settings, has no hosted test |
| SignInTests | `testUnreachableServiceStillSignsIn` | 1.1 | with the service unreachable, sign-in still reaches the inbox and Settings says it keeps trying | none | **convert** | In `ios/PillarTests/Settings/SettingsViewTests.swift` (new). The sign-in is `AuthModelTests` unreachableServiceStillSignsInAndOwesTheCodeUntilItsDeadline; `RootViewTests` settingsDescribesEveryHandOffState doesn't assert the "keeps trying" wording |
| SnoozedTests | `testCustomReturnDateRetainsTheSelectedMinuteWhenReopened` | 6.9 | a day picked in the date picker's calendar is saved, and reopening shows the same minute | sheet | **keep** | Close: the compact date picker's calendar is a popover the system presents |
| SnoozedTests | `testDelayedGmailReplyKeepsLatestLocalScheduleThenCancellation` | 9.4 | with Gmail's answers held, a snooze, reschedule and cancel end with the last local intent once Gmail answers | none | **convert** | In `ios/PillarSyncTests/SnoozeTests.swift` |
| SnoozedTests | `testOfflineSchedulesAreSortedRescheduledAndRestored` | 13.1 | offline, snoozed threads sort by return time then ID, reschedule and cancel back to the inbox | none | **convert** | In `ios/PillarSyncTests/SnoozeTests.swift`. Offline intent is offlineIntentSurvivesReopeningTheStoreAndIgnoresStaleGmailData; the list's order isn't |
| SnoozedTests | `testSnoozePickerReportShowsPickerWhileThreadIsCovered` | 8.4 | a report taken with the snooze picker up isn't blacked out | none | **convert** | In `ios/PillarTests/Reporting/MailScreenshotTests.swift` |
| SnoozedTests | `testSnoozedReportRedactsRows` | 11.5 | a report of the Snoozed list blacks out its rows | none | **convert** | In `ios/PillarTests/Reporting/MailScreenshotTests.swift` |

## Checking the table against the tests

This lists the test functions in `ios/PillarUITests`, by class, and compares them with the table's rows; it prints nothing when they match:

```sh
diff <(grep -oE 'func test[A-Za-z0-9_]+' ios/PillarUITests/*.swift | sed -E 's#^ios/PillarUITests/([A-Za-z]+)\.swift:func #\1 #' | sort) \
  <(grep -oE '^\| [A-Za-z]+Tests \| .test[A-Za-z0-9_]+' docs/ui-tests-audit.md | sed -E 's/^\| ([A-Za-z]+) \| .(test[A-Za-z0-9_]+)$/\1 \2/' | sort)
```
