package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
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
	ID    string `json:"segmentID"`
	Start int64  `json:"startMs"`
	End   int64  `json:"endMs"`
	Text  string `json:"text"`
}

type footage struct {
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
	return object{"id": item.ID, "name": item.Name, "kind": item.Kind, "sourceID": item.Kind + ":" + item.ID, "durationSeconds": item.Duration}
}

func (f *filmDocument) edit(ctx context.Context, m method, p params) (any, error) {
	switch {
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
	case "footage.import":
		return f.importMedia(ctx, p)
	case "footage.create":
		name := strings.TrimSpace(get(p, "name", ""))
		if name == "" || get(p, "kind", "") != "caption" {
			return nil, invalid("Use footage import for media, or specify kind caption and a name")
		}
		var cues []cue
		if data, exists := p["segments"]; exists {
			if json.Unmarshal(data, &cues) != nil {
				return nil, invalid("Invalid caption cues")
			}
		}
		item := &footage{ID: newID(), Name: name, Kind: "caption", MediaKind: "captions", Cues: cues}
		for i := range item.Cues {
			c := &item.Cues[i]
			if c.Start < 0 || c.End <= c.Start || c.End > 86400000 {
				return nil, invalid("Invalid caption timing")
			}
			c.ID = newID()
			item.Duration = max(item.Duration, float64(c.End)/1000)
		}
		slices.SortStableFunc(item.Cues, func(a, b cue) int { return cmpTime(a.Start, b.Start) })
		f.library.Footage[item.ID] = item
		return item.summary(), f.commit()
	case "footage.update", "footage.delete":
		id := strings.ToUpper(get(p, "id", ""))
		item, s := f.library.Footage[id], f.library.Sequences[id]
		if item == nil && s == nil {
			return nil, invalid("Unknown footage")
		}
		if m.Name == "footage.update" {
			name := strings.TrimSpace(get(p, "name", ""))
			if name == "" {
				return nil, invalid("Expected a name")
			}
			if s != nil {
				s.Name = name
				return object{"id": id, "name": name, "kind": "sequence"}, f.commit()
			}
			item.Name = name
			return item.summary(), f.commit()
		}
		if item != nil {
			for _, seq := range f.library.Sequences {
				for _, lane := range seq.Timeline.Tracks {
					if slices.ContainsFunc(lane.Clips, func(c clip) bool { return strings.EqualFold(c.Source.ID, item.Kind+":"+id) }) {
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

func (f *filmDocument) copyMedia(ctx context.Context, file *os.File, item *footage) error {
	if err := f.root.MkdirAll("Media/Imported", 0700); err != nil {
		return err
	}
	dest, err := item.mediaPath()
	if err != nil {
		return err
	}
	output, err := f.root.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	valid := false
	defer func() {
		if !valid {
			_ = f.root.Remove(dest)
		}
	}()
	_, err = io.Copy(output, file)
	if err == nil {
		err = output.Sync()
	}
	if err = errors.Join(err, output.Close()); err != nil {
		return err
	}
	if err := item.probe(ctx, filepath.Join(f.path, dest)); err != nil {
		return err
	}
	valid = true
	return nil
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

func srtTime(ms int64) string {
	return fmt.Sprintf("%02d:%02d:%02d,%03d", ms/3600000, ms/60000%60, ms/1000%60, ms%1000)
}

func writeSRT(w io.Writer, cues []cue) error {
	for i, c := range cues {
		if _, err := fmt.Fprintf(w, "%d\n%s --> %s\n%s\n\n", i+1, srtTime(c.Start), srtTime(c.End), c.Text); err != nil {
			return err
		}
	}
	return nil
}

func (f *filmDocument) captionCommand(m method, p params) (any, error) {
	if get(p, "language", "") != "" {
		return nil, invalid("Localized caption versions require the Apple core")
	}
	item := f.library.Footage[strings.ToUpper(get(p, "captionID", ""))]
	if item == nil || item.Kind != "caption" {
		return nil, invalid("Unknown caption")
	}
	switch m.Name {
	case "caption.listSegments":
		cues := item.Cues
		if cues == nil {
			cues = []cue{}
		}
		return object{"segments": cues}, nil
	case "caption.updateSegment":
		for i := range item.Cues {
			if !strings.EqualFold(item.Cues[i].ID, get(p, "segmentID", "")) {
				continue
			}
			item.Cues[i].Text = get(p, "text", "")
			return object{"segmentID": item.Cues[i].ID}, f.commit()
		}
		return nil, invalid("Unknown caption segment")
	case "caption.export":
		path, err := filepath.Abs(get(p, "path", ""))
		if err != nil {
			return nil, err
		}
		file, err := os.CreateTemp(filepath.Dir(path), ".caption-*.srt")
		if err != nil {
			return nil, err
		}
		defer os.Remove(file.Name())
		err = writeSRT(file, item.Cues)
		if err = errors.Join(err, file.Close()); err != nil {
			return nil, err
		}
		if err := os.Rename(file.Name(), path); err != nil {
			return nil, err
		}
		return object{"path": path}, nil
	}
	return nil, &rpcError{Code: -32601, Message: "method.notFound"}
}
