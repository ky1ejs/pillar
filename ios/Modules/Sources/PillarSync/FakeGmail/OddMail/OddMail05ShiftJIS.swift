#if DEBUG
extension OddMail {
    static let shiftJIS = #"""
{
  "id": "m-odd-05",
  "threadId": "t-odd-05",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "会議は金曜日の午後三時です。",
  "sizeEstimate": 300,
  "historyId": "2000",
  "internalDate": "1796101200000",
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
        "value": "Odd mail: HTML in Shift_JIS"
      },
      {
        "name": "Date",
        "value": "05 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-05@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "text/html; charset=Shift_JIS"
      },
      {
        "name": "Content-Transfer-Encoding",
        "value": "quoted-printable"
      }
    ],
    "body": {
      "size": 35,
      "data": "PHA-ie-LY4LNi-CXapP6gsyM34zjjk-OnoLFgreBQjwvcD4"
    }
  }
}

"""#
}
#endif
