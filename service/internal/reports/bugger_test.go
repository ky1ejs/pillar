package reports

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"log/slog"
	"mime/multipart"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ky1ejs/pillar/service/internal/store"
)

// This file builds requests byte for byte as Bugger 2.0.0 sends them:
// HTTPReportSubmitter.writeMultipartBody and JSONReportPacker.pack (Swift's
// JSONEncoder with .prettyPrinted, .sortedKeys and ISO 8601 dates), at
// ky1ejs/Bugger tag v2.0.0.

// buggerBoundary is shaped as HTTPReportSubmitter makes it: "Bugger-" and a
// UUID.
const buggerBoundary = "Bugger-0F6B1C2D-3E4F-4A5B-8C7D-9E0F1A2B3C4D"

const buggerID = "19DE9A9B-DB9A-4B3A-A716-AA58EB9649B9"

// attachment is one file as JSONReportPacker lists and sends it.
type attachment struct {
	id, filename, mimeType string
	data                   []byte
}

// buggerReportJSON is the report part as Swift's JSONEncoder writes it:
// sorted keys, two-space indents, " : " between key and value, and "/"
// escaped as "\/".
func buggerReportJSON(id, text string, atts []attachment) string {
	var list []string
	for _, a := range atts {
		list = append(list, fmt.Sprintf("    {\n      \"filename\" : %q,\n      \"id\" : %q,\n      \"mimeType\" : %q\n    }",
			a.filename, a.id, strings.ReplaceAll(a.mimeType, "/", `\/`)))
	}
	attachments := "[\n\n  ]"
	if len(list) > 0 {
		attachments = "[\n" + strings.Join(list, ",\n") + "\n  ]"
	}
	return fmt.Sprintf(`{
  "attachments" : %s,
  "categories" : [
    {
      "displayName" : "UI",
      "identifier" : "ui"
    }
  ],
  "createdAt" : "2026-12-12T09:30:00Z",
  "description" : %s,
  "deviceInfo" : {
    "appBuild" : "412",
    "appVersion" : "3.2",
    "identifierForVendor" : "7C1E5A3B-0000-4000-8000-000000000001",
    "localizedModel" : "iPhone",
    "model" : "iPhone",
    "systemName" : "iOS",
    "systemVersion" : "26.1"
  },
  "id" : %q,
  "reporter" : {
    "displayName" : "Pat Example",
    "id" : "pat",
    "reachoutIdentifier" : "pat@example.com"
  }
}`, attachments, swiftString(text), id)
}

// swiftString quotes s as JSONEncoder does, escaping "/".
func swiftString(s string) string {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	enc.Encode(s)
	return strings.ReplaceAll(strings.TrimSuffix(b.String(), "\n"), "/", `\/`)
}

// buggerBody is HTTPReportSubmitter.writeMultipartBody's output for this
// report JSON and these files.
func buggerBody(reportJSON string, atts []attachment) []byte {
	var b bytes.Buffer
	b.WriteString("--" + buggerBoundary + "\r\n")
	b.WriteString("Content-Disposition: form-data; name=\"report\"; filename=\"report.json\"\r\n")
	b.WriteString("Content-Type: application/json\r\n\r\n")
	b.WriteString(reportJSON)
	b.WriteString("\r\n")
	for _, a := range atts {
		b.WriteString("--" + buggerBoundary + "\r\n")
		quoted := strings.ReplaceAll(strings.ReplaceAll(a.filename, `\`, `\\`), `"`, `\"`)
		b.WriteString("Content-Disposition: form-data; name=\"attachment\"; filename=\"" + quoted + "\"\r\n")
		b.WriteString("Content-Type: " + a.mimeType + "\r\n\r\n")
		b.Write(a.data)
		b.WriteString("\r\n")
	}
	b.WriteString("--" + buggerBoundary + "--\r\n")
	return b.Bytes()
}

func buggerRequest(id, text string, atts []attachment) []byte {
	return buggerBody(buggerReportJSON(id, text, atts), atts)
}

func reader(body []byte) *multipart.Reader {
	return multipart.NewReader(bytes.NewReader(body), buggerBoundary)
}

// Fixture images, made here.

func pngBytes(t testing.TB) []byte {
	img := image.NewRGBA(image.Rect(0, 0, 4, 3))
	img.Set(1, 1, color.RGBA{200, 10, 10, 255})
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func jpegBytes(t testing.TB) []byte {
	var b bytes.Buffer
	if err := jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, 4, 3)), nil); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

// heicBytes is an ISO BMFF ftyp box with major brand mif1 and compatible
// brand heic, as an iPhone's HEIC opens, then a few bytes of a meta box.
func heicBytes() []byte {
	b := []byte{0, 0, 0, 0x18}
	b = append(b, "ftypmif1"...)
	b = append(b, 0, 0, 0, 0)
	b = append(b, "mif1heic"...)
	return append(b, 0, 0, 0, 8, 'm', 'e', 't', 'a')
}

// logBuffer collects logs for checks on what they hold.
type logBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *logBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *logBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func (l *logBuffer) logger() *slog.Logger { return slog.New(slog.NewJSONHandler(l, nil)) }

// clock is a settable time.
type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *clock) Add(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

type fixture struct {
	dir   string
	st    *store.Store
	in    *Intake
	logs  *logBuffer
	clock *clock
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	root := t.TempDir()
	st, err := store.Open(context.Background(), filepath.Join(root, "pillar.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	f := &fixture{dir: filepath.Join(root, "reports"), st: st, logs: &logBuffer{},
		clock: &clock{t: time.Date(2026, 12, 12, 10, 0, 0, 0, time.UTC)}}
	f.in = &Intake{Dir: f.dir, Store: st, Log: f.logs.logger(), Now: f.clock.Now}
	return f
}

var _ io.Writer = (*logBuffer)(nil)
