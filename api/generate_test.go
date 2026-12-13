package api

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// TestGenerateCheck runs scripts/generate-api --check go on a copy of the repo's
// API files: it passes on the files as committed, and fails, naming the stale
// file, when the document changes without a regeneration or when a generated
// file is left that the generator no longer writes.
func TestGenerateCheck(t *testing.T) {
	root, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}

	// A copy of what the script reads and checks, at the same paths.
	copyRepo := func(t *testing.T) string {
		t.Helper()
		dir := t.TempDir()
		files := []string{"scripts/generate-api", "api/go.mod", "api/go.sum", "api/openapi.yaml"}
		for _, pattern := range []string{"api/go/*.yaml", "service/internal/server/*.gen.go"} {
			matches, err := filepath.Glob(filepath.Join(root, pattern))
			if err != nil || len(matches) == 0 {
				t.Fatalf("%s: %v, %d files", pattern, err, len(matches))
			}
			for _, m := range matches {
				rel, _ := filepath.Rel(root, m)
				files = append(files, rel)
			}
		}
		for _, f := range files {
			data, err := os.ReadFile(filepath.Join(root, f))
			if err != nil {
				t.Fatal(err)
			}
			info, err := os.Stat(filepath.Join(root, f))
			if err != nil {
				t.Fatal(err)
			}
			dst := filepath.Join(dir, f)
			if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(dst, data, info.Mode().Perm()); err != nil {
				t.Fatal(err)
			}
		}
		return dir
	}
	check := func(t *testing.T, dir string) (int, string) {
		t.Helper()
		cmd := exec.Command(filepath.Join(dir, "scripts/generate-api"), "--check", "go")
		var out bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &out
		err := cmd.Run()
		if exit, ok := err.(*exec.ExitError); ok {
			return exit.ExitCode(), out.String()
		} else if err != nil {
			t.Fatal(err)
		}
		return 0, out.String()
	}

	t.Run("current", func(t *testing.T) {
		if code, out := check(t, copyRepo(t)); code != 0 {
			t.Errorf("exit %d on the committed files:\n%s", code, out)
		}
	})

	t.Run("document changed", func(t *testing.T) {
		dir := copyRepo(t)
		spec := filepath.Join(dir, "api/openapi.yaml")
		data, err := os.ReadFile(spec)
		if err != nil {
			t.Fatal(err)
		}
		// A new field on the health body.
		const anchor = "        uptime_seconds:\n"
		if !bytes.Contains(data, []byte(anchor)) {
			t.Fatalf("openapi.yaml has no %q to change", anchor)
		}
		data = bytes.Replace(data, []byte(anchor), []byte("        commit:\n          type: string\n"+anchor), 1)
		if err := os.WriteFile(spec, data, 0o644); err != nil {
			t.Fatal(err)
		}
		code, out := check(t, dir)
		if code != 1 || !strings.Contains(out, "service/internal/server/models.gen.go") {
			t.Errorf("exit %d, want 1 naming models.gen.go:\n%s", code, out)
		}
		if strings.Contains(out, "server.gen.go") {
			t.Errorf("named server.gen.go, which the change doesn't touch:\n%s", out)
		}
	})

	t.Run("file no longer generated", func(t *testing.T) {
		dir := copyRepo(t)
		left := filepath.Join(dir, "service/internal/server/old.gen.go")
		if err := os.WriteFile(left, []byte("package server\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		code, out := check(t, dir)
		if code != 1 || !strings.Contains(out, "service/internal/server/old.gen.go") {
			t.Errorf("exit %d, want 1 naming old.gen.go:\n%s", code, out)
		}
	})
}
