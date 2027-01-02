// Package reports takes Bugger reports from the app (FOUNDING.md, follow-up
// C): it keeps each one's screenshots in a reports folder until Orca has its
// task, numbers it, and sends Orca one task with its typed text, its device
// details, its screenshots and its app log as attachments. The request format is Bugger
// 2.1.0's HTTPReportSubmitter; docs/service.md states it.
//
// Everything in a report came from a phone and is treated as hostile: sizes
// and counts are capped before anything is buffered, a screenshot is kept
// only if its bytes are PNG or JPEG and the app log only if it is plain text,
// files are named from the report number or a fixed name, and neither the
// typed text nor an attachment is ever logged.
package reports

import (
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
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
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/ky1ejs/pillar/service/internal/orca"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// Limits on what one request may hold.
const (
	// MaxBody bounds a whole request.
	MaxBody = 64 << 20
	// MaxAttachments bounds the attachment parts. Past it the request is
	// refused; below it, attachments past MaxScreenshots are left out.
	MaxAttachments = 100
	// MaxScreenshots bounds the screenshots kept for one report: as many as
	// Orca takes with one task.
	MaxScreenshots = orca.MaxAttachments
	// MaxImage bounds one screenshot, as Orca does. A larger attachment is
	// left out.
	MaxImage = orca.MaxAttachmentBytes
	// MaxLog bounds the app log, as Orca bounds a text file.
	MaxLog = orca.MaxTextBytes
	// logName is the file name Bugger gives the app log, and the name it is
	// stored and sent under.
	logName = "logs.txt"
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
	// maxTaskJSON bounds the task part's JSON, for fitting a report's request
	// within Orca's 52 MiB before its number is known. A test checks the
	// worst case stays under it.
	maxTaskJSON = 256 << 10
	// DefaultMaxBytes bounds the screenshots waiting in the reports folder,
	// and DefaultMaxReports the reports waiting to be sent, so reports can't
	// fill the volume the database lives on. Past either, new reports are
	// refused.
	DefaultMaxBytes   = 2 << 30
	DefaultMaxReports = 1000
	// DefaultMaxPerHour bounds the reports stored in any hour.
	DefaultMaxPerHour = 60
	// incomingPrefix names the folder a request's screenshots wait in until
	// the report has a number.
	incomingPrefix = ".incoming-"
	// numberedFile, in the reports folder, holds the highest number given to
	// a report, so a database started afresh numbers after it.
	numberedFile = "numbered"
)

// Refused is a request the intake won't take. Code is the error code the
// endpoint answers with.
type Refused struct{ Code string }

func (e *Refused) Error() string { return "report refused: " + e.Code }

// Store is what the intake needs from store.Store.
type Store interface {
	ReportByBuggerID(ctx context.Context, buggerID string) (int64, bool, error)
	ReserveReportNumbers(ctx context.Context, n int64) (int64, error)
	AddReport(ctx context.Context, r store.NewReport, t time.Time,
		task func(int64) ([]byte, error), place func(int64) error) (int64, bool, error)
	Report(ctx context.Context, number int64) (store.Report, bool, error)
	UndecidedReports(ctx context.Context) ([]store.Report, error)
	AttachToReport(ctx context.Context, number int64, task []byte, shots []store.Screenshot) (bool, error)
}

// Intake receives reports, and keeps their screenshots until each is sent.
type Intake struct {
	// Dir is the reports folder. Report n's screenshots are Dir/n/1.png and
	// so on, until the report stops waiting to be sent.
	Dir   string
	Store Store
	Log   *slog.Logger
	Now   func() time.Time
	// Wake, if set, tells the sender a report is waiting.
	Wake func()
	// MaxBytes, MaxReports and MaxPerHour override the defaults when set.
	MaxBytes   int64
	MaxReports int
	MaxPerHour int

	mu        sync.Mutex
	usedBytes int64           // waiting reports' screenshot bytes in Dir
	reports   int             // waiting reports counted in the caps
	counted   map[int64]int64 // each waiting report counted, with its bytes
	// recordedUpTo is the highest number this run knows `numbered` holds:
	// folders up to it may be deleted.
	recordedUpTo int64
	// numberedMu serialises writes of `numbered`, so it only ever rises.
	numberedMu sync.Mutex
	recent     []time.Time // when the reports of the last hour were stored
	fullLogged bool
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
// The reporter, identifierForVendor and the attachment list are left out:
// the first two identify a person or their phone, and the files themselves
// are what count.
type report struct {
	ID          string `json:"id"`
	CreatedAt   string `json:"createdAt"`
	Description string `json:"description"`
	DeviceInfo  struct {
		SystemName     string  `json:"systemName"`
		SystemVersion  string  `json:"systemVersion"`
		Model          string  `json:"model"`
		LocalizedModel string  `json:"localizedModel"`
		AppVersion     *string `json:"appVersion"`
		AppBuild       *string `json:"appBuild"`
	} `json:"deviceInfo"`
	Categories []struct {
		Identifier  string `json:"identifier"`
		DisplayName string `json:"displayName"`
	} `json:"categories"`
}

var uuidRe = regexp.MustCompile(`^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$`)

// clean makes every string Orca will get safe to store and show: invalid
// UTF-8 becomes U+FFFD, and control characters (C0 but newline and tab,
// DEL, and C1) are removed. Orca's Postgres can't store a NUL, and would
// answer such a task 500 for as long as it was retried.
func (r *report) clean() {
	d := &r.DeviceInfo
	fields := []*string{&r.Description, &r.CreatedAt, &d.SystemName, &d.SystemVersion, &d.Model, &d.LocalizedModel}
	for _, p := range []*string{d.AppVersion, d.AppBuild} {
		if p != nil {
			fields = append(fields, p)
		}
	}
	for i := range r.Categories {
		fields = append(fields, &r.Categories[i].Identifier, &r.Categories[i].DisplayName)
	}
	for _, f := range fields {
		*f = strings.Map(func(c rune) rune {
			if (c < 0x20 && c != '\n' && c != '\t') || (c >= 0x7f && c <= 0x9f) {
				return -1
			}
			return c
		}, strings.ToValidUTF8(*f, "\uFFFD"))
	}
}

func (r *report) valid() bool {
	if !uuidRe.MatchString(r.ID) || utf8.RuneCountInString(r.Description) > MaxText {
		return false
	}
	if _, err := time.Parse(time.RFC3339, r.CreatedAt); err != nil {
		return false
	}
	d := r.DeviceInfo
	fields := []string{r.CreatedAt, d.SystemName, d.SystemVersion, d.Model, d.LocalizedModel}
	for _, p := range []*string{d.AppVersion, d.AppBuild} {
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
		if len(f) > maxField {
			return false
		}
	}
	return true
}

// leftOut counts a report's attachments that are not sent, by reason.
type leftOut struct {
	overLimit, notImage, tooBig, missing, badLog int
}

func (l leftOut) total() int { return l.overLimit + l.notImage + l.tooBig + l.missing + l.badLog }

// Receive reads one request's parts: the report part first, then up to
// MaxAttachments attachment parts, of which the first MaxScreenshots PNG or
// JPEG files of at most MaxImage are kept, and the first logs.txt. The caller bounds the body with
// MaxBody.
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
	if len(data) > maxReportJSON || json.Unmarshal(data, &rep) != nil {
		return Receipt{}, &Refused{"bad_report"}
	}
	if rep.clean(); !rep.valid() {
		return Receipt{}, &Refused{"bad_report"}
	}
	buggerID := strings.ToLower(rep.ID)
	if n, ok, err := in.Store.ReportByBuggerID(ctx, buggerID); err != nil {
		return Receipt{}, err
	} else if ok {
		in.Log.Info("report already stored", "report", n)
		return Receipt{Number: n, Duplicate: true}, nil
	}
	if err := in.admit(0); err != nil {
		return Receipt{}, err
	}

	if err := os.MkdirAll(in.Dir, 0o700); err != nil {
		return Receipt{}, err
	}
	tmp, err := os.MkdirTemp(in.Dir, incomingPrefix)
	if err != nil {
		return Receipt{}, err
	}
	defer os.RemoveAll(tmp) // emptied by the rename on success

	var shots []store.Screenshot
	var sizes []int64
	var left leftOut
	var appLog []byte
	var parts int
	var bytesIn int64
	drain := func(p io.Reader) error {
		n, err := io.Copy(io.Discard, p) // the body's own cap bounds it
		bytesIn += n
		return err
	}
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
		if part.FileName() == logName {
			text, err := io.ReadAll(io.LimitReader(part, MaxLog+1))
			bytesIn += int64(len(text))
			if err != nil {
				return Receipt{}, partError(err)
			}
			if appLog == nil && plainText(text) {
				appLog = text
				continue
			}
			left.badLog++
			if err := drain(part); err != nil {
				return Receipt{}, partError(err)
			}
			continue
		}
		if len(shots) >= MaxScreenshots {
			left.overLimit++
			if err := drain(part); err != nil {
				return Receipt{}, partError(err)
			}
			continue
		}
		img, err := io.ReadAll(io.LimitReader(part, MaxImage+1))
		bytesIn += int64(len(img))
		if err != nil {
			return Receipt{}, partError(err)
		}
		ext := sniff(img)
		switch {
		case len(img) > MaxImage:
			left.tooBig++
		case ext == "":
			left.notImage++
		}
		if len(img) > MaxImage || ext == "" {
			if err := drain(part); err != nil {
				return Receipt{}, partError(err)
			}
			continue
		}
		name := strconv.Itoa(len(shots)+1) + "." + ext
		if err := writeNew(filepath.Join(tmp, name), img); err != nil {
			return Receipt{}, err
		}
		sum := sha256.Sum256(img)
		shots = append(shots, store.Screenshot{Name: name, SHA256: hex.EncodeToString(sum[:])})
		sizes = append(sizes, int64(len(img)))
	}

	boundary := newBoundary()
	images := len(shots)
	// The log goes after the screenshots. Five screenshots of 10 MiB fill
	// Orca's 50 MiB of files, so a log beside them is left out.
	if appLog != nil {
		var size int64
		for _, n := range sizes {
			size += n
		}
		if size+int64(len(appLog)) > orca.MaxFileBytes {
			left.badLog++
		} else {
			if err := writeNew(filepath.Join(tmp, logName), appLog); err != nil {
				return Receipt{}, err
			}
			sum := sha256.Sum256(appLog)
			shots = append(shots, store.Screenshot{Name: logName, SHA256: hex.EncodeToString(sum[:])})
			sizes = append(sizes, int64(len(appLog)))
		}
	}
	hasLog := len(shots) > images
	// The request to Orca must fit its 52 MiB. Orca's 50 MiB of files and the
	// largest task do, so this only guards the arithmetic.
	for len(shots) > 0 && requestSize(boundary, shots, sizes) > orca.MaxBody {
		last := len(shots) - 1
		if err := os.Remove(filepath.Join(tmp, shots[last].Name)); err != nil {
			return Receipt{}, err
		}
		if shots[last].Name == logName {
			hasLog = false
			left.badLog++
		} else {
			images--
			left.overLimit++
		}
		shots, sizes = shots[:last], sizes[:last]
	}
	var stored int64
	for _, n := range sizes {
		stored += n
	}
	if err := in.admit(stored); err != nil {
		return Receipt{}, err
	}

	received := in.Now().UTC()
	n, dup, err := in.Store.AddReport(ctx, store.NewReport{BuggerID: buggerID, Screenshots: shots, Boundary: boundary},
		received,
		func(n int64) ([]byte, error) { return taskBody(n, &rep, images, hasLog, left, received) },
		func(n int64) error {
			if err := in.writeNumbered(n); err != nil {
				// The report's folder stays, as the record of its number,
				// until a write works.
				in.Log.Warn("the highest report number can't be recorded", "report", n, "error", err)
			}
			final := filepath.Join(in.Dir, strconv.FormatInt(n, 10))
			// Numbers only grow, in a run and across a database started
			// afresh, so a folder under this new number can only be one a
			// failed commit in this run left behind: this report owns it.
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
	in.mu.Lock()
	if in.counted == nil {
		in.counted = map[int64]int64{}
	}
	in.counted[n] = stored
	in.usedBytes += stored
	in.reports++
	in.recent = append(in.recent, in.Now())
	in.mu.Unlock()
	in.Log.Info("report stored", "report", n, "screenshots", images, "log", hasLog, "skipped", left.total(),
		"attachment_bytes", bytesIn, "text_chars", utf8.RuneCountInString(rep.Description))
	if in.Wake != nil {
		in.Wake()
	}
	return Receipt{Number: n, Screenshots: images, Skipped: left.total()}, nil
}

// requestSize is the size of the request to Orca for these screenshots,
// with the largest task part.
func requestSize(boundary string, shots []store.Screenshot, sizes []int64) int64 {
	frame := orca.Request{Boundary: boundary}
	n := int64(maxTaskJSON)
	for i, sh := range shots {
		frame.Attachments = append(frame.Attachments, orca.Attachment{Name: sh.Name, ContentType: contentType(sh.Name)})
		n += sizes[i]
	}
	return n + frame.Size()
}

// newBoundary returns a random multipart boundary for a report's request.
func newBoundary() string {
	b := make([]byte, 16)
	rand.Read(b) // never fails (crypto/rand)
	return "pillar-" + hex.EncodeToString(b)
}

// writeNumbered records n as the highest number given to a report, replacing
// the file whole, and notes that folders up to n may now be deleted. Writers
// take turns, and none writes below what the file is known to hold, so the
// record never goes back.
func (in *Intake) writeNumbered(n int64) error {
	in.numberedMu.Lock()
	defer in.numberedMu.Unlock()
	in.mu.Lock()
	n = max(n, in.recordedUpTo)
	in.mu.Unlock()
	f, err := os.CreateTemp(in.Dir, "."+numberedFile+"-")
	if err != nil {
		return pathless(err)
	}
	_, err = f.WriteString(strconv.FormatInt(n, 10) + "\n")
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Rename(f.Name(), filepath.Join(in.Dir, numberedFile))
	}
	if err != nil {
		os.Remove(f.Name())
		return pathless(err)
	}
	in.mu.Lock()
	in.recordedUpTo = max(in.recordedUpTo, n)
	in.mu.Unlock()
	return nil
}

// Clean runs at start, before the sender. It removes what requests a restart
// interrupted, records the highest report number, decides what reports stored
// by a build before screenshots went to Orca send, deletes the screenshots of
// every report no longer waiting to be sent (sent, failed, expired, or
// unknown to the database), tallies the rest for the storage caps, and has
// new reports numbered after the highest number the folder or the database
// knows, so a database started afresh never gives a new report an old
// report's number.
//
// Nothing on disk stops the start: what can't be read or deleted is logged,
// without its path, and left. A report folder is deleted only once
// `numbered` holds its number, so while `numbered` can't be written the
// folders themselves stay as the record, emptied: the record needs only
// their names, and no ended report's screenshot stays. Only the database
// failing returns an error.
func (in *Intake) Clean(ctx context.Context) error {
	entries, err := os.ReadDir(in.Dir)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		// Nothing in it can be read, so nothing is deleted or decided; a
		// later start does that. New reports fail to store until it's fixed.
		in.Log.Error("the reports folder can't be read; it is left as it is this start", "error", pathless(err))
		_, err := in.Store.ReserveReportNumbers(ctx, 0)
		return err
	}
	if err != nil {
		// No reports folder. Still record the database's numbers, so a
		// database started afresh later numbers after them, and decide what
		// reports from an earlier build send: their files are all gone.
		highest, err := in.Store.ReserveReportNumbers(ctx, 0)
		if err != nil {
			return err
		}
		if highest > 0 {
			if err := os.MkdirAll(in.Dir, 0o700); err != nil {
				in.Log.Error("the reports folder can't be made", "error", pathless(err))
			} else if err := in.writeNumbered(highest); err != nil {
				in.Log.Error("the highest report number can't be recorded", "error", err)
			}
		}
		return in.decide(ctx)
	}
	recorded := in.readNumbered()
	in.mu.Lock()
	in.recordedUpTo = max(recorded, 0)
	in.mu.Unlock()
	highest := max(recorded, 0)
	var folders []int64
	for _, e := range entries {
		path := filepath.Join(in.Dir, e.Name())
		if strings.HasPrefix(e.Name(), incomingPrefix) || strings.HasPrefix(e.Name(), "."+numberedFile+"-") {
			if err := os.RemoveAll(path); err != nil {
				in.Log.Warn("an interrupted upload's leftovers can't be deleted; the next start tries again",
					"error", pathless(err))
			}
			continue
		}
		n, err := strconv.ParseInt(e.Name(), 10, 64)
		if !e.IsDir() || err != nil || n < 1 || e.Name() != strconv.FormatInt(n, 10) {
			continue // not a report folder: the service never made it
		}
		highest = max(highest, n)
		folders = append(folders, n)
	}
	highest, err = in.Store.ReserveReportNumbers(ctx, highest)
	if err != nil {
		return err
	}
	// Record the highest number before any report folder is deleted below
	// or by the sender: a folder of main's, or one whose number a damaged
	// record lost, may be the only trace of its number. A crash before this
	// write deletes nothing. If it can't be written, folders above what the
	// file holds are kept.
	if highest > recorded { // recorded is -1 if damaged, so a damaged record is always rewritten
		if err := in.writeNumbered(highest); err != nil {
			in.Log.Error("the highest report number can't be recorded; ended reports' folders are kept, emptied, until it can",
				"error", err)
		}
	}
	if err := in.decide(ctx); err != nil {
		return err
	}

	in.mu.Lock()
	upTo := in.recordedUpTo
	in.mu.Unlock()
	counted := map[int64]int64{}
	var used int64
	var removed, removedShots, kept, keptShots int
	for _, n := range folders {
		r, ok, err := in.Store.Report(ctx, n)
		if err != nil {
			return err
		}
		files, bytes, err := folderSize(filepath.Join(in.Dir, strconv.FormatInt(n, 10)))
		if err != nil {
			in.Log.Warn("a report folder can't be read", "report", n, "error", pathless(err))
		}
		if ok && r.State == store.ReportPending {
			counted[n] = bytes
			used += bytes
			continue
		}
		if n > upTo {
			files, err := emptyFolder(filepath.Join(in.Dir, strconv.FormatInt(n, 10)))
			if err != nil {
				in.Log.Warn("emptying an ended report's folder failed; the next start tries again", "report", n,
					"error", pathless(err))
				continue
			}
			kept++
			keptShots += files
			continue
		}
		if err := os.RemoveAll(filepath.Join(in.Dir, strconv.FormatInt(n, 10))); err != nil {
			in.Log.Warn("deleting an ended report's screenshots failed; the next start tries again", "report", n,
				"error", pathless(err))
			continue
		}
		removed++
		removedShots += files
	}
	if removed > 0 {
		in.Log.Info("deleted the screenshots of reports no longer waiting to be sent", "reports", removed,
			"screenshots", removedShots)
	}
	if kept > 0 {
		in.Log.Warn("ended reports kept their folders, emptied, as the record of their numbers", "reports", kept,
			"screenshots", keptShots)
	}
	in.mu.Lock()
	in.counted, in.usedBytes, in.reports = counted, used, len(counted)
	in.mu.Unlock()
	return nil
}

// readNumbered returns the highest number the reports folder records, zero
// if it records none, and -1 if the record is damaged: unreadable, the wrong
// type, or not a number. A damaged record is logged and doesn't stop the
// start; the folders and the database still give a floor.
func (in *Intake) readNumbered() int64 {
	b, err := os.ReadFile(filepath.Join(in.Dir, numberedFile))
	if errors.Is(err, os.ErrNotExist) {
		return 0
	}
	if err == nil {
		if n, perr := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64); perr == nil && n >= 0 {
			return n
		}
		err = errors.New("not a number")
	}
	in.Log.Error("the reports folder's record of the highest report number is damaged; numbering after its folders "+
		"and the database", "error", pathless(err))
	return -1
}

// decide settles what each pending report stored by a build before
// screenshots went to Orca, whose key Orca has never recorded, sends: its
// PNG and JPEG screenshots, as a new report's would be, with its task's
// screenshot lines rewritten to say so. That covers a report never tried and
// one tried only under answers Orca gives before it reads the key (401, 403,
// 404, 429), so a new body is safe. A pending report Orca may have recorded
// keeps the body it was tried with, its task part alone, since another body
// under its key would get 422.
func (in *Intake) decide(ctx context.Context) error {
	undecided, err := in.Store.UndecidedReports(ctx)
	if err != nil {
		return err
	}
	for _, r := range undecided {
		dir := filepath.Join(in.Dir, strconv.FormatInt(r.Number, 10))
		var shots []store.Screenshot
		var sizes []int64
		var left leftOut
		for i, ext := range r.Screenshots {
			if len(shots) >= MaxScreenshots {
				left.overLimit++
				continue
			}
			name := strconv.Itoa(i+1) + "." + ext
			img, err := readLimited(filepath.Join(dir, name))
			switch {
			case errors.Is(err, os.ErrNotExist):
				left.missing++
				continue
			case err != nil:
				// One bad file must not stop the service: this report goes
				// without it, and its task counts it.
				in.Log.Warn("an earlier build's screenshot can't be read; left out", "report", r.Number,
					"screenshot", i+1, "error", pathless(err))
				left.missing++
				continue
			case len(img) > MaxImage:
				left.tooBig++
				continue
			case sniff(img) == "" || sniff(img) != ext:
				left.notImage++ // a HEIC, which Orca doesn't take
				continue
			}
			sum := sha256.Sum256(img)
			shots = append(shots, store.Screenshot{Name: name, SHA256: hex.EncodeToString(sum[:])})
			sizes = append(sizes, int64(len(img)))
		}
		for len(shots) > 0 && requestSize(r.Boundary, shots, sizes) > orca.MaxBody {
			shots, sizes = shots[:len(shots)-1], sizes[:len(sizes)-1]
			left.overLimit++
		}
		task, ok := rewriteScreenshotLines(r.Task, len(shots), left)
		if !ok {
			// Not a body this service built: send it as stored.
			task, shots = r.Task, nil
		}
		if _, err := in.Store.AttachToReport(ctx, r.Number, task, shots); err != nil {
			return err
		}
		in.Log.Info("decided what a report from an earlier build sends", "report", r.Number,
			"screenshots", len(shots), "skipped", left.total())
	}
	return nil
}

// ErrScreenshotLost is a screenshot the sender can't send as the report was
// stored: its file is missing, or its bytes changed.
var ErrScreenshotLost = errors.New("a screenshot is missing or changed on disk")

// errUndecided is a report from an earlier build whose screenshots no start
// has decided yet. It waits for the next start.
var errUndecided = errors.New("a report from an earlier build waits for a start to decide its screenshots")

var shotName = regexp.MustCompile(`^([1-9][0-9]{0,3}\.(png|jpg)|logs\.txt)$`)

// Load reads the screenshots a report sends with its task, in order, and
// checks each against the SHA-256 stored with it, so every try sends the same
// bytes. It returns ErrScreenshotLost if one is missing or changed.
func (in *Intake) Load(r store.Report) ([]orca.Attachment, error) {
	if len(r.Attach) == 0 && len(r.Screenshots) > 0 && r.FirstTried.IsZero() {
		// From an earlier build and not yet decided, as when the reports
		// folder couldn't be read at start: never sent as it stands.
		return nil, errUndecided
	}
	var out []orca.Attachment
	for i, sh := range r.Attach {
		if !shotName.MatchString(sh.Name) {
			return nil, ErrScreenshotLost
		}
		img, err := readLimited(filepath.Join(in.Dir, strconv.FormatInt(r.Number, 10), sh.Name))
		if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			return nil, ErrScreenshotLost // gone, or its folder is a file now
		}
		if err != nil {
			return nil, fmt.Errorf("screenshot %d: %w", i+1, pathless(err))
		}
		if sum := sha256.Sum256(img); hex.EncodeToString(sum[:]) != sh.SHA256 {
			return nil, ErrScreenshotLost
		}
		out = append(out, orca.Attachment{Name: sh.Name, ContentType: contentType(sh.Name), Data: img})
	}
	return out, nil
}

// Discard deletes report n's folder, once the report no longer waits to be
// sent, takes the report off the storage caps, and returns how many
// screenshots the folder held. A folder already gone holds none. While
// `numbered` can't be made to hold n, the folder is kept, emptied, as the
// record of its number: its screenshots are deleted all the same.
func (in *Intake) Discard(n int64) (int, error) {
	in.mu.Lock()
	if bytes, ok := in.counted[n]; ok {
		delete(in.counted, n)
		in.usedBytes -= bytes
		in.reports--
		in.fullLogged = false // a later fill is logged again
	}
	upTo := in.recordedUpTo
	in.mu.Unlock()
	dir := filepath.Join(in.Dir, strconv.FormatInt(n, 10))
	files, _, err := folderSize(dir)
	if errors.Is(err, os.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, pathless(err)
	}
	if n > upTo {
		if werr := in.writeNumbered(n); werr != nil {
			files, err := emptyFolder(dir)
			if err != nil {
				return 0, pathless(err)
			}
			in.Log.Warn("the highest report number can't be recorded; the report kept its folder, emptied, as the record "+
				"of its number", "report", n, "error", werr)
			return files, nil
		}
	}
	if err := os.RemoveAll(dir); err != nil {
		return 0, pathless(err)
	}
	return files, nil
}

// pathless drops the paths from a file error, which the sender logs: the
// cause is kept, never a path or file name.
func pathless(err error) error {
	var pe *os.PathError
	if errors.As(err, &pe) {
		return fmt.Errorf("%s: %w", pe.Op, pe.Err)
	}
	var le *os.LinkError
	if errors.As(err, &le) {
		return fmt.Errorf("%s: %w", le.Op, le.Err)
	}
	return err
}

// emptyFolder deletes everything in a report folder but keeps the folder,
// and returns how many files it deleted.
func emptyFolder(dir string) (int, error) {
	files, _, err := folderSize(dir)
	if err != nil {
		return 0, err
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0, err
	}
	for _, e := range entries {
		if err := os.RemoveAll(filepath.Join(dir, e.Name())); err != nil {
			return 0, err
		}
	}
	return files, nil
}

// folderSize counts the regular files in a report folder and their bytes.
func folderSize(dir string) (files int, size int64, err error) {
	if _, err := os.Stat(dir); err != nil {
		return 0, 0, err
	}
	err = filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if fi, err := d.Info(); err == nil && fi.Mode().IsRegular() {
			files++
			size += fi.Size()
		}
		return nil
	})
	return files, size, err
}

// readLimited reads a screenshot file, at most MaxImage+1 bytes of it.
func readLimited(name string) ([]byte, error) {
	f, err := os.Open(name)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, MaxImage+1))
}

// admit refuses a new report whose screenshots take adding bytes when the
// reports folder is full of reports waiting to be sent, or too many reports
// came in the last hour. Being full is logged once until a report leaves.
func (in *Intake) admit(adding int64) error {
	maxBytes, maxReports, perHour := cmp.Or(in.MaxBytes, DefaultMaxBytes), cmp.Or(in.MaxReports, DefaultMaxReports),
		cmp.Or(in.MaxPerHour, DefaultMaxPerHour)
	in.mu.Lock()
	defer in.mu.Unlock()
	if in.usedBytes+adding > maxBytes || in.reports >= maxReports {
		if !in.fullLogged {
			in.fullLogged = true
			in.Log.Error("reports folder is full of reports waiting to be sent; new reports are refused",
				"reports", in.reports, "bytes", in.usedBytes, "max_reports", maxReports, "max_bytes", maxBytes)
		}
		return &Refused{"storage_full"}
	}
	hourAgo := in.Now().Add(-time.Hour)
	for len(in.recent) > 0 && !in.recent[0].After(hourAgo) {
		in.recent = in.recent[1:]
	}
	if len(in.recent) >= perHour {
		return &Refused{"too_many_reports"}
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

// plainText reports whether b is a log Orca takes: UTF-8 of 1 byte to MaxLog,
// with no control character but tab and line ends, and no bidi control.
func plainText(b []byte) bool {
	if len(b) == 0 || len(b) > MaxLog || !utf8.Valid(b) {
		return false
	}
	return bytes.IndexFunc(b, func(c rune) bool {
		return (c < 0x20 && c != '\t' && c != '\n' && c != '\r') || (c >= 0x7f && c <= 0x9f) ||
			(c >= 0x202a && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069)
	}) < 0
}

// contentType is the type a stored attachment is sent as, from its name.
func contentType(name string) string {
	if name == logName {
		return "text/plain"
	}
	if strings.HasSuffix(name, ".jpg") {
		return "image/jpeg"
	}
	return "image/png"
}

var (
	pngSignature  = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}
	jpegSignature = []byte{0xff, 0xd8, 0xff}
)

// sniff returns the extension the bytes are stored under ("png" or "jpg"),
// or "" if they are neither. They must start with the format's signature,
// which is what Orca checks, and decode as far as their header, so a file
// that only starts like an image is left out. The declared type and file name
// are never consulted.
func sniff(b []byte) string {
	_, format, err := image.DecodeConfig(bytes.NewReader(b))
	switch {
	case err != nil:
		return ""
	case format == "png" && bytes.HasPrefix(b, pngSignature):
		return "png"
	case format == "jpeg" && bytes.HasPrefix(b, jpegSignature):
		return "jpg"
	}
	return ""
}

// IdempotencyKey is the Idempotency-Key a report's task is created under:
// its number and Bugger id, so two reports never share a key, even from a
// database started afresh.
func IdempotencyKey(number int64, buggerID string) string {
	return fmt.Sprintf("pillar-report-%d-%s", number, buggerID)
}
