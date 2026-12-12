package egress

import (
	"context"
	"errors"
	"io/fs"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

// countingBase returns a copy of base whose every dial is counted, so a test
// can prove a refused request opened no connection.
func countingBase(base *http.Transport, dials *atomic.Int32) *http.Transport {
	tr := base.Clone()
	var d net.Dialer
	tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		dials.Add(1)
		return d.DialContext(ctx, network, addr)
	}
	return tr
}

func TestProductionListHoldsTheNeededHosts(t *testing.T) {
	tr := NewClient().Transport.(*transport)
	for _, host := range []string{
		"oauth2.googleapis.com",
		"openidconnect.googleapis.com",
		"gmail.googleapis.com",
		"api.push.apple.com",
		"api.sandbox.push.apple.com",
		"orca-api.fly.dev",
	} {
		if !tr.hosts[host] {
			t.Errorf("%s should be allowed", host)
		}
	}
	if len(tr.hosts) != 6 {
		t.Errorf("allow list has %d hosts, want 6: update this test and docs/service.md with the list", len(tr.hosts))
	}
}

func TestUnlistedHostRefusedBeforeAnyConnection(t *testing.T) {
	var dials atomic.Int32
	base := countingBase(http.DefaultTransport.(*http.Transport), &dials)
	c := newClient(AllowedHosts, base)
	for _, u := range []string{
		"https://telemetry.example.com/v1/traces",
		"https://gmail.googleapis.com.evil.example/",
		"https://evil.example/?h=gmail.googleapis.com",
		"http://gmail.googleapis.com/", // plain http, even to a listed host
		"https://accounts.google.com/", // only a browser goes there
		"https://127.0.0.1/",
	} {
		req, err := http.NewRequest(http.MethodGet, u, nil)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := c.Do(req); !errors.Is(err, ErrRefused) {
			t.Errorf("%s: err = %v, want ErrRefused", u, err)
		}
	}
	if n := dials.Load(); n != 0 {
		t.Errorf("refused requests dialled %d times, want 0", n)
	}
}

func TestListedHostPasses(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	u, _ := url.Parse(srv.URL)
	var dials atomic.Int32
	c := newClient([]string{u.Hostname()}, countingBase(srv.Client().Transport.(*http.Transport), &dials))
	resp, err := c.Get(srv.URL)
	if err != nil {
		t.Fatalf("listed host refused: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Errorf("status = %d, want 200", resp.StatusCode)
	}
	if dials.Load() != 1 {
		t.Errorf("dials = %d, want 1", dials.Load())
	}
}

func TestRedirectToUnlistedHostRefused(t *testing.T) {
	var reached atomic.Bool
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reached.Store(true)
	}))
	defer target.Close()
	tu, _ := url.Parse(target.URL)
	// The listed server is 127.0.0.1; the target is the same machine under
	// a name that is not on the list.
	unlisted := "https://localhost:" + tu.Port() + "/elsewhere"

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, unlisted, http.StatusFound)
	}))
	defer srv.Close()
	u, _ := url.Parse(srv.URL)

	c := newClient([]string{u.Hostname()}, srv.Client().Transport.(*http.Transport))
	if _, err := c.Get(srv.URL); !errors.Is(err, ErrRedirect) {
		t.Errorf("err = %v, want ErrRedirect", err)
	}

	// A client that keeps the transport but drops the redirect check still
	// can't follow it: the transport refuses the unlisted hop itself.
	bare := &http.Client{Transport: c.Transport}
	if _, err := bare.Get(srv.URL); !errors.Is(err, ErrRefused) {
		t.Errorf("without CheckRedirect: err = %v, want ErrRefused", err)
	}
	if reached.Load() {
		t.Error("the redirect target was reached")
	}
}

func TestIgnoresProxy(t *testing.T) {
	if NewClient().Transport.(*transport).next.(*http.Transport).Proxy != nil {
		t.Error("egress transport honours a proxy from the environment")
	}
}

// TestNoOtherOutboundClients keeps NewClient the only way out: it fails if
// any other non-test file in the service builds a client or transport, or
// uses net/http's package-level client.
func TestNoOtherOutboundClients(t *testing.T) {
	root := filepath.Join("..", "..")
	banned := []string{
		"http.Client{",
		"http.Transport{",
		"http.DefaultClient",
		"http.DefaultTransport",
		"http.Get(",
		"http.Head(",
		"http.Post(",
		"http.PostForm(",
		"net.Dial",
		"tls.Dial",
		"net.Dialer{",
	}
	self, _ := filepath.Abs("egress.go")
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		if abs, _ := filepath.Abs(path); abs == self {
			return nil
		}
		src, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, b := range banned {
			if strings.Contains(string(src), b) {
				t.Errorf("%s uses %s: build outbound clients with egress.NewClient", path, b)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
