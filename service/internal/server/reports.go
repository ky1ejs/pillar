package server

import (
	"context"
	"errors"
	"log/slog"
	"mime"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/ky1ejs/pillar/service/internal/reports"
	"github.com/ky1ejs/pillar/service/internal/store"
)

// ReportIntake takes a report request: reports.Intake.
type ReportIntake interface {
	Receive(ctx context.Context, mr *multipart.Reader) (reports.Receipt, error)
}

// ReportStore looks up a stored report: store.Store.
type ReportStore interface {
	Report(ctx context.Context, number int64) (store.Report, bool, error)
}

// WithReports serves the Bugger report endpoints, with screenshots under
// dir. Without it they answer 503 not_configured.
func WithReports(in ReportIntake, st ReportStore, dir string, log *slog.Logger) Option {
	return func(o *options) { o.reports, o.reportStore, o.reportsDir, o.reportsLog = in, st, dir, log }
}

// ReportReceipt is the body of a successful POST /v1/reports.
type ReportReceipt struct {
	Number      int64 `json:"number"`
	Screenshots int   `json:"screenshots"`
	Skipped     int   `json:"skipped"`
}

const (
	// ClientHeader must be ClientHeaderValue on every POST /v1/reports. The
	// app sets it through Bugger's headers. A browser can't add it to a
	// cross-site request without a CORS preflight, which gets no allowance.
	ClientHeader      = "X-Pillar-Client"
	ClientHeaderValue = "bugger"
	// maxUploads bounds the report uploads in progress at once.
	maxUploads = 2
	// uploadDeadline bounds how long one upload may take to arrive.
	uploadDeadline = 2 * time.Minute
)

// fromBrowser reports whether a browser sent r from a web page: browsers
// send Origin on a cross-site POST and Sec-Fetch-Site on every request
// ("none" only for an address typed in). A native client, such as
// URLSession or curl, sends neither.
func fromBrowser(r *http.Request) bool {
	site := r.Header.Get("Sec-Fetch-Site")
	return r.Header.Get("Origin") != "" || (site != "" && site != "none")
}

func registerReports(mux *http.ServeMux, o options) {
	log := o.reportsLog
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	uploads := make(chan struct{}, maxUploads)

	// A preflight gets no CORS allowance, so a page's request with the client
	// header is never sent.
	mux.HandleFunc("OPTIONS /v1/reports", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusForbidden, AuthError{"cross_site"})
	})

	mux.HandleFunc("POST /v1/reports", func(w http.ResponseWriter, r *http.Request) {
		if o.reports == nil || o.reportStore == nil {
			writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
			return
		}
		if fromBrowser(r) {
			writeJSON(w, http.StatusForbidden, AuthError{"cross_site"})
			return
		}
		if r.Header.Get(ClientHeader) != ClientHeaderValue {
			writeJSON(w, http.StatusForbidden, AuthError{"client_header_required"})
			return
		}
		mt, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if err != nil || mt != "multipart/form-data" || params["boundary"] == "" {
			writeJSON(w, http.StatusUnsupportedMediaType, AuthError{"multipart_required"})
			return
		}
		if r.ContentLength > reports.MaxBody {
			writeJSON(w, http.StatusRequestEntityTooLarge, AuthError{"body_too_large"})
			return
		}
		select {
		case uploads <- struct{}{}:
			defer func() { <-uploads }()
		default:
			writeJSON(w, http.StatusTooManyRequests, AuthError{"busy"})
			return
		}
		// A slow client can't hold the connection: the whole body must
		// arrive in time. (A recorder in tests doesn't support deadlines.)
		_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(uploadDeadline))
		body := http.MaxBytesReader(w, r.Body, reports.MaxBody)
		rc, err := o.reports.Receive(r.Context(), multipart.NewReader(body, params["boundary"]))
		var refused *reports.Refused
		switch {
		case errors.As(err, &refused):
			status := http.StatusBadRequest
			switch refused.Code {
			case "body_too_large":
				status = http.StatusRequestEntityTooLarge
			case "storage_full":
				status = http.StatusInsufficientStorage
			case "too_many_reports":
				status = http.StatusTooManyRequests
			}
			log.Info("report refused", "code", refused.Code)
			writeJSON(w, status, AuthError{refused.Code})
		case err != nil:
			log.Warn("storing a report failed", "error", err)
			writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
		case rc.Duplicate:
			writeJSON(w, http.StatusOK, ReportReceipt{Number: rc.Number})
		default:
			writeJSON(w, http.StatusCreated, ReportReceipt{rc.Number, rc.Screenshots, rc.Skipped})
		}
	})

	mux.HandleFunc("GET /v1/reports/{number}/screenshots/{n}", func(w http.ResponseWriter, r *http.Request) {
		if o.reports == nil || o.reportStore == nil {
			writeJSON(w, http.StatusServiceUnavailable, AuthError{"not_configured"})
			return
		}
		// No page may embed or fetch a screenshot.
		if fromBrowser(r) {
			writeJSON(w, http.StatusForbidden, AuthError{"cross_site"})
			return
		}
		number, err1 := strconv.ParseInt(r.PathValue("number"), 10, 64)
		n, err2 := strconv.Atoi(r.PathValue("n"))
		if err1 != nil || err2 != nil || number < 1 || n < 1 {
			writeJSON(w, http.StatusNotFound, AuthError{"not_found"})
			return
		}
		rep, ok, err := o.reportStore.Report(r.Context(), number)
		if err != nil {
			log.Warn("reading a report failed", "report", number, "error", err)
			writeJSON(w, http.StatusInternalServerError, AuthError{"store_error"})
			return
		}
		if !ok || n > len(rep.Screenshots) {
			writeJSON(w, http.StatusNotFound, AuthError{"not_found"})
			return
		}
		ext := rep.Screenshots[n-1]
		ctype, known := reports.ContentTypes[ext]
		if !known {
			writeJSON(w, http.StatusNotFound, AuthError{"not_found"})
			return
		}
		// The path is built from the two integers and the stored type alone.
		f, err := os.Open(filepath.Join(o.reportsDir, strconv.FormatInt(number, 10), strconv.Itoa(n)+"."+ext))
		if err != nil {
			log.Warn("reading a screenshot failed", "report", number, "screenshot", n, "error", err)
			writeJSON(w, http.StatusNotFound, AuthError{"not_found"})
			return
		}
		defer f.Close()
		st, err := f.Stat()
		if err != nil || !st.Mode().IsRegular() {
			writeJSON(w, http.StatusNotFound, AuthError{"not_found"})
			return
		}
		h := w.Header()
		h.Set("Content-Type", ctype)
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Cross-Origin-Resource-Policy", "same-origin")
		h.Set("Content-Security-Policy", "default-src 'none'; sandbox")
		h.Set("Cache-Control", "private, max-age=86400")
		http.ServeContent(w, r, "", st.ModTime(), f)
	})
}
