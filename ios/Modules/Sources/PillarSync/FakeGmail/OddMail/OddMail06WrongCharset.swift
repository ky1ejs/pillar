#if DEBUG
extension OddMail {
    static let wrongCharset = #"""
{
  "id": "m-odd-06",
  "threadId": "t-odd-06",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Résumé attached — naïve façade",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796104800000",
  "payload": {
    "partId": "",
    "mimeType": "text/html",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Bruno Quill <bruno@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: says ISO-8859-1, is UTF-8"
      },
      {
        "name": "Date",
        "value": "06 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-06@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "text/html; charset=ISO-8859-1"
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "quoted-printable"
      }
    ],
    "body": {
      "size": 57,
      "data": "PHA-UsOpc3Vtw6kgYXR0YWNoZWQg4oCUIG5hw692ZSBmYcOnYWRlLCDinJMgY2hlY2tlZC48L3A-"
    }
  }
}

"""#
}
#endif
