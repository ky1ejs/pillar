#if DEBUG
extension OddMail {
    static let latin1 = #"""
{
  "id": "m-odd-04",
  "threadId": "t-odd-04",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Café crème at the Mühle",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796097600000",
  "payload": {
    "partId": "",
    "mimeType": "text/html",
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
        "value": "Odd mail: HTML in ISO-8859-1"
      },
      {
        "name": "Date",
        "value": "04 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-04@mail.example.com>"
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
      "size": 62,
      "data": "PHA-Q2Fm6SBjcuhtZSBhdCB0aGUgTfxobGUsIJFzaXggb5JjbG9ja5IgliBzZWUgeW91IHRoZXJlLjwvcD4"
    }
  }
}

"""#
}
#endif
