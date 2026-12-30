package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
)

func TestReleaseSignature(t *testing.T) {
	pub, secret, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(pub)
	sign := func(name, version string) []byte {
		payload, _ := json.Marshal(release{Archive: name, Version: version, SHA256: strings.Repeat("1", 64)})
		data, _ := json.Marshal(object{"payload": payload, "signature": ed25519.Sign(secret, payload)})
		return data
	}
	name := releaseName() + ".tar.gz"
	good := sign(name, "1.10.0")
	for _, tc := range []struct {
		data         []byte
		current      string
		newer, valid bool
	}{
		{good, "1.9.8", true, true}, {good, "1.10.0", false, true}, {good, "1.11.0", false, true},
		{good, "1.0.0-beta", false, false}, {sign(name, "1.02.0"), "1.0.0", false, false},
		{sign("wrong.tar.gz", "1.10.0"), "1.0.0", false, false}, {good[:len(good)-4], "1.0.0", false, false},
	} {
		if _, newer, err := verifyRelease(tc.data, key, tc.current); (err == nil) != tc.valid || newer != tc.newer {
			t.Fatalf("%+v: %v", tc, err)
		}
	}
	var envelope map[string][]byte
	json.Unmarshal(good, &envelope)
	for _, field := range []string{"payload", "signature"} {
		envelope[field][0] ^= 1
		data, _ := json.Marshal(envelope)
		if _, _, err := verifyRelease(data, key, "1.9.0"); err == nil {
			t.Fatal("Accepted corrupt " + field)
		}
		envelope[field][0] ^= 1
	}
}

func testArchive(t *testing.T, dir, extra string) (*os.File, release) {
	t.Helper()
	var b bytes.Buffer
	gz := gzip.NewWriter(&b)
	tw := tar.NewWriter(gz)
	files := []string{"filmstudio-core", "MotionSwift/", "MotionSwift/payload/", "MotionSwift/payload/motionswift", "MotionSwift/payload/helpers/", "MotionSwift/payload/helpers/ffmpeg", "MotionSwift/payload/helpers/ffprobe"}
	if extra != "" {
		files = append(files, extra)
	}
	for _, name := range files {
		data := []byte(fmt.Sprintf("#!/bin/sh\necho '{\"coreVersion\":\"2.0.0\",\"architecture\":%q,\"platform\":\"linux\"}'\n", runtime.GOARCH))
		h := &tar.Header{Name: name, Mode: 0755, Size: int64(len(data)), Typeflag: tar.TypeReg}
		if strings.HasSuffix(name, "/") {
			h.Typeflag, h.Size, data = tar.TypeDir, 0, nil
		}
		if name == "MotionSwift/alias" {
			h.Typeflag, h.Linkname, h.Size, data = tar.TypeSymlink, "../filmstudio-core", 0, nil
		}
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gz.Close(); err != nil {
		t.Fatal(err)
	}
	f, err := os.CreateTemp(dir, "archive")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	if _, err = f.Write(b.Bytes()); err != nil {
		t.Fatal(err)
	}
	f.Seek(0, 0)
	return f, release{Version: "2.0.0", SHA256: fmt.Sprintf("%x", sha256.Sum256(b.Bytes()))}
}

func testLauncher(t *testing.T) (dir, link, old string) {
	t.Helper()
	dir = t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "old"), 0700); err != nil {
		t.Fatal(err)
	}
	old = filepath.Join(dir, "old", "filmstudio-core")
	if err := os.WriteFile(old, []byte("previous install"), 0700); err != nil {
		t.Fatal(err)
	}
	old, _ = filepath.EvalSymlinks(old)
	link = filepath.Join(dir, "launcher")
	if err := os.Symlink(old, link); err != nil {
		t.Fatal(err)
	}
	return
}

func TestAtomicUpdate(t *testing.T) {
	dir, link, current := testLauncher(t)
	for _, bad := range []string{"../escape", "MotionSwift/alias", "filmstudio-core", "wrong-version", "digest", "busy"} {
		f, r := testArchive(t, dir, map[string]string{"../escape": "../escape", "MotionSwift/alias": "MotionSwift/alias", "filmstudio-core": "filmstudio-core"}[bad])
		if bad == "wrong-version" {
			r.Version = "2.0.1"
		}
		if bad == "digest" {
			r.SHA256 = strings.Repeat("0", 64)
		}
		var lock *os.File
		if bad == "busy" {
			var err error
			lock, err = lease(current, syscall.LOCK_SH)
			if err != nil {
				t.Fatal(err)
			}
		}
		err := installRelease(t.Context(), link, current, f, r, probeVersion)
		if lock != nil {
			lock.Close()
		}
		if err == nil || checkLauncher(link, current) != nil {
			t.Fatalf("Allowed %s", bad)
		}
		if bad == "busy" && !strings.Contains(err.Error(), "busy") {
			t.Fatal(err)
		}
		if entries, _ := filepath.Glob(filepath.Join(dir, "filmstudio-core.*")); len(entries) > 0 {
			t.Fatal("Leaked stage", entries)
		}
	}
	f, r := testArchive(t, dir, "")
	if err := installRelease(t.Context(), link, current, f, r, probeVersion); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(link); !bytes.Contains(data, []byte("2.0.0")) {
		t.Fatal("Wrong new executable")
	}
	if data, _ := os.ReadFile(current); string(data) != "previous install" {
		t.Fatal("Replaced existing install")
	}
}

func TestSignedPackage(t *testing.T) {
	// Optional integration check with actual Sparkle-signed release artifacts.
	dir := os.Getenv("FILMSTUDIO_TEST_RELEASE_DIR")
	if dir == "" {
		t.Skip("no local signed archives")
	}
	data, err := os.ReadFile(filepath.Join(dir, releaseName()+".json"))
	if err != nil {
		t.Fatal(err)
	}
	r, newer, err := verifyRelease(data, os.Getenv("FILMSTUDIO_TEST_RELEASE_PUBLIC_KEY"), "0.0.0")
	if err != nil || !newer {
		t.Fatal(err)
	}
	f, err := os.Open(filepath.Join(dir, r.Archive))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	_, link, current := testLauncher(t)
	probe := probeVersion
	// qemu-user does not translate execve of another foreign ELF without
	// binfmt_misc. Wrap only the child probe in emulated integration tests.
	if emulator := os.Getenv("FILMSTUDIO_TEST_EMULATOR"); emulator != "" {
		probe = func(ctx context.Context, candidate string) *exec.Cmd {
			return exec.CommandContext(ctx, emulator, candidate, "--version")
		}
	}
	if err := installRelease(t.Context(), link, current, f, r, probe); err != nil {
		t.Fatal(err)
	}
}

type releaseTransport func(*http.Request) (*http.Response, error)

func (f releaseTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestUpdateCommands(t *testing.T) {
	config := t.TempDir()
	t.Setenv("HOME", config)
	t.Setenv("XDG_CONFIG_HOME", config)
	pub, secret, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	originalTransport, originalKey, originalVersion := http.DefaultTransport, updatePublicKey, coreVersion
	defer func() {
		http.DefaultTransport, updatePublicKey, coreVersion = originalTransport, originalKey, originalVersion
	}()
	updatePublicKey = base64.StdEncoding.EncodeToString(pub)
	coreVersion = "1.9.0"
	payload, _ := json.Marshal(release{Archive: releaseName() + ".tar.gz", Version: "1.10.0", SHA256: strings.Repeat("0", 64)})
	data, _ := json.Marshal(object{"payload": payload, "signature": ed25519.Sign(secret, payload)})
	requests := 0
	http.DefaultTransport = releaseTransport(func(req *http.Request) (*http.Response, error) {
		requests++
		if req.URL.String() != releasesURL+"latest/download/"+releaseName()+".json" || req.Header.Get("Authorization") != "" {
			t.Fatalf("Unexpected download %s", req.URL)
		}
		return &http.Response{StatusCode: 200, Body: io.NopCloser(bytes.NewReader(data))}, nil
	})
	for _, args := range [][]string{{"check-update"}, {"update", "--check"}} {
		value, err := run(t.Context(), args, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		answer := value.(object)
		if answer["updateAvailable"] != true || answer["latestVersion"] != "1.10.0" || answer["coreVersion"] != "1.9.0" || answer["automatic"] != false {
			t.Fatal(answer)
		}
	}
	data = []byte("{}")
	if _, err := run(t.Context(), []string{"update"}, nil, nil); err == nil || !strings.Contains(err.Error(), "signature") {
		t.Fatal(err)
	}
	if requests != 3 {
		t.Fatal(requests)
	}
}
