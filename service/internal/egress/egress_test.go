package egress

import (
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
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

// TestSpeaksHTTP2 is for APNs, which answers only HTTP/2. The production
// base, a clone of net/http's default transport, negotiates it over TLS
// (ForceAttemptHTTP2); here the same clone trusts the test server's
// certificate and nothing else changes.
func TestSpeaksHTTP2(t *testing.T) {
	if !NewClient().Transport.(*transport).next.(*http.Transport).ForceAttemptHTTP2 {
		t.Fatal("the egress transport does not attempt HTTP/2")
	}
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			w.WriteHeader(http.StatusHTTPVersionNotSupported)
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	base := http.DefaultTransport.(*http.Transport).Clone()
	base.TLSClientConfig = srv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	u, _ := url.Parse(srv.URL)
	resp, err := newClient([]string{u.Hostname()}, base).Get(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != http.StatusOK {
		t.Errorf("got HTTP/%d %d, want HTTP/2 200", resp.ProtoMajor, resp.StatusCode)
	}
}

func TestIgnoresProxy(t *testing.T) {
	if NewClient().Transport.(*transport).next.(*http.Transport).Proxy != nil {
		t.Error("egress transport honours a proxy from the environment")
	}
}

// outboundLeaks parses one Go file and lists each way it could reach the
// network without NewClient: an http.Client or http.Transport value (a
// literal, new(...), or a non-pointer var or field), net/http's package-level
// client, or a direct dial, whatever name the package is imported under.
func outboundLeaks(name string, src []byte) ([]string, error) {
	f, err := parser.ParseFile(token.NewFileSet(), name, src, 0)
	if err != nil {
		return nil, err
	}
	banned := map[string]map[string]bool{
		"net/http":   {"Client": true, "Transport": true, "DefaultClient": true, "DefaultTransport": true, "Get": true, "Head": true, "Post": true, "PostForm": true},
		"net":        {"Dial": true, "DialTimeout": true, "DialTCP": true, "DialUDP": true, "DialIP": true, "DialUnix": true, "Dialer": true, "ListenPacket": true, "ListenUDP": true, "ListenIP": true, "ListenUnixgram": true},
		"crypto/tls": {"Dial": true, "DialWithDialer": true, "Dialer": true},
	}
	// Standard-library packages that dial for themselves; the service has no
	// reason to import them at all.
	deniedImports := map[string]bool{"net/smtp": true, "net/rpc": true, "net/rpc/jsonrpc": true, "log/syslog": true, "net/http/httputil": true}
	names := map[string]string{} // local import name -> path
	var leaks []string
	for _, imp := range f.Imports {
		p, _ := strconv.Unquote(imp.Path.Value)
		if deniedImports[p] {
			leaks = append(leaks, "import of "+p)
		}
		if banned[p] == nil {
			continue
		}
		local := path.Base(p)
		if imp.Name != nil {
			local = imp.Name.Name
		}
		if local == "." {
			leaks = append(leaks, "dot import of "+p)
		}
		names[local] = p
	}
	pointee := map[ast.Node]bool{} // *http.Client and *http.Transport are fine
	ast.Inspect(f, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.StarExpr:
			pointee[n.X] = true
		case *ast.SelectorExpr:
			id, ok := n.X.(*ast.Ident)
			if !ok || !banned[names[id.Name]][n.Sel.Name] || pointee[n] {
				return true
			}
			leaks = append(leaks, names[id.Name]+"."+n.Sel.Name)
		}
		return true
	})
	return leaks, nil
}

func TestOutboundLeaksCatchesBypasses(t *testing.T) {
	src := `package leak
import (
	"time"
	h "net/http"
	"net"
	"net/smtp"
)
type s struct{ c h.Client }
func e() { net.ListenPacket("udp", ":0"); smtp.SendMail("smtp.example.com:587", nil, "", nil, nil) }
func a() { var c h.Client; c.Get("https://example.com") }
func b() { new(h.Client).Get("https://example.com") }
func c() { _ = &h.Transport{}; h.Get("https://example.com") }
func d() { net.Dial("tcp", "example.com:443") }
func ok(c *h.Client, t *h.Transport) { _ = c.Transport.(*h.Transport) }
`
	leaks, err := outboundLeaks("leak.go", []byte(src))
	if err != nil {
		t.Fatal(err)
	}
	if len(leaks) != 8 {
		t.Errorf("leaks = %v, want 8: smtp import, field, ListenPacket, var, new, literal, Get, Dial, and none from ok", leaks)
	}
}

// TestNoOtherOutboundClients keeps NewClient the only way out: it fails if
// any other non-test file in the service has an outboundLeaks finding.
func TestNoOtherOutboundClients(t *testing.T) {
	root := filepath.Join("..", "..")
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
		leaks, err := outboundLeaks(path, src)
		for _, l := range leaks {
			t.Errorf("%s uses %s: build outbound clients with egress.NewClient", path, l)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}

// NewClientTimeout changes the timeout alone: the allow list, the redirect
// refusal and the proxy-free transport stay, and NewClient keeps 30 seconds.
func TestNewClientTimeoutChangesOnlyTheTimeout(t *testing.T) {
	c := NewClientTimeout(5 * time.Minute)
	if c.Timeout != 5*time.Minute || NewClient().Timeout != Timeout || Timeout != 30*time.Second {
		t.Fatalf("timeouts = %v and %v", c.Timeout, NewClient().Timeout)
	}
	req, _ := http.NewRequest(http.MethodGet, "https://telemetry.example.com/", nil)
	if _, err := c.Do(req); !errors.Is(err, ErrRefused) {
		t.Errorf("err = %v, want ErrRefused", err)
	}
	if c.CheckRedirect == nil {
		t.Error("redirects are not refused")
	}
	if tr, ok := c.Transport.(*transport); !ok || tr.next.(*http.Transport).Proxy != nil {
		t.Error("the transport isn't the egress one, or uses a proxy")
	}
}
