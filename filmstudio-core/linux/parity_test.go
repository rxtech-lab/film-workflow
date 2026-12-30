package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSessionCancellation(t *testing.T) {
	for _, tc := range []struct{ method, key string }{{"$/cancelRequest", "id"}, {"notifications/cancelled", "requestId"}} {
		t.Run(tc.method, func(t *testing.T) {
			r, w := io.Pipe()
			defer r.Close()
			defer w.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			incoming := readRequests(ctx, r)
			fmt.Fprintln(w, `{"jsonrpc":"2.0","method":"sequence.render","id":9007199254740993}`)
			job := <-incoming
			defer job.finish()
			fmt.Fprintf(w, "{\"jsonrpc\":\"2.0\",\"method\":%q,\"params\":{%q:9007199254740993}}\n", tc.method, tc.key)
			<-job.ctx.Done()
			if ctx.Err() != nil || job.ctx.Err() != context.Canceled {
				t.Fatal("Cancellation missed the active request")
			}
		})
	}
}

func TestSessionBudgetAndEndpoint(t *testing.T) {
	s := newSession()
	if err := s.configureFlags(map[string]string{"max-credits": "16"}); err != nil {
		t.Fatal(err)
	}
	if err := s.configure(params{"maxCredits": json.RawMessage("100")}, true); err != nil {
		t.Fatal(err)
	}
	if err := s.configure(params{"flowcyBaseURL": json.RawMessage(`"https://example.invalid"`)}, true); err == nil {
		t.Fatal("Allowed redirect of env credentials")
	}
	if err := s.reserve("first", 16, 100); err != nil {
		t.Fatal(err)
	}
	if err := s.reserve("first", 16, 100); err != nil {
		t.Fatal("Charged twice for retry")
	}
	if err := s.reserve("second", 1, 100); err == nil {
		t.Fatal("Per-job override exceeded session budget")
	}
}

func TestDocumentEvents(t *testing.T) {
	path := filepath.Join(t.TempDir(), "film")
	requests := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize"}`,
		`{"jsonrpc":"2.0","id":2,"method":"footage.create","params":{"name":"Card","kind":"remotion"}}`,
		`{"jsonrpc":"2.0","id":3,"method":"document.snapshot"}`,
	}, "\n")
	var b bytes.Buffer
	_, err := run(t.Context(), []string{"serve", "--stdio", "--film", path, "--create"}, strings.NewReader(requests), json.NewEncoder(&b))
	if err != nil {
		t.Fatal(err)
	}
	type response struct {
		Method string
		Params struct {
			ChangedEntityIDs []string
			Revision         int
		}
		Result struct {
			ID       string
			Revision int
		}
	}
	var messages []response
	d := json.NewDecoder(&b)
	for d.More() {
		var message response
		if err := d.Decode(&message); err != nil {
			t.Fatal(err)
		}
		messages = append(messages, message)
	}
	if len(messages) != 4 || messages[1].Method != "document.changed" || len(messages[1].Params.ChangedEntityIDs) != 1 || messages[1].Params.ChangedEntityIDs[0] != messages[2].Result.ID || messages[1].Params.Revision != messages[3].Result.Revision {
		t.Fatal(messages)
	}
}

func TestTranscriptionUsesPresignedUpload(t *testing.T) {
	t.Setenv("FLOWCY_ACCESS_TOKEN", "fixture")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/upload" && r.Header.Get("Authorization") != "Bearer fixture" {
			t.Error("Missing Flowcy credentials")
		}
		switch r.URL.Path {
		case "/api/v1/transcriptions/models":
			fmt.Fprint(w, `{"models":[{"provider":"openai","modelId":"fixture","maxBytes":999999}]}`)
		case "/api/v1/transcriptions/uploads":
			fmt.Fprintf(w, `{"uploadUrl":"%s/upload?signature=test","objectKey":"file","headers":{"X-Storage":"ok"}}`, "http://"+r.Host)
		case "/upload":
			if r.Method != "PUT" || r.Header.Get("Authorization") != "" || r.Header.Get("X-Storage") != "ok" || r.URL.Query().Get("signature") != "test" || r.ContentLength <= 0 {
				t.Error("Unsafe or empty upload")
			}
			_, _ = io.Copy(io.Discard, r.Body)
		case "/api/v1/transcriptions":
			if r.Header.Get("Idempotency-Key") != "transcribe:fixture:openai:0" {
				t.Error("Missing job key")
			}
			fmt.Fprint(w, `{"key":"abc"}`)
		case "/api/v1/transcriptions/abc":
			fmt.Fprint(w, `{"status":"succeeded","segments":[{"text":"Hello","startMs":0,"endMs":300}]}`)
		default:
			t.Errorf("Unexpected request: %s", r.URL.Path)
			w.WriteHeader(404)
		}
	}))
	defer server.Close()
	path := t.TempDir()
	root, err := os.OpenRoot(path)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	item := &footage{ID: newID(), Kind: "caption", Extension: ".wav"}
	film := filmDocument{path: path, root: root, library: library{Footage: map[string]*footage{item.ID: item}}}
	if err := root.MkdirAll("Media/Imported", 0700); err != nil {
		t.Fatal(err)
	}
	audio, _ := item.mediaPath()
	if _, err := ffCommand(t.Context(), "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=duration=1", filepath.Join(path, audio)); err != nil {
		t.Fatal(err)
	}
	s := newSession()
	s.endpoint = server.URL
	out, err := s.transcribe(t.Context(), &film, item, nil, "fixture")
	if err != nil || out["segmentCount"] != 1 || item.Cues[0].Text != "Hello" {
		t.Fatalf("%v %v", out, err)
	}
}
