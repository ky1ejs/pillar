#if DEBUG
extension OddMail {
    static let nestedMultipart = #"""
{
  "id": "m-odd-03",
  "threadId": "t-odd-03",
  "labelIds": [
    "INBOX"
  ],
  "snippet": "Your order has shipped.",
  "sizeEstimate": 6000,
  "historyId": "2000",
  "internalDate": "1796094000000",
  "payload": {
    "partId": "",
    "mimeType": "multipart/mixed",
    "filename": "",
    "headers": [
      {
        "name": "From",
        "value": "Corner Shop <orders@example.com>"
      },
      {
        "name": "To",
        "value": "Sam Tester <sam@example.com>"
      },
      {
        "name": "Subject",
        "value": "Odd mail: alternative in related in mixed"
      },
      {
        "name": "Date",
        "value": "03 Dec 2026 09:00:00 +0000"
      },
      {
        "name": "Message-ID",
        "value": "<m-odd-03@mail.example.com>"
      },
      {
        "name": "MIME-Version",
        "value": "1.0"
      },
      {
        "name": "Content-Type",
        "value": "multipart/mixed; boundary=\"mix-03\""
      }
    ],
    "body": {
      "size": 0
    },
    "parts": [
      {
        "partId": "0",
        "mimeType": "multipart/related",
        "filename": "",
        "headers": [
          {
            "name": "Content-Type",
            "value": "multipart/related; boundary=\"rel-03\""
          }
        ],
        "body": {
          "size": 0
        },
        "parts": [
          {
            "partId": "0.0",
            "mimeType": "multipart/alternative",
            "filename": "",
            "headers": [
              {
                "name": "Content-Type",
                "value": "multipart/alternative; boundary=\"alt-03\""
              }
            ],
            "body": {
              "size": 0
            },
            "parts": [
              {
                "partId": "0.0.0",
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
                  "size": 53,
                  "data": "WW91ciBvcmRlciBoYXMgc2hpcHBlZC4KClRyYWNraW5nOiBFWC0xMjM0IChtYWRlIHVwKS4"
                }
              },
              {
                "partId": "0.0.1",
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
                  "size": 153,
                  "data": "PHA-PGltZyBzcmM9ImNpZDpiYWRnZS5vcmRlckBleGFtcGxlLmNvbSIgd2lkdGg9IjE2MCIgaGVpZ2h0PSI0OCIgYWx0PSJTaG9wIj48L3A-PHA-WW91ciBvcmRlciBoYXMgPGI-c2hpcHBlZDwvYj4uPC9wPjxwPlRyYWNraW5nOiBFWC0xMjM0IChtYWRlIHVwKS48L3A-"
                }
              }
            ]
          },
          {
            "partId": "0.1",
            "mimeType": "image/png",
            "filename": "badge.png",
            "headers": [
              {
                "name": "Content-Type",
                "value": "image/png; name=\"badge.png\""
              },
              {
                "name": "Content-Disposition",
                "value": "inline; filename=\"badge.png\""
              },
              {
                "name": "Content-Transfer-Encoding",
                "value": "base64"
              },
              {
                "name": "Content-ID",
                "value": "<badge.order@example.com>"
              }
            ],
            "body": {
              "size": 201,
              "attachmentId": "att-odd-03-badge"
            }
          }
        ]
      },
      {
        "partId": "1",
        "mimeType": "application/pdf",
        "filename": "invoice.pdf",
        "headers": [
          {
            "name": "Content-Type",
            "value": "application/pdf; name=\"invoice.pdf\""
          },
          {
            "name": "Content-Disposition",
            "value": "attachment; filename=\"invoice.pdf\""
          },
          {
            "name": "Content-Transfer-Encoding",
            "value": "base64"
          }
        ],
        "body": {
          "size": 2048,
          "attachmentId": "att-odd-03-invoice"
        }
      }
    ]
  }
}

"""#
}
#endif
