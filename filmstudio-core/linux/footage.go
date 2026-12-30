package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
)

type cue struct {
	Translations map[string]string `json:"translations,omitempty"`
	ID           string            `json:"segmentID"`
	Start        int64             `json:"startMs"`
	End          int64             `json:"endMs"`
	Text         string            `json:"text"`
}

type footage struct {
	CaptionVersion    string             `json:"captionVersion,omitempty"`
	Prompt            string             `json:"prompt,omitempty"`
	CompositionSource string             `json:"compositionSource,omitempty"`
	Projects          map[string]sources `json:"projects,omitempty"`
	Renders           []movieVersion     `json:"renders,omitempty"`
	ActiveTakeID      string             `json:"activeTakeID,omitempty"`
	Takes             []*footage         `json:"takes,omitempty"`

	ID        string  `json:"id"`
	Name      string  `json:"name"`
	Kind      string  `json:"kind"`
	MediaKind string  `json:"mediaKind"`
	Extension string  `json:"extension,omitempty"`
	Duration  float64 `json:"durationSeconds"`
	HasAudio  bool    `json:"hasAudio"`
	Cues      []cue   `json:"segments,omitempty"`
}

var mediaExtension = regexp.MustCompile(`^\.[a-z0-9]{1,12}$`)

const mediaFormats = "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,mpeg,mpegts,mp3,wav,flac,ogg,aac,aiff,asf,image2,png_pipe,jpeg_pipe,webp_pipe,bmp_pipe,tiff_pipe,gif"

func (item *footage) mediaPath() (string, error) {
	if !uuidPattern.MatchString(item.ID) || !mediaExtension.MatchString(item.Extension) {
		return "", invalid("Invalid stored media path")
	}
	return filepath.Join("Media", "Imported", item.ID+item.Extension), nil
}

func (item *footage) summary() object {
	out := object{"id": item.ID, "name": item.Name, "kind": item.Kind, "sourceID": item.Kind + ":" + item.ID, "durationSeconds": item.Duration}
	takes := []object{}
	for _, take := range item.Takes {
		takes = append(takes, object{"id": take.ID, "kind": take.Kind, "sourceID": take.Kind + ":" + take.ID})
	}
	out["takes"] = takes
	if item.ActiveTakeID != "" {
		out["activeTakeID"] = item.ActiveTakeID
		out["sourceID"] = item.Kind + ":" + item.ActiveTakeID
	}
	return out
}

func (f *filmDocument) edit(ctx context.Context, m method, p params) (any, error) {
	switch {
	case strings.HasPrefix(m.Name, "remotion."):
		return f.remotion(ctx, m, p)
	case strings.HasPrefix(m.Name, "sequence."):
		return f.sequenceCommand(ctx, m, p)
	case strings.HasPrefix(m.Name, "caption."):
		return f.captionCommand(m, p)
	}
	switch m.Name {
	case "footage.list":
		items := make([]object, 0, len(f.library.Footage)+len(f.library.Sequences))
		for _, item := range f.library.Footage {
			items = append(items, item.summary())
		}
		for id, s := range f.library.Sequences {
			items = append(items, object{"id": id, "name": s.Name, "kind": "sequence"})
		}
		slices.SortFunc(items, func(a, b object) int { return strings.Compare(a["id"].(string), b["id"].(string)) })
		return object{"items": items}, nil
	case "recording.import", "footage.import":
		return f.importMedia(ctx, p)
	case "footage.create":
		name := strings.TrimSpace(get(p, "name", ""))
		if name == "" {
			return nil, invalid("Expected a name")
		}
		kind := get(p, "kind", "")
		item := &footage{ID: newID(), Name: name, Kind: kind, Prompt: get(p, "prompt", "")}
		switch kind {
		case "remotion":
			item.MediaKind = "video"
			item.CompositionSource = get(p, "source", defaultComposition)
			item.Projects = map[string]sources{"": scaffold(item.CompositionSource)}
			item.Duration = compositionDuration(item.CompositionSource)
		case "sequence":
			sequence, err := f.sequenceCommand(ctx, method{Name: "sequence.create", Mutating: true}, p)
			if err != nil {
				return nil, err
			}
			id := sequence.(object)["sequenceID"].(string)
			return object{"id": id, "name": name, "kind": "sequence", "sourceID": "sequence:" + id}, nil
		case "group", "image", "music", "video", "narration":
		case "caption":
			item.MediaKind = "captions"
			if path := get(p, "path", ""); path != "" {
				file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
				if err != nil {
					return nil, err
				}
				defer file.Close()
				if info, err := file.Stat(); err != nil || !info.Mode().IsRegular() {
					return nil, invalid("Expected a regular file")
				}
				item.Extension = strings.ToLower(filepath.Ext(path))
				if err := f.copyMedia(ctx, file, item); err != nil {
					return nil, err
				}
				defer func() {
					if f.library.Footage[item.ID] == nil {
						dest, _ := item.mediaPath()
						_ = f.root.Remove(dest)
					}
				}()
				if !item.HasAudio {
					return nil, invalid("Caption input needs audio")
				}
				item.MediaKind = "captions"
			}
			var cues []cue
			if data, exists := p["segments"]; exists {
				if json.Unmarshal(data, &cues) != nil {
					return nil, invalid("Invalid caption cues")
				}
			}
			item.Cues = cues
			for i := range item.Cues {
				c := &item.Cues[i]
				if c.Start < 0 || c.End <= c.Start || c.End > 86400000 {
					return nil, invalid("Invalid caption timing")
				}
				c.ID = newID()
				item.Duration = max(item.Duration, float64(c.End)/1000)
			}
			slices.SortStableFunc(item.Cues, func(a, b cue) int { return cmpTime(a.Start, b.Start) })
		default:
			return nil, invalid("Unknown footage kind")
		}
		f.library.Footage[item.ID] = item
		if err := f.commit(); err != nil {
			delete(f.library.Footage, item.ID)
			return nil, err
		}
		return item.summary(), nil
	case "footage.update", "footage.delete":
		id := strings.ToUpper(get(p, "id", ""))
		item, s := f.library.Footage[id], f.library.Sequences[id]
		if item == nil && s == nil {
			return nil, invalid("Unknown footage")
		}
		if m.Name == "footage.update" {
			name := strings.TrimSpace(get(p, "name", ""))
			if name == "" && (p["name"] != nil || s != nil) {
				return nil, invalid("Expected a name")
			}
			if s != nil {
				s.Name = name
				return object{"id": id, "name": name, "kind": "sequence"}, f.commit()
			}
			if name != "" {
				item.Name = name
			}
			item.Prompt = get(p, "prompt", item.Prompt)
			if p["activeTakeID"] != nil {
				target := strings.ToUpper(get(p, "activeTakeID", ""))
				if !slices.ContainsFunc(item.Takes, func(t *footage) bool { return t.ID == target }) {
					return nil, invalid("Unknown take")
				}
				item.ActiveTakeID = target
			}
			return item.summary(), f.commit()
		}
		if item != nil {
			for _, seq := range f.library.Sequences {
				for _, lane := range seq.Timeline.Tracks {
					if slices.ContainsFunc(lane.Clips, func(c clip) bool {
						src, _ := f.source(c.Source.ID)
						return src == item || slices.Contains(item.Takes, src)
					}) {
						return nil, invalid("Remove timeline references first")
					}
				}
			}
		}
		delete(f.library.Footage, id)
		delete(f.library.Sequences, id)
		if err := f.commit(); err != nil {
			return nil, err
		}
		if item != nil && item.Kind == "imported" {
			if media, err := item.mediaPath(); err == nil {
				_ = f.root.Remove(media)
			}
		}
		return object{"deleted": id}, nil
	}
	return nil, &rpcError{Code: -32601, Message: "method.notFound"}
}

func cmpTime(a, b int64) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

func (f *filmDocument) importMedia(ctx context.Context, p params) (object, error) {
	path, err := filepath.Abs(get(p, "path", ""))
	if err != nil {
		return nil, err
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, invalid("Expected a regular media file")
	}
	item := &footage{ID: newID(), Kind: "imported", Extension: strings.ToLower(filepath.Ext(path)), Name: get(p, "name", strings.TrimSuffix(filepath.Base(path), filepath.Ext(path)))}
	if !mediaExtension.MatchString(item.Extension) {
		return nil, invalid("Expected a supported media extension")
	}
	if err := f.copyMedia(ctx, file, item); err != nil {
		return nil, err
	}
	f.library.Footage[item.ID] = item
	if err := f.commit(); err != nil {
		dest, _ := item.mediaPath()
		_ = f.root.Remove(dest)
		return nil, err
	}
	return item.summary(), nil
}

func (f *filmDocument) copyMedia(ctx context.Context, file io.Reader, item *footage) error {
	if err := f.root.MkdirAll("Media/Imported", 0700); err != nil {
		return err
	}
	dest, err := item.mediaPath()
	if err != nil {
		return err
	}
	// Publish media only after a complete copy and probe. An interrupted
	// transfer must never occupy the durable take ID with partial data.
	tmp := filepath.Join("Media", "Imported", ".copy-"+newID()+item.Extension)
	output, err := f.root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer f.root.Remove(tmp)
	_, err = io.Copy(output, file)
	if err == nil {
		err = output.Sync()
	}
	if err = errors.Join(err, output.Close()); err != nil {
		return err
	}
	if err := item.probe(ctx, filepath.Join(f.path, tmp)); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return f.root.Link(tmp, dest)
}

func (item *footage) probe(ctx context.Context, path string) error {
	data, err := ffCommand(ctx, "ffprobe", "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", mediaFormats,
		"-show_entries", "stream=codec_type,duration:stream_disposition=attached_pic:format=duration,format_name", "-of", "json", path)
	if err != nil {
		return err
	}
	var parsed struct {
		Streams []struct {
			Kind        string `json:"codec_type"`
			Duration    string `json:"duration"`
			Disposition struct {
				Attached int `json:"attached_pic"`
			} `json:"disposition"`
		} `json:"streams"`
		Format struct {
			Name     string `json:"format_name"`
			Duration string `json:"duration"`
		} `json:"format"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		return err
	}
	video := false
	for _, s := range parsed.Streams {
		if s.Kind == "video" && s.Disposition.Attached == 0 {
			video = true
		}
		if s.Kind == "audio" {
			item.HasAudio = true
		}
		if duration, err := strconv.ParseFloat(s.Duration, 64); err == nil && durationValid(duration) {
			item.Duration = max(duration, item.Duration)
		}
	}
	if duration, err := strconv.ParseFloat(parsed.Format.Duration, 64); err == nil && durationValid(duration) {
		item.Duration = max(duration, item.Duration)
	}
	switch {
	case video && !item.HasAudio && (strings.HasSuffix(parsed.Format.Name, "_pipe") || parsed.Format.Name == "image2"):
		item.MediaKind = "image"
		item.Duration = 5
	case video:
		item.MediaKind = "video"
	case item.HasAudio:
		item.MediaKind = "audio"
	default:
		return invalid("No supported media streams")
	}
	if item.Duration <= timeTolerance {
		return invalid("Unable to determine media duration")
	}
	return nil
}

func (f *filmDocument) captionCommand(m method, p params) (any, error) {
	language := get(p, "language", "")
	item := f.library.Footage[strings.ToUpper(get(p, "captionID", ""))]
	if item == nil || item.Kind != "caption" {
		return nil, invalid("Unknown caption")
	}
	switch m.Name {
	case "caption.listSegments":
		cues := item.localized(language)
		if cues == nil {
			cues = []cue{}
		}
		return object{"segments": cues}, nil
	case "caption.updateSegment":
		for i := range item.Cues {
			if !strings.EqualFold(item.Cues[i].ID, get(p, "segmentID", "")) {
				continue
			}
			if language == "" {
				item.Cues[i].Text = get(p, "text", "")
			} else {
				if item.Cues[i].Translations == nil {
					item.Cues[i].Translations = map[string]string{}
				}
				item.Cues[i].Translations[language] = get(p, "text", "")
			}
			return object{"segmentID": item.Cues[i].ID}, f.commit()
		}
		return nil, invalid("Unknown caption segment")
	case "caption.export":
		path, err := filepath.Abs(get(p, "path", ""))
		if err != nil {
			return nil, err
		}
		format := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
		if !slices.Contains([]string{"srt", "vtt", "txt", "json"}, format) {
			return nil, invalid("Expected .srt, .vtt, .txt or .json")
		}
		if len(item.Cues) == 0 || language != "" && !slices.ContainsFunc(item.Cues, func(c cue) bool { return c.Translations[language] != "" }) {
			return nil, invalid("No caption segments in the requested language")
		}
		file, err := os.CreateTemp(filepath.Dir(path), ".caption-*")
		if err != nil {
			return nil, err
		}
		defer os.Remove(file.Name())
		if format == "json" {
			err = item.writeTranscript(file)
		} else {
			err = writeCaptions(file, item.localized(language), format)
		}
		if err = errors.Join(err, file.Close()); err != nil {
			return nil, err
		}
		if err := os.Link(file.Name(), path); err != nil {
			return nil, err
		}
		return object{"path": path}, nil
	}
	return nil, &rpcError{Code: -32601, Message: "method.notFound"}
}

func (item *footage) localized(language string) []cue {
	if language == "" {
		return item.Cues
	}
	cues := slices.Clone(item.Cues)
	for i, c := range cues {
		if text := c.Translations[language]; text != "" {
			cues[i].Text = text
		}
	}
	return cues
}
