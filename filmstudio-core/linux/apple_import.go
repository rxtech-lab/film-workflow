package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type appleRecord struct {
	Kind   string `json:"kind"`
	Fields params `json:"fields"`
}

func importAppleSequence(ctx context.Context, filmPath string, p params) (object, error) {
	target, err := pathForFilm(filmPath, "")
	if err != nil {
		return nil, err
	}
	sourcePath := get(p, "source", "")
	source, err := os.OpenRoot(sourcePath)
	if err != nil {
		return nil, err
	}
	defer source.Close()
	var document metadata
	if err := readJSON(source, "Document.json", &document); err != nil {
		return nil, err
	}
	if document.Storage != "" || document.Format < 1 || document.Format > 2 ||
		(document.Mode != "" && document.Mode != "video") || !uuidPattern.MatchString(document.ID) {
		return nil, invalid("Expected an Apple SwiftData video package of format 1 or 2")
	}
	snapshotPath, err := filepath.Abs(get(p, "snapshot", ""))
	if err != nil {
		return nil, err
	}
	snapshotDir, err := os.OpenRoot(filepath.Dir(snapshotPath))
	if err != nil {
		return nil, err
	}
	defer snapshotDir.Close()
	var snapshot struct {
		FilmID  string                 `json:"filmID"`
		Records map[string]appleRecord `json:"records"`
	}
	if err := readJSON(snapshotDir, filepath.Base(snapshotPath), &snapshot); err != nil {
		return nil, err
	}
	if !strings.EqualFold(snapshot.FilmID, document.ID) {
		return nil, invalid("Apple snapshot belongs to a different film")
	}
	sequenceID := strings.ToUpper(get(p, "sequenceID", ""))
	row := snapshot.Records[sequenceID]
	if !uuidPattern.MatchString(sequenceID) || row.Kind != "sequence" {
		return nil, invalid("Apple snapshot does not contain the specified sequence")
	}
	if raw := row.Fields["storyboardID"]; raw != nil && string(raw) != "null" {
		return nil, invalid("Storyboard-linked sequences require the Apple CLI")
	}
	var envelope struct {
		Version  int             `json:"formatVersion"`
		Timeline json.RawMessage `json:"timeline"`
	}
	var timelineData []byte
	if json.Unmarshal(row.Fields["timelineData"], &timelineData) != nil ||
		json.Unmarshal(timelineData, &envelope) != nil || envelope.Version < 2 || envelope.Version > 3 {
		return nil, invalid("Expected an Apple timeline of format 2 or 3")
	}
	cut, err := decodeAppleTimeline(envelope.Timeline)
	if err != nil {
		return nil, err
	}
	stage, err := os.MkdirTemp(filepath.Dir(target), ".apple-sequence-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(stage)
	root, err := os.OpenRoot(stage)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	result := filmDocument{path: stage, root: root, metadata: metadata{newID(), portableFormatVersion, time.Now().UTC(), coreVersion, "video", portableStorage},
		library: library{Footage: map[string]*footage{}, Sequences: map[string]*sequence{}}}
	for _, lane := range cut.Tracks {
		for _, c := range lane.Clips {
			prefix, id, _ := strings.Cut(c.Source.ID, ":")
			id = strings.ToUpper(id)
			asset := snapshot.Records[id]
			if prefix != "imported" || asset.Kind != "imported" || !uuidPattern.MatchString(id) {
				return nil, invalid("Apple sequence references unsupported footage " + c.Source.ID)
			}
			if result.library.Footage[id] != nil {
				continue
			}
			if err := result.copyAppleMedia(ctx, source, id, asset); err != nil {
				return nil, err
			}
		}
	}
	if err := result.validateTimeline(&cut); err != nil {
		return nil, err
	}
	result.library.Sequences[sequenceID] = &sequence{ID: sequenceID, Name: get(row.Fields, "name", "Sequence"), Timeline: cut}
	if err := writeAtomic(root, "Portable.json", result.library); err != nil {
		return nil, err
	}
	if err := writeAtomic(root, "Document.json", result.metadata); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// Reserve the name first. Rename can otherwise replace an existing empty directory.
	if err := os.Mkdir(target, 0700); err != nil {
		return nil, err
	}
	if err := syscall.Rename(stage, target); err != nil {
		_ = os.Remove(target)
		return nil, err
	}
	result.path = target
	answer := result.info()
	answer["sourceFilmID"], answer["sequenceID"], answer["importedFootage"] = document.ID, sequenceID, len(result.library.Footage)
	return answer, nil
}

func (f *filmDocument) copyAppleMedia(ctx context.Context, source *os.Root, id string, asset appleRecord) error {
	path := get(asset.Fields, "relativePath", "")
	if !filepath.IsLocal(path) || !strings.HasPrefix(filepath.Clean(path), "Media"+string(filepath.Separator)) {
		return invalid("Apple footage must be copied into the source package before import")
	}
	if raw := asset.Fields["externalSourceData"]; raw != nil && string(raw) != "null" {
		return invalid("Apple footage uses an external source")
	}
	file, err := source.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return invalid("Expected a regular package media file")
	}
	item := &footage{ID: id, Kind: "imported", Extension: strings.ToLower(filepath.Ext(path)), Name: get(asset.Fields, "name", filepath.Base(path))}
	if err := f.copyMedia(ctx, file, item); err != nil {
		return err
	}
	if item.MediaKind != get(asset.Fields, "kind", "") {
		return invalid("Apple footage kind differs from the copied media: " + item.Name)
	}
	f.library.Footage[id] = item
	return nil
}

func decodeAppleTimeline(data []byte) (timeline, error) {
	var cut timeline
	var raw params
	if err := json.Unmarshal(data, &raw); err != nil || raw == nil {
		return cut, invalid("Invalid Apple timeline")
	}
	if !appleDefault(raw, "transitions", "[]") {
		return cut, invalid("Apple timeline uses transitions. Render it with the Apple CLI.")
	}
	var lanes []params
	if json.Unmarshal(raw["tracks"], &lanes) != nil || lanes == nil {
		return cut, invalid("Invalid Apple timeline tracks")
	}
	for _, lane := range lanes {
		delete(lane, "alias") // Apple UI-only track fields.
		delete(lane, "isPinned")
		var clips []params
		if json.Unmarshal(lane["clips"], &clips) != nil {
			return cut, invalid("Invalid Apple clips")
		}
		for _, c := range clips {
			defaults := map[string]string{"effects": "[]", "playbackRate": "1", "isReversed": "false", "text": "null",
				"linkGroupID": "null", "recordingInstanceID": "null", "recording": "null", "recordingShortcuts": "null",
				"recordingZoom": "null", "captions": "null"}
			for key, value := range defaults {
				if !appleDefault(c, key, value) {
					return cut, invalid("Apple clip uses unsupported " + key)
				}
			}
			if rawTransform, ok := c["transform"]; ok {
				var transform params
				if json.Unmarshal(rawTransform, &transform) != nil ||
					!appleDefault(transform, "fit", `"fit"`) || !appleDefault(transform, "scale", "1") ||
					!appleDefault(transform, "offsetX", "0") || !appleDefault(transform, "offsetY", "0") || len(transform) != 0 {
					return cut, invalid("Apple clip uses a non-default transform")
				}
				delete(c, "transform")
			}
			delete(c, "sourceDuration") // Linux measures the copied media.
			var source params
			if json.Unmarshal(c["source"], &source) != nil || source == nil {
				return cut, invalid("Invalid Apple clip source")
			}
			delete(source, "capabilities") // Apple editor affordances.
			c["source"], _ = json.Marshal(source)
		}
		lane["clips"], _ = json.Marshal(clips)
	}
	raw["tracks"], _ = json.Marshal(lanes)
	portable, err := json.Marshal(raw)
	if err != nil {
		return cut, err
	}
	decoder := json.NewDecoder(strings.NewReader(string(portable)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&cut); err != nil {
		return cut, invalid("Unsupported Apple timeline: " + err.Error())
	}
	return cut, nil
}

func appleDefault(fields params, key, expected string) bool {
	value, ok := fields[key]
	if !ok {
		return true
	}
	var actual, fallback any
	if json.Unmarshal(value, &actual) != nil || json.Unmarshal([]byte(expected), &fallback) != nil {
		return false
	}
	a, _ := json.Marshal(actual)
	b, _ := json.Marshal(fallback)
	if string(a) != string(b) {
		return false
	}
	delete(fields, key)
	return true
}
