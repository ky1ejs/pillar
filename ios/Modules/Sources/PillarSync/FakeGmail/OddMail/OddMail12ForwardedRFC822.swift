#if DEBUG
extension OddMail {
    static let forwardedRFC822 = #"""
{
  "id": "m-odd-12",
  "threadId": "t-odd-12",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Forwarding this so you know.",
  "sizeEstimate": 2500,
  "historyId": "2000",
  "internalDate": "1796126400000",
  "payload": {
    "partId": "",
    "mimeType": "multipart/mixed",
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
        "value": "Odd mail: forwarded as message/rfc822"
      },
      {
        "name": "Date",
        "value": "12 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-12@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/mixed; boundary=\"mix-12\""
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
            "value": "multipart/alternative; boundary=\"alt-12\""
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
              "size": 34,
              "data": "Rm9yd2FyZGluZyB0aGlzIHNvIHlvdSBrbm93LiBCcnVubw"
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
              "size": 47,
              "data": "PHA-Rm9yd2FyZGluZyB0aGlzIHNvIHlvdSBrbm93LjwvcD48cD5CcnVubzwvcD4"
            }
          }
        ]
      },
      {
        "partId": "1",
        "mimeType": "message/rfc822",
        "filename": "",
        "headers": [
          {
            "name": "Content-Type",
            "value": "message/rfc822"
          },
          {
            "name": "Content-Disposition",
            "value": "attachment"
          }
        ],
        "body": {
          "size": 900,
          "attachmentId": "att-odd-12-forwarded"
        },
        "parts": [
          {
            "partId": "1.0",
            "mimeType": "multipart/alternative",
            "filename": "",
            "headers": [
              {
                "name": "From",
                "value": "Fern Holt <fern@example.com>"
              },
              {
                "name": "To",
                "value": "Bruno Quill <bruno@example.com>"
              },
              {
                "name": "Subject",
                "value": "Plumber on Thursday"
              },
              {
                "name": "Date",
                "value": "07 Dec 2026 08:00:00 +0000"
              },
              {
                "name": "Content-Type",
                "value": "multipart/alternative; boundary=\"alt-12-inner\""
              }
            ],
            "body": {
              "size": 0
            },
            "parts": [
              {
                "partId": "1.0.0",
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
                  "size": 52,
                  "data": "VGhlIHBsdW1iZXIgY29tZXMgb24gVGh1cnNkYXkgYmV0d2VlbiBuaW5lIGFuZCBub29uLg"
                }
              },
              {
                "partId": "1.0.1",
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
                  "size": 66,
                  "data": "PHA-VGhlIHBsdW1iZXIgY29tZXMgb24gPGI-VGh1cnNkYXk8L2I-IGJldHdlZW4gbmluZSBhbmQgbm9vbi48L3A-"
                }
              }
            ]
          }
        ]
      }
    ]
  }
}

"""#
}
#endif
