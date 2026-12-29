#if DEBUG
extension OddMail {
    static let htmlOnly = #"""
{
  "id": "m-odd-01",
  "threadId": "t-odd-01",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "The street fair moves to Sunday. Same stalls, same times.",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796086800000",
  "payload": {
    "partId": "",
    "mimeType": "text/html",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Hollow Lane Gazette <news@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: HTML only, no multipart"
      },
      {
        "name": "Date",
        "value": "01 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-01@mail.example.com>"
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
      "size": 77,
      "data": "PHA-VGhlIDxiPnN0cmVldCBmYWlyPC9iPiBtb3ZlcyB0byBTdW5kYXkuPC9wPjxwPlNhbWUgc3RhbGxzLCBzYW1lIHRpbWVzLjwvcD4"
    }
  }
}

"""#
}
#endif
