#if DEBUG
extension OddMail {
    static let emptyPlainPart = #"""
{
  "id": "m-odd-08",
  "threadId": "t-odd-08",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "The plain part of this mail is empty",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796112000000",
  "payload": {
    "partId": "",
    "mimeType": "multipart/alternative",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Dev Okafor <dev@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: empty plain part, full HTML part"
      },
      {
        "name": "Date",
        "value": "08 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-08@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/alternative; boundary=\"alt-08\""
      }
    ],
    "body": {
      "size": 0
    },
    "parts": [
      {
        "partId": "0",
        "mimeType": "text/plain",
        "filename": "",
        "headers": [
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
          "size": 0
        }
      },
      {
        "partId": "1",
        "mimeType": "text/html",
        "filename": "",
        "headers": [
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
          "size": 74,
          "data": "PHA-VGhlIHBsYWluIHBhcnQgb2YgdGhpcyBtYWlsIGlzIGVtcHR5OyB0aGlzIEhUTUwgcGFydCBoYXMgdGhlIHdvcmRzLjwvcD4"
        }
      }
    ]
  }
}

"""#
}
#endif
