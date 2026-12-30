package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestExportOptions(t *testing.T) {
	for _, tc := range []struct {
		raw                               string
		width, height                     int
		container, video, audio, captions string
	}{
		{"", 1080, 1920, "mp4", "h264", "aac", "burnIn"},
		{`{"video":"hevc","container":"mov","resolution":"p720","captions":"sidecar"}`, 720, 1280, "mov", "hevc", "", "sidecar"},
		{`{"video":"h264","container":"m4a","resolution":"p480"}`, 480, 854, "mp4", "h264", "", "burnIn"},
		{`{"audio":"aac","container":"mp4","resolution":"p480"}`, 1080, 1920, "m4a", "", "aac", "none"},
	} {
		p := params{}
		if tc.raw != "" {
			p["options"] = json.RawMessage(tc.raw)
		}
		cut := timeline{Width: 1080, Height: 1920}
		opt, err := exportOptions(p, &cut)
		if err != nil || opt.Video != tc.video || opt.Audio != tc.audio || opt.Container != tc.container || opt.Captions != tc.captions ||
			cut.Width != tc.width || cut.Height != tc.height {
			t.Fatalf("options %s: got %+v, %dx%d, err %v", tc.raw, opt, cut.Width, cut.Height, err)
		}
	}
}

func TestCaptionBurnIn(t *testing.T) {
	path := filepath.Join(t.TempDir(), "captions.ass")
	cut := timeline{Width: 320, Height: 180}
	c := cue{Start: 100, End: 500, Text: "Hello, world!", Translations: map[string]string{"fr": "Salut : toi !"}}
	sub := subtitleClip{item: &footage{Cues: []cue{c}}, clip: clip{Start: 1, Duration: 1, Reversed: true,
		Text:     json.RawMessage(`{"colorHex":"#123456","verticalPosition":0.5,"fontSize":0.1}`),
		Captions: &captionOptions{Languages: []string{"", "de", "fr"}, StripsPunctuation: true}}}
	if got := sub.clip.Captions.lines(c); got != "Hello world\nSalut : toi" {
		t.Fatalf("unexpected lines %q", got)
	}
	for i, tc := range []struct {
		request  captionRequest
		expected string
	}{
		{captionRequest{}, `Hello world\NSalut : toi`},
		{captionRequest{BurnInLanguage: "fr"}, "Salut : toi"},
		{captionRequest{BurnInLanguage: "fr", BurnInBilingual: true}, `Hello world\NSalut : toi`},
	} {
		if i > 0 {
			sub.clip.Captions.Languages = []string{""}
		}
		active, err := burnCaptions(path, cut, []subtitleClip{sub}, tc.request, "")
		if err != nil || !active {
			t.Fatal(active, err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		script := string(data)
		if !strings.Contains(script, "18.000,&H00563412") || !strings.Contains(script, "0:00:01.50,0:00:01.90") ||
			!strings.HasSuffix(script, `{\pos(160.00,90.00)}`+tc.expected+"\n") {
			t.Fatal(script)
		}
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
	}
}

func TestCaptionEscaping(t *testing.T) {
	for _, raw := range []string{`{"fontName":"Font\n[Events]"}`, `{"fontName":"A,0"}`, `{"colorHex":"#123"}`, `{"fontSize":-1}`} {
		if _, err := (clip{Text: json.RawMessage(raw)}).captionStyle(); err == nil {
			t.Errorf("accepted %s", raw)
		}
	}
	if !strings.Contains(escapeASS.Replace("line\r\n{\\pos(1,1)}"), `line\N\{`) {
		t.Fatal("unsafe ASS text")
	}
	var data strings.Builder
	if err := writeCaptions(&data, []cue{{Start: 2, End: 1001, Text: "A\r\nB <C> & D"}}, "vtt"); err != nil {
		t.Fatal(err)
	}
	if data.String() != "WEBVTT\n\n1\n00:00:00.002 --> 00:00:01.001\nA B &lt;C&gt; &amp; D\n\n" {
		t.Fatal(data.String())
	}
}
