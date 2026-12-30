package main

import (
	"context"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestMediaTransaction(t *testing.T) {
	film := filmDocument{path: t.TempDir()}
	root, err := os.OpenRoot(film.path)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	film.root = root
	if err = root.Mkdir("Media", 0700); err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(t.TempDir(), "file with spaces")
	if err = os.WriteFile(source, []byte("new"), 0600); err != nil {
		t.Fatal(err)
	}
	uri := (&url.URL{Scheme: "file", Path: source}).String()
	stamp := func(path string) *mediaStamp {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return &mediaStamp{Bytes: info.Size(), Modified: info.ModTime().Sub(time.Date(2001, 1, 1, 0, 0, 0, 0, time.UTC)).Seconds()}
	}
	old := func(path string) *mediaStamp {
		if err := root.WriteFile(path, []byte("original"), 0600); err != nil {
			t.Fatal(err)
		}
		return stamp(filepath.Join(film.path, path))
	}
	files := []stagedFile{
		{Path: "Media/new", Source: uri, Staged: stamp(source)},
		{Path: "Media/replace", Source: uri, Previous: old("Media/replace"), Staged: stamp(source)},
		{Path: "Media/remove", Source: uri, Previous: old("Media/remove"), Removed: true},
	}
	check := func(path, want string) {
		data, err := root.ReadFile(path)
		if want == "" && errors.Is(err, os.ErrNotExist) {
			return
		}
		if err != nil || string(data) != want {
			t.Fatalf("%s = %q (%v), want %q", path, data, err, want)
		}
	}
	commitErr := errors.New("document save failed")
	err = film.promote(t.Context(), files, func() error {
		check("Media/new", "new")
		check("Media/replace", "new")
		check("Media/remove", "")
		return commitErr
	})
	if !errors.Is(err, commitErr) {
		t.Fatal("expected document save failure", err)
	}
	check("Media/new", "")
	check("Media/replace", "original")
	check("Media/remove", "original")
	// Reusing the original stamps must work after rollback.
	if err = film.promote(t.Context(), files, film.commit); err != nil {
		t.Fatal(err)
	}
	check("Media/remove", "")
	check("Media/replace", "new")
	check("Media/new", "new")
	if err = root.Symlink("..", "Media/alias"); err != nil {
		t.Fatal(err)
	}
	for _, file := range []stagedFile{
		{Path: "Media/alias/outside", Source: uri},
		{Path: "Media/other", Source: uri, Staged: &mediaStamp{Bytes: 99}},
		{Path: "Media/other", Source: "file://server/share"},
		{Path: "Media/new", Source: uri},
		{Path: "Portable.json", Source: uri},
		{Path: "Remotion/project/src/Composition.tsx", Source: uri},
	} {
		if err = film.promote(t.Context(), []stagedFile{file}, film.commit); err == nil {
			t.Fatalf("unexpected success for %s", file.Path)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err = film.promote(ctx, []stagedFile{{Path: "Media/canceled", Source: uri}}, film.commit); !errors.Is(err, context.Canceled) {
		t.Fatal("expected cancellation", err)
	}
	check("Media/canceled", "")
	if dirs, err := filepath.Glob(filepath.Join(film.path, ".import-*")); err != nil || len(dirs) > 0 || film.library.Revision != 1 {
		t.Fatalf("residual staging %v (%v), revision %d", dirs, err, film.library.Revision)
	}
}
