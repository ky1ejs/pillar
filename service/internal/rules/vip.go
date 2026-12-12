package rules

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"net/mail"
	"os"
	"regexp"
	"strings"
	"sync"
	"time"
)

// maxVIPBytes bounds the VIP file, as homelab's keep list is bounded.
const maxVIPBytes = 64 << 10

// plainAddrRe is what an address must look like to go into a Gmail search.
// Anything else (quotes, spaces, brackets, braces) could change
// a search around it. Copied from homelab's gmail-mcp labeller.
var plainAddrRe = regexp.MustCompile(`^[a-z0-9._%+=-]{1,64}@[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63})+$`)

// domainRe is a list item naming a whole domain, such as @example.com.
var domainRe = regexp.MustCompile(`^@[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63})+$`)

// isBareAddress reports whether item is one address alone, as net/mail
// parses it, such as pat.o'brien@example.com, with no display name.
func isBareAddress(item string) bool {
	a, err := mail.ParseAddress(item)
	return err == nil && a.Name == "" && strings.ToLower(a.Address) == item
}

// senderList is a set of senders: whole addresses, and domains that cover
// their subdomains too.
type senderList struct {
	addrs   map[string]bool
	domains []string
}

func (l senderList) has(addr string) bool {
	if l.addrs[addr] {
		return true
	}
	_, domain, ok := strings.Cut(addr, "@")
	if !ok {
		return false
	}
	for _, d := range l.domains {
		if domain == d || strings.HasSuffix(domain, "."+d) {
			return true
		}
	}
	return false
}

func (l senderList) size() int { return len(l.addrs) + len(l.domains) }

// parseList reads a list in Keep.md's format, as homelab's gmail-mcp parses
// its keep list: only Markdown list items count ("- ", "* " or "+ "), each
// holding one address or one @domain, matched without regard to case. An
// address is anything net/mail reads as one bare address, so one with an
// apostrophe can be listed too. Any
// other line is prose and is passed over. ignored counts the list items that
// are neither, so a typo shows in the log.
func parseList(r io.Reader) (l senderList, ignored int, err error) {
	l.addrs = map[string]bool{}
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 4096), maxVIPBytes)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		item, isItem := "", false
		for _, mark := range []string{"- ", "* ", "+ "} {
			if rest, ok := strings.CutPrefix(line, mark); ok {
				item, isItem = strings.ToLower(strings.TrimSpace(rest)), true
				break
			}
		}
		if !isItem {
			continue
		}
		switch {
		case domainRe.MatchString(item):
			l.domains = append(l.domains, item[1:])
		case isBareAddress(item):
			l.addrs[item] = true
		default:
			ignored++
		}
	}
	return l, ignored, sc.Err()
}

// VIPList is the VIP senders (DR rule 1), read from a file in Keep.md's
// format (FOUNDING.md, D8). Each lookup checks the file's size and
// modification time and reads it again when either has changed, so an edit
// takes effect on the next message with no restart. A missing file is an
// empty list, logged once until the file appears; an unreadable one is an
// empty list too, logged once per change to the file.
type VIPList struct {
	path string
	log  *slog.Logger

	mu    sync.Mutex
	state fileState
	list  senderList
}

// fileState is what decides whether the file has changed.
type fileState struct {
	exists  bool
	size    int64
	modTime time.Time
	err     string
}

// NewVIPList returns the list held in the file at path.
func NewVIPList(path string, log *slog.Logger) *VIPList {
	// The first lookup always reads: no file state equals this one.
	return &VIPList{path: path, log: log, state: fileState{err: "not read yet"}}
}

// Has reports whether addr, lower-cased, is on the list.
func (v *VIPList) Has(addr string) bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	v.refresh()
	return v.list.has(addr)
}

// refresh reads the file again if it has changed. v.mu is held.
func (v *VIPList) refresh() {
	var st fileState
	fi, err := os.Stat(v.path)
	switch {
	case errors.Is(err, fs.ErrNotExist):
	case err != nil:
		st.err = err.Error()
	default:
		st = fileState{exists: true, size: fi.Size(), modTime: fi.ModTime()}
	}
	if st == v.state {
		return
	}
	v.state = st
	v.list = senderList{}
	switch {
	case st.err != "":
		v.log.Error("could not read the VIP list; no sender is a VIP until it can be", "err", st.err)
		return
	case !st.exists:
		v.log.Warn("there is no VIP list; no sender is a VIP until one is made", "path", v.path)
		return
	}
	l, ignored, err := readList(v.path, fi)
	if err != nil {
		v.log.Error("could not read the VIP list; no sender is a VIP until it can be", "err", err)
		return
	}
	v.list = l
	v.log.Info("read the VIP list", "entries", l.size())
	if ignored > 0 {
		v.log.Warn("some list items in the VIP list are not an address or an @domain, so they match no sender", "items", ignored)
	}
}

func readList(path string, fi fs.FileInfo) (senderList, int, error) {
	if !fi.Mode().IsRegular() {
		return senderList{}, 0, fmt.Errorf("the VIP list %s is not a plain file", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return senderList{}, 0, err
	}
	defer f.Close()
	body, err := io.ReadAll(io.LimitReader(f, maxVIPBytes+1))
	if err != nil {
		return senderList{}, 0, err
	}
	if len(body) > maxVIPBytes {
		return senderList{}, 0, fmt.Errorf("the VIP list is over %d KiB", maxVIPBytes>>10)
	}
	return parseList(strings.NewReader(string(body)))
}
