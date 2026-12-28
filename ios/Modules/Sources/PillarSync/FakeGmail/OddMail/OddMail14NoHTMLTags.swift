#if DEBUG
extension OddMail {
    static let noHTMLTags = #"""
{
  "id": "m-odd-14",
  "threadId": "t-odd-14",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Minutes, short version",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796133600000",
  "payload": {
    "partId": "",
    "mimeType": "text/html",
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
        "value": "Odd mail: HTML with no html or body tag"
      },
      {
        "name": "Date",
        "value": "14 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-14@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "text/html; charset=UTF-8"
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "quoted-printable"
      }
    ],
    "body": {
      "size": 104,
      "data": "TWludXRlcywgc2hvcnQgdmVyc2lvbjo8YnI-PHVsPjxsaT5CdWxicyBvbiBUdWVzZGF5PC9saT48bGk-TmV3IGhvc2U8L2xpPjwvdWw-PGRpdj5UaGF0JiMzOTtzIGFsbC48L2Rpdj4"
    }
  }
}

"""#
}
#endif
