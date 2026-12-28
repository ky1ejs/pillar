#if DEBUG
extension OddMail {
    static let missingCharset = #"""
{
  "id": "m-odd-07",
  "threadId": "t-odd-07",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "来週の月曜日は休みです。",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796108400000",
  "payload": {
    "partId": "",
    "mimeType": "text/html",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Kenji Arai <kenji@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: no charset, Shift_JIS meta tag"
      },
      {
        "name": "Date",
        "value": "07 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-07@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "text/html"
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "quoted-printable"
      }
    ],
    "body": {
      "size": 141,
      "data": "PGh0bWw-PGhlYWQ-PG1ldGEgaHR0cC1lcXVpdj0iQ29udGVudC1UeXBlIiBjb250ZW50PSJ0ZXh0L2h0bWw7IGNoYXJzZXQ9U2hpZnRfSklTIj48L2hlYWQ-PGJvZHk-PHA-l4iPVILMjI6XapP6gs2LeILdgsWCt4FCPC9wPjwvYm9keT48L2h0bWw-"
    }
  }
}

"""#
}
#endif
