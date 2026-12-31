package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestExternalRenderPath(t *testing.T) {
	base := t.TempDir()
	project := filepath.Join(base, "UnusualName")
	if err := os.Mkdir(project, 0700); err != nil {
		t.Fatal(err)
	}
	alias := filepath.Join(base, "linked")
	if err := os.Symlink(project, alias); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"", project, filepath.Join(alias, "exports"), filepath.Join(base, "Other.FLOWCYCUT", "exports"), filepath.Join(base, "Other.RXFILMSTUDIO", "exports")} {
		if _, err := externalDirectory(path, project); err == nil {
			t.Errorf("accepted destination %q", path)
		}
	}
	if _, err := os.Lstat(filepath.Join(project, "exports")); !os.IsNotExist(err) {
		t.Fatal("modified the film")
	}
	dir, err := externalDirectory(filepath.Join(base, "new", "exports"), project)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "Intro-cards-3.mov"), []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"Intro:cards/3": "Intro-cards-3 2", "../secret": "Sequence", "": "Sequence", "Title": "Title"} {
		if got, err := externalStem(dir, name, "mov"); err != nil || got != want {
			t.Errorf("%q: got %q, %v", name, got, err)
		}
	}
}

func TestLegacyRenderRecord(t *testing.T) {
	var library library
	raw := `{"revision":1,"footage":{},"sequences":{"s":{"id":"s","renderVersion":1,"renders":[{"renderID":"r","version":1,"filename":"Render-1-r.mp4"}]}}}`
	if err := json.Unmarshal([]byte(raw), &library); err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(library.Sequences["s"].Renders[0].fields("s"))
	if err != nil {
		t.Fatal(err)
	}
	var fields object
	if err := json.Unmarshal(data, &fields); err != nil {
		t.Fatal(err)
	}
	if fields["filename"] != "Render-1-r.mp4" || fields["versionNumber"] != float64(1) || fields["filePath"] != nil {
		t.Fatalf("unexpected legacy render %v", fields)
	}
}

func TestRenderCommitFailure(t *testing.T) {
	root, err := os.OpenRoot(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	// A directory at the library path forces the final rename to fail.
	if err := root.Mkdir("Portable.json", 0700); err != nil {
		t.Fatal(err)
	}
	seq := &sequence{ID: newID(), Versions: 5}
	film := filmDocument{root: root, library: library{Revision: 7, Sequences: map[string]*sequence{seq.ID: seq}}}
	if _, err := film.saveRender(t.Context(), seq, 6, timeline{}, renderOptions{}, "", 1, "v006.m4a", nil); err == nil {
		t.Fatal("expected commit failure")
	}
	if seq.Versions != 5 || len(seq.Renders) != 0 || film.library.Revision != 7 {
		t.Fatal("failed render changed history")
	}
}
