#if DEBUG
extension OddMail {
    static let inlineImageOnly = #"""
{
  "id": "m-odd-15",
  "threadId": "t-odd-15",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "",
  "sizeEstimate": 2000,
  "historyId": "2000",
  "internalDate": "1796137200000",
  "payload": {
    "partId": "",
    "mimeType": "multipart/related",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Ada Fernsby <ada@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: the body is only an inline image"
      },
      {
        "name": "Date",
        "value": "15 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-15@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/related; boundary=\"rel-15\""
      }
    ],
    "body": {
      "size": 0
    },
    "parts": [
      {
        "partId": "0",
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
          "size": 47,
          "data": "PGltZyBzcmM9ImNpZDpwaG90by5vZGQtMTVAZXhhbXBsZS5jb20iIGFsdD0iIj4"
        }
      },
      {
        "partId": "1",
        "mimeType": "image/png",
        "filename": "photo.png",
        "headers": [
          {
            "name": "Content-Type",
            "value": "image/png; name=\"photo.png\""
          },
          {
            "name": "Content-Disposition",
            "value": "inline; filename=\"photo.png\""
          },
          {
            "name": "Content-Transfer-Encoding",
            "value": "base64"
          },
          {
            "name": "Content-ID",
            "value": "<photo.odd-15@example.com>"
          }
        ],
        "body": {
          "size": 201,
          "attachmentId": "att-odd-15-photo"
        }
      }
    ]
  }
}

"""#
}
#endif
