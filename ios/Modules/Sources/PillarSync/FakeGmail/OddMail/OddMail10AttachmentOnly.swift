#if DEBUG
extension OddMail {
    static let attachmentOnly = #"""
{
  "id": "m-odd-10",
  "threadId": "t-odd-10",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "",
  "sizeEstimate": 6000,
  "historyId": "2000",
  "internalDate": "1796119200000",
  "payload": {
    "partId": "",
    "mimeType": "application/pdf",
    "filename": "statement.pdf",
    "headers": [
      {
        "name": "From",
        "value": "Billing <billing@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: the body is only an attachment"
      },
      {
        "name": "Date",
        "value": "10 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-10@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "application/pdf; name=\"statement.pdf\""
      },
      {
        "name": "Content-Disposition",
        "value": "attachment; filename=\"statement.pdf\""
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "base64"
      }
    ],
    "body": {
      "size": 4096,
      "attachmentId": "att-odd-10-statement"
    }
  }
}

"""#
}
#endif
