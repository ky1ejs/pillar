#if DEBUG
extension OddMail {
    static let plainOnly = #"""
{
  "id": "m-odd-02",
  "threadId": "t-odd-02",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Hi Sam, The shed key is under the blue pot. Cleo",
  "sizeEstimate": 200,
  "historyId": "2000",
  "internalDate": "1796090400000",
  "payload": {
    "partId": "",
    "mimeType": "text/plain",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Cleo Marsh <cleo@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: plain text only"
      },
      {
        "name": "Date",
        "value": "02 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-02@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "text/plain; charset=UTF-8"
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "quoted-printable"
      }
    ],
    "body": {
      "size": 50,
      "data": "SGkgU2FtLAoKVGhlIHNoZWQga2V5IGlzIHVuZGVyIHRoZSBibHVlIHBvdC4KCkNsZW8"
    }
  }
}

"""#
}
#endif
