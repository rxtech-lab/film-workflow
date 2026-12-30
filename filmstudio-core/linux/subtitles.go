package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"regexp"
	"slices"
	"strings"
)

type captionRequest struct {
	BurnInLanguage  string
	BurnInBilingual bool
	SavesFiles      bool
	FileLanguages   []string
	SidecarFormat   string
	TrackLanguages  []string
}

func validLanguages(codes []string) bool {
	if len(codes) > 64 {
		return false
	}
	for _, code := range codes {
		if code != "" && (len(code) > 64 || !languagePattern.MatchString(code)) {
			return false
		}
	}
	return true
}

// Match the Mac renderer's fallback to the original when none of the
// requested translations exist on the sequence.
func (r *captionRequest) narrow(clips []subtitleClip) {
	available := map[string]bool{"": true}
	for _, sub := range clips {
		for _, cue := range sub.item.Cues {
			for code, text := range cue.Translations {
				if text != "" {
					available[code] = true
				}
			}
		}
	}
	narrow := func(codes []string) []string {
		var result []string
		for _, code := range codes {
			if available[code] && !slices.Contains(result, code) {
				result = append(result, code)
			}
		}
		if len(result) == 0 {
			return []string{""}
		}
		return result
	}
	if !available[r.BurnInLanguage] {
		r.BurnInLanguage = ""
	}
	r.TrackLanguages = narrow(r.TrackLanguages)
	r.FileLanguages = narrow(r.FileLanguages)
}

var flattenCaption = strings.NewReplacer("\r\n", " ", "\r", " ", "\n", " ")
var escapeVTT = strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;")

func writeCaptions(w io.Writer, cues []cue, format string) error {
	out := bufio.NewWriter(w)
	newline, fraction := "\r\n", ","
	if format == "vtt" {
		newline, fraction = "\n", "."
		fmt.Fprint(out, "WEBVTT\n\n")
	}
	stamp := func(ms int64) string {
		return fmt.Sprintf("%02d:%02d:%02d%s%03d", ms/3600000, ms/60000%60, ms/1000%60, fraction, ms%1000)
	}
	for i, c := range cues {
		if format == "txt" {
			fmt.Fprintln(out, c.Text)
			continue
		}
		text := strings.TrimSpace(flattenCaption.Replace(c.Text))
		if format == "vtt" {
			text = escapeVTT.Replace(text)
		}
		fmt.Fprintf(out, "%d%s%s --> %s%s%s%s%s", i+1, newline, stamp(c.Start), stamp(c.End), newline, text, newline, newline)
	}
	return out.Flush()
}

// The portable transcript has segment timings, without word or speaker annotations.
func (item *footage) writeTranscript(w io.Writer) error {
	languages := []string{}
	segments := make([]object, 0, len(item.Cues))
	for _, c := range item.Cues {
		translations := c.Translations
		if translations == nil {
			translations = map[string]string{}
		}
		for code := range translations {
			languages = append(languages, code)
		}
		segments = append(segments, object{"startMs": c.Start, "endMs": c.End, "text": c.Text, "translations": translations,
			"speaker": "", "isEstimatedTiming": false, "words": []object{}})
	}
	slices.Sort(languages)
	encoder := json.NewEncoder(w)
	encoder.SetIndent("", "  ")
	encoder.SetEscapeHTML(false)
	return encoder.Encode(object{"name": item.Name, "durationMs": int64(math.Round(item.Duration * 1000)),
		"alignmentQuality": "none", "sourceLanguage": "", "version": 1, "translationLanguages": slices.Compact(languages), "speakers": []string{}, "segments": segments})
}

type subtitleClip struct {
	item *footage
	clip clip
}

type textStyle struct {
	FontName, ColorHex, BackgroundHex, StrokeHex, Alignment    string
	FontSize, BackgroundOpacity, VerticalPosition, StrokeWidth float64
	Bold, Italic                                               bool
}

func (c clip) captionStyle() (textStyle, error) {
	style := textStyle{FontName: "Helvetica Neue", FontSize: 0.05, ColorHex: "#FFFFFF", BackgroundHex: "#000000",
		BackgroundOpacity: 0.6, VerticalPosition: 0.9, Bold: true, Alignment: "center", StrokeHex: "#000000"}
	if len(c.Text) > 0 && json.Unmarshal(c.Text, &style) != nil ||
		!backgroundColor.MatchString(style.ColorHex) || !backgroundColor.MatchString(style.BackgroundHex) || !backgroundColor.MatchString(style.StrokeHex) ||
		style.FontName == "" || len(style.FontName) > 256 || strings.ContainsAny(style.FontName, ",\n\r\x00") ||
		style.FontSize <= 0 || style.FontSize > 1 || style.BackgroundOpacity < 0 || style.BackgroundOpacity > 1 ||
		style.VerticalPosition < 0 || style.VerticalPosition > 1 || style.StrokeWidth < 0 || style.StrokeWidth > 1 ||
		!slices.Contains([]string{"leading", "center", "trailing"}, style.Alignment) {
		return style, invalid("Invalid caption text style")
	}
	return style, nil
}

var captionSeparators = regexp.MustCompile(`[^\p{L}\p{N}\p{M}:：]+`)

func (options captionOptions) lines(c cue) string {
	var lines []string
	for _, code := range options.Languages {
		text := c.Text
		if code != "" && c.Translations[code] != "" {
			text = c.Translations[code]
		}
		if options.StripsPunctuation {
			text = strings.TrimSpace(captionSeparators.ReplaceAllString(text, " "))
		}
		if text != "" && (len(lines) == 0 || lines[len(lines)-1] != text) {
			lines = append(lines, text)
		}
	}
	return strings.Join(lines, "\n")
}

// ASS uses inverse alpha and BGR. The color was checked by captionStyle.
func assColor(rgb string, opacity float64) string {
	return fmt.Sprintf("&H%02X%s%s%s", int(math.Round(255*(1-opacity))), rgb[5:7], rgb[3:5], rgb[1:3])
}

func assTime(cs int64) string {
	return fmt.Sprintf("%d:%02d:%02d.%02d", cs/360000, cs/6000%60, cs/100%60, cs%100)
}

// Keep caption text out of override blocks. A zero-width space prevents
// a literal backslash followed by N, n or h from becoming an ASS escape.
var escapeASS = strings.NewReplacer("\\", "\\\u200b", "{", `\{`, "}", `\}`, "\r\n", `\N`, "\n", `\N`, "\r", `\N`, "\x00", "")

func burnCaptions(path string, t timeline, clips []subtitleClip, request captionRequest, language string) (bool, error) {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return false, err
	}
	out := bufio.NewWriter(file)
	fmt.Fprintf(out, "[Script Info]\nScriptType: v4.00+\nPlayResX: %d\nPlayResY: %d\nScaledBorderAndShadow: yes\n", t.Width, t.Height)
	fmt.Fprint(out, `[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
`)
	flag := func(on bool) int {
		if on {
			return -1
		}
		return 0
	}
	type layout struct{ x, vertical, size float64 }
	positions := make([]layout, len(clips))
	margin := float64(t.Width) * 0.075
	for i, sub := range clips {
		style, err := sub.clip.captionStyle()
		if err != nil {
			file.Close()
			return false, err
		}
		size := max(8, style.FontSize*float64(t.Height))
		padding := size * 0.35
		opacity := uniformValue(sub.clip.Opacity)
		// libass border style 4 draws a box around the whole block and
		// retains a separate glyph outline, including on bilingual cues.
		align, x := 5, float64(t.Width)/2
		switch style.Alignment {
		case "leading":
			align, x = 4, margin+padding
		case "trailing":
			align, x = 6, float64(t.Width)-margin-padding
		}
		positions[i] = layout{x, style.VerticalPosition, size}
		fmt.Fprintf(out, "Style: c%d,%s,%.3f,%s,&H00000000,%s,%s,%d,%d,0,0,100,100,0,0,4,%.3f,%.3f,%d,%.0f,%.0f,0,1\n",
			i, style.FontName, size, assColor(style.ColorHex, opacity), assColor(style.StrokeHex, opacity),
			assColor(style.BackgroundHex, opacity*style.BackgroundOpacity), flag(style.Bold), flag(style.Italic),
			size*style.StrokeWidth, padding, align, margin, margin)
	}
	fmt.Fprint(out, "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n")
	active := false
	for i, sub := range clips {
		var options captionOptions
		if sub.clip.Captions != nil {
			options = *sub.clip.Captions
		}
		if len(options.Languages) == 0 || (len(options.Languages) == 1 && options.Languages[0] == "") {
			options.Languages = []string{language}
		}
		if request.BurnInLanguage != "" {
			options.Languages = []string{request.BurnInLanguage}
			if request.BurnInBilingual {
				options.Languages = []string{"", request.BurnInLanguage}
			}
		}
		for _, c := range clipCues(sub.item.Cues, sub.clip) {
			text := options.lines(c)
			if text == "" {
				continue
			}
			start := (c.Start + 5) / 10
			end := max(start+1, (c.End+5)/10)
			// Apple's vertical position spans the space left after laying out
			// the box. Approximate the font's line height including leading.
			pos := positions[i]
			lines := 1 + strings.Count(text, "\n")
			height := float64(t.Height)
			box := min(height, math.Ceil(1.2*pos.size*float64(lines))+0.7*pos.size)
			y := (height-box)*pos.vertical + box/2
			fmt.Fprintf(out, "Dialogue: %d,%s,%s,c%d,,0,0,0,,{\\pos(%.2f,%.2f)}%s\n", i, assTime(start), assTime(end), i, pos.x, y, escapeASS.Replace(text))
			active = true
		}
	}
	return active, errors.Join(out.Flush(), file.Close())
}
