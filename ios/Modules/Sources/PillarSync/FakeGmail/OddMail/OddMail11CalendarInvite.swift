#if DEBUG
extension OddMail {
    static let calendarInvite = #"""
{
  "id": "m-odd-11",
  "threadId": "t-odd-11",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Garden club planning",
  "sizeEstimate": 3000,
  "historyId": "2000",
  "internalDate": "1796122800000",
  "payload": {
    "partId": "",
    "mimeType": "multipart/mixed",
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
        "value": "Odd mail: calendar invite (text/calendar)"
      },
      {
        "name": "Date",
        "value": "11 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-11@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/mixed; boundary=\"mix-11\""
      }
    ],
    "body": {
      "size": 0
    },
    "parts": [
      {
        "partId": "0",
        "mimeType": "multipart/alternative",
        "filename": "",
        "headers": [
          {
            "name": "Content-Type",
            "value": "multipart/alternative; boundary=\"alt-11\""
          }
        ],
        "body": {
          "size": 0
        },
        "parts": [
          {
            "partId": "0.0",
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
              "size": 81,
              "data": "R2FyZGVuIGNsdWIgcGxhbm5pbmcKRnJpZGF5IDE4IERlY2VtYmVyLCAxNTowMCB0byAxNjowMCBVVEMKT3JnYW5pemVyOiBDbGVvIE1hcnNo"
            }
          },
          {
            "partId": "0.1",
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
              "size": 107,
              "data": "PHA-PGI-R2FyZGVuIGNsdWIgcGxhbm5pbmc8L2I-PC9wPjxwPkZyaWRheSAxOCBEZWNlbWJlciwgMTU6MDAgdG8gMTY6MDAgVVRDPC9wPjxwPk9yZ2FuaXplcjogQ2xlbyBNYXJzaDwvcD4"
            }
          },
          {
            "partId": "0.2",
            "mimeType": "text/calendar",
            "filename": "",
            "headers": [
              {
                "name": "Content-Type",
                "value": "text/calendar; charset=UTF-8; method=REQUEST"
              },
              {
                "name": "Content-Transfer-Encoding",
                "value": "quoted-printable"
              }
            ],
            "body": {
              "size": 301,
              "data": "QkVHSU46VkNBTEVOREFSDQpWRVJTSU9OOjIuMA0KUFJPRElEOi0vL0V4YW1wbGUvL01hZGUgdXAvL0VODQpNRVRIT0Q6UkVRVUVTVA0KQkVHSU46VkVWRU5UDQpVSUQ6b2RkLTExQGV4YW1wbGUuY29tDQpEVFNUQVJUOjIwMjYxMjE4VDE1MDAwMFoNCkRURU5EOjIwMjYxMjE4VDE2MDAwMFoNClNVTU1BUlk6R2FyZGVuIGNsdWIgcGxhbm5pbmcNCk9SR0FOSVpFUjptYWlsdG86Y2xlb0BleGFtcGxlLmNvbQ0KQVRURU5ERUU7UlNWUD1UUlVFOm1haWx0bzpzYW1AZXhhbXBsZS5jb20NCkVORDpWRVZFTlQNCkVORDpWQ0FMRU5EQVINCg"
            }
          }
        ]
      },
      {
        "partId": "1",
        "mimeType": "application/ics",
        "filename": "invite.ics",
        "headers": [
          {
            "name": "Content-Type",
            "value": "application/ics; name=\"invite.ics\""
          },
          {
            "name": "Content-Disposition",
            "value": "attachment; filename=\"invite.ics\""
          },
          {
            "name": "Content-Transfer-Encoding",
            "value": "base64"
          }
        ],
        "body": {
          "size": 301,
          "attachmentId": "att-odd-11-invite"
        }
      }
    ]
  }
}

"""#
}
#endif
