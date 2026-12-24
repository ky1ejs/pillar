# Gmail send size evidence (PILLAR-181)

Checked 24 December 2026 against Google's official [send reference](https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.messages/send), [sending guide](https://developers.google.com/workspace/gmail/api/guides/sending), [upload guide](https://developers.google.com/workspace/gmail/api/guides/uploads) and [v1 discovery document](https://gmail.googleapis.com/$discovery/rest?version=v1).

The standard send endpoint accepts a Message with base64url `raw`; the sending guide demonstrates that form. The discovery document records `mediaUpload.maxSize` as 36,700,160 bytes (35 MiB) and supports simple/multipart and resumable uploads. That is a media-upload limit, not evidence of a separate JSON request ceiling. Neither reference nor guide states a smaller JSON limit or requires migration at Pillar's current size.

Pillar retains its conservative 25 MiB cap on the complete MIME message (including attachment encoding), posts JSON raw, and maps HTTP 413 to `tooLarge`. Base64url adds roughly a third to the JSON body's size: a message at that local cap is approximately 33.34 MiB in the request, plus JSON metadata. This calculation does not establish acceptance by Google's production service. Fake tests cover serialization, local oversize rejection and HTTP 413; fakes cannot prove an undocumented server limit.

No real mailbox or sign-in was used. Maximum-size production acceptance remains unverified. Without an official JSON ceiling or authorized real-account evidence, this sweep does not change transport, scopes or the local cap. If production evidence later requires uploads, preserve thread metadata and the sender's unknown-outcome handling when implementing that change.
