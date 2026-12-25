# 0096. Bug reports can carry photos from the library and dictated text

- **Date:** 2026-12-25
- **Source:** Kyle, 2026-12-25: "I want it on, and the voice feature too"; Bugger's source at tag `v2.1.0`
- **Supersedes:** [0091](0091-dependency-bugger-2-1-0.md)'s rule that the photo picker stays off. The rest of 0091 stands: Bugger 2.1.0 is the approved version, and reports carry no app logs.

**Context.** The app kept Bugger's photo picker and its dictation off. Kyle looked for the picker in a build with Bugger 2.1.0 and didn't find it. He was told what turning it on costs: Pillar blacks out mail in its own captures, but not in a picture someone picks, and that picture reaches Orca as it is.

**Choice.** `PillarApp` passes Bugger `allowsPhotoLibrary: true` and its `OnDeviceSpeechTranscriptionEngine`.

- **Photos:** the report form has an "Add" tile that opens the system photo picker. The picker runs outside the app, so iOS asks for no permission and the app sees only what the person picks. Bugger removes the location and other metadata from every picture it can decode.
- **Dictation:** the form has a microphone button. The first use asks for speech recognition, then the microphone. Bugger requires on-device recognition, and shows a message where the phone can't do it. On iOS 26 and later with Apple Intelligence, it also rewrites the words, on the device, into a short "What happened / Expected" text. The person can edit the text before sending. The audio is never sent.

**Reason.** Kyle's words above. The person picks each picture and sees it in the form before sending.

**What it costs.**

- A picked picture that shows mail reaches Orca's storage (0041) with nothing blacked out. `redactedMail()` (0047) covers only the app's own capture.
- Bugger's picker has no limit. The service keeps the first 5 pictures, the app's own screenshot among them, and the Orca task says how many were left out. The phone shows the report as sent and doesn't mention them. A report over the service's 64 MiB is refused, and the form says "Submit failed".
- In Bugger 2.1.0, Submit doesn't wait for a picture that is still loading or a dictation still running, so the report goes without it. A picture that can't be read is skipped. Neither shows a message, and the Orca task can't count what the service never got. The fix belongs in Bugger.

**Alternative.** Leave the picker off and rely on the app's own screenshot. It can't show a problem outside the app, or one that has passed.

**Reopen if.** (proposed) Mail turns up in Orca through picked pictures, Bugger gets a limit on pictures, or a Bugger update stops requiring on-device recognition.
