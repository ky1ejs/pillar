// Package reports takes Bugger reports from the app (FOUNDING.md, follow-up
// C): it stores each one's screenshots under a reports folder, numbers it,
// and sends Orca a task with its typed text and device details. The request
// format is Bugger 2.0.0's HTTPReportSubmitter; docs/service.md states it.
//
// Everything in a report came from a phone and is treated as hostile: sizes
// and counts are capped before anything is buffered, a screenshot is kept
// only if its bytes are PNG, JPEG or HEIC, files are named from the report
// number alone, and the typed text is never logged.
package reports

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg" // registers JPEG for image.DecodeConfig
	_ "image/png"  // registers PNG for image.DecodeConfig
	"io"
	"log/slog"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// Limits on what one request may hold.
const (
	// MaxBody bounds a whole request.
	MaxBody = 64 << 20
	// MaxAttachments bounds the attachment parts.
	MaxAttachments = 10
	// MaxImage bounds one screenshot. A larger attachment is not stored.
	MaxImage = 10 << 20
	// maxReportJSON bounds the report part.
	maxReportJSON = 256 << 10
	// MaxText bounds the typed text, in characters. With its fences and the
	// device details, the worst description stays inside the 50,000 UTF-16
	// units Orca takes.
	MaxText = 10000
	// maxField bounds each device and category string.
	maxField = 200
	// maxCategories bounds the categories.
	maxCategories = 10
	// incomingPrefix names the folder a request's screenshots wait in until
	// the report has a number.
	incomingPrefix = ".incoming-"
)

// Refused is a request the intake won't take. Code is the error code the
// endpoint answers with.
type Refused struct{ Code string }

func (e *Refused) Error() string { return "report refused: " + e.Code }

// Store is what the intake needs from store.Store.
type Store interface {
	ReportByBuggerID(ctx context.Context, buggerID string) (int64, bool, error)
	AddReport(ctx context.Context, buggerID string, screenshots []string, t time.Time,
		task func(int64) ([]byte, error), place func(int64) error) (int64, bool, error)
}

// Intake receives reports.
type Intake struct {
	// Dir is the reports folder. Report n's screenshots are Dir/n/1.png and
	// so on.
	Dir   string
	Store Store
	Log   *slog.Logger
	Now   func() time.Time
	// Wake, if set, tells the sender a report is waiting.
	Wake func()
}

// Receipt is what the intake did with a request.
type Receipt struct {
	Number int64
	// Screenshots is how many were stored, and Skipped how many attachments
	// were not (not an image, or too big).
	Screenshots, Skipped int
	// Duplicate means a report with this Bugger id was already stored, and
	// this request stored nothing.
	Duplicate bool
}

// report is the JSON in Bugger's report part, as much of it as is used.
// The reporter and the attachment list are left out: the reporter may name a
// person, and the files themselves are what count.
type report struct {
	ID          string `json:"id"`
	CreatedAt   string `json:"createdAt"`
	Description string `json:"description"`
	DeviceInfo  struct {
		SystemName          string  `json:"systemName"`
		SystemVersion       string  `json:"systemVersion"`
		Model               string  `json:"model"`
		LocalizedModel      string  `json:"localizedModel"`
		IdentifierForVendor *string `json:"identifierForVendor"`
		AppVersion          *string `json:"appVersion"`
		AppBuild            *string `json:"appBuild"`
	} `json:"deviceInfo"`
	Categories []struct {
		Identifier  string `json:"identifier"`
		DisplayName string `json:"displayName"`
	} `json:"categories"`
}

var uuidRe = regexp.MustCompile(`^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$`)

func (r *report) valid() bool {
	if !uuidRe.MatchString(r.ID) || !utf8.ValidString(r.Description) || utf8.RuneCountInString(r.Description) > MaxText {
		return false
	}
	if _, err := time.Parse(time.RFC3339, r.CreatedAt); err != nil {
		return false
	}
	d := r.DeviceInfo
	fields := []string{r.CreatedAt, d.SystemName, d.SystemVersion, d.Model, d.LocalizedModel}
	for _, p := range []*string{d.IdentifierForVendor, d.AppVersion, d.AppBuild} {
		if p != nil {
			fields = append(fields, *p)
		}
	}
	if len(r.Categories) > maxCategories {
		return false
	}
	for _, c := range r.Categories {
		fields = append(fields, c.Identifier, c.DisplayName)
	}
	for _, f := range fields {
		if len(f) > maxField || !utf8.ValidString(f) {
			return false
		}
	}
	return true
}

// Receive reads one request's parts: the report part first, then up to
// MaxAttachments attachment parts. The caller bounds the body with MaxBody.
func (in *Intake) Receive(ctx context.Context, mr *multipart.Reader) (Receipt, error) {
	part, err := mr.NextPart()
	if err != nil {
		return Receipt{}, partError(err)
	}
	if part.FormName() != "report" {
		return Receipt{}, &Refused{"report_first"}
	}
	data, err := io.ReadAll(io.LimitReader(part, maxReportJSON+1))
	if err != nil {
		return Receipt{}, partError(err)
	}
	var rep report
	if len(data) > maxReportJSON || json.Unmarshal(data, &rep) != nil || !rep.valid() {
		return Receipt{}, &Refused{"bad_report"}
	}
	buggerID := strings.ToLower(rep.ID)
	if n, ok, err := in.Store.ReportByBuggerID(ctx, buggerID); err != nil {
		return Receipt{}, err
	} else if ok {
		in.Log.Info("report already stored", "report", n)
		return Receipt{Number: n, Duplicate: true}, nil
	}

	if err := os.MkdirAll(in.Dir, 0o700); err != nil {
		return Receipt{}, err
	}
	tmp, err := os.MkdirTemp(in.Dir, incomingPrefix)
	if err != nil {
		return Receipt{}, err
	}
	defer os.RemoveAll(tmp) // emptied by the rename on success

	var exts []string
	var skipped, parts int
	var bytesIn int64
	for {
		part, err := mr.NextPart()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return Receipt{}, partError(err)
		}
		if part.FormName() != "attachment" {
			return Receipt{}, &Refused{"unexpected_part"}
		}
		if parts++; parts > MaxAttachments {
			return Receipt{}, &Refused{"too_many_attachments"}
		}
		img, err := io.ReadAll(io.LimitReader(part, MaxImage+1))
		if err != nil {
			return Receipt{}, partError(err)
		}
		bytesIn += int64(len(img))
		ext := sniff(img)
		if ext == "" || len(img) > MaxImage {
			// Drain the rest; the body's own cap still bounds it.
			if _, err := io.Copy(io.Discard, part); err != nil {
				return Receipt{}, partError(err)
			}
			skipped++
			continue
		}
		name := filepath.Join(tmp, strconv.Itoa(len(exts)+1)+"."+ext)
		if err := writeNew(name, img); err != nil {
			return Receipt{}, err
		}
		exts = append(exts, ext)
	}

	received := in.Now().UTC()
	n, dup, err := in.Store.AddReport(ctx, buggerID, exts, received,
		func(n int64) ([]byte, error) { return taskBody(n, &rep, len(exts), skipped, received) },
		func(n int64) error {
			final := filepath.Join(in.Dir, strconv.FormatInt(n, 10))
			// A folder for a number no stored report has is what a crash
			// between this rename and the commit leaves; this report owns the
			// number now.
			if err := os.RemoveAll(final); err != nil {
				return err
			}
			return os.Rename(tmp, final)
		})
	if err != nil {
		return Receipt{}, err
	}
	if dup {
		in.Log.Info("report already stored", "report", n)
		return Receipt{Number: n, Duplicate: true}, nil
	}
	in.Log.Info("report stored", "report", n, "screenshots", len(exts), "skipped", skipped,
		"attachment_bytes", bytesIn, "text_chars", utf8.RuneCountInString(rep.Description))
	if in.Wake != nil {
		in.Wake()
	}
	return Receipt{Number: n, Screenshots: len(exts), Skipped: skipped}, nil
}

// Clean removes folders that requests interrupted by a restart left behind.
// A missing reports folder is fine: it is made with the first report.
func (in *Intake) Clean() error {
	entries, err := os.ReadDir(in.Dir)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, e := range entries {
		if e.IsDir() && strings.HasPrefix(e.Name(), incomingPrefix) {
			if err := os.RemoveAll(filepath.Join(in.Dir, e.Name())); err != nil {
				return err
			}
		}
	}
	return nil
}

// partError turns a body over its cap into a refusal the endpoint answers
// 413, and any other read error, a malformed body or a client gone, into
// a 400.
func partError(err error) error {
	var tooBig *http.MaxBytesError
	if errors.As(err, &tooBig) {
		return &Refused{"body_too_large"}
	}
	return &Refused{"bad_multipart"}
}

// writeNew writes a new file only its owner can read.
func writeNew(name string, data []byte) error {
	f, err := os.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// ContentTypes maps a stored screenshot's extension to its content type.
var ContentTypes = map[string]string{"png": "image/png", "jpg": "image/jpeg", "heic": "image/heic"}

// heicBrands are the ISO BMFF brands of HEIC still images.
var heicBrands = map[string]bool{"heic": true, "heix": true, "heim": true, "heis": true, "hevc": true, "hevx": true}

// sniff returns the extension the bytes are stored under ("png", "jpg" or
// "heic"), or "" if they are none of those. PNG and JPEG must decode as far
// as their header; HEIC must open with an ftyp box naming a HEIC brand, as
// its major brand or a compatible one. The declared type and file name are
// never consulted.
func sniff(b []byte) string {
	if _, format, err := image.DecodeConfig(bytes.NewReader(b)); err == nil {
		switch format {
		case "png":
			return "png"
		case "jpeg":
			return "jpg"
		}
	}
	if len(b) < 16 || string(b[4:8]) != "ftyp" {
		return ""
	}
	size := int(b[0])<<24 | int(b[1])<<16 | int(b[2])<<8 | int(b[3])
	if size < 16 || size > len(b) || size > 4096 {
		return ""
	}
	if heicBrands[string(b[8:12])] {
		return "heic"
	}
	for i := 16; i+4 <= size; i += 4 {
		if heicBrands[string(b[i:i+4])] {
			return "heic"
		}
	}
	return ""
}

// IdempotencyKey is the Idempotency-Key a report's task is created under:
// its number and Bugger id, so a database started afresh, which numbers
// from 1 again, never reuses a key.
func IdempotencyKey(number int64, buggerID string) string {
	return fmt.Sprintf("pillar-report-%d-%s", number, buggerID)
}
