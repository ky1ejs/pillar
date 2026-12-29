#if DEBUG
extension OddMail {
    static let emptyHTMLPart = #"""
{
  "id": "m-odd-09",
  "threadId": "t-odd-09",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "The HTML part of this mail is empty",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796115600000",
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
        "value": "Odd mail: empty HTML part, full plain part"
      },
      {
        "name": "Date",
        "value": "09 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-09@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/alternative; boundary=\"alt-09\""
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
          "size": 67,
          "data": "VGhlIEhUTUwgcGFydCBvZiB0aGlzIG1haWwgaXMgZW1wdHk7IHRoaXMgcGxhaW4gcGFydCBoYXMgdGhlIHdvcmRzLg"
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
          "size": 30,
          "data": "PGh0bWw-PGJvZHk-DQo8L2JvZHk-PC9odG1sPg0K"
        }
      }
    ]
  }
}

"""#
}
#endif
