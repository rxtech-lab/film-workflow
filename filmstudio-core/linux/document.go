package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
)

func (f *filmDocument) applyChanges(ctx context.Context, p params) (object, error) {
	mutation := get(p, "mutationID", "")
	if mutation == "" {
		return nil, invalid("Expected mutationID")
	}
	raw, _ := json.Marshal(p)
	digest := fmt.Sprintf("%x", sha256.Sum256(raw))
	if mutation == f.library.LastMutation {
		if digest != f.library.LastDigest {
			return nil, invalid("mutationID reused")
		}
		return object{"revision": f.library.LastRevision}, nil
	}
	if get(p, "expectedRevision", int64(-1)) != f.library.Revision {
		return nil, &rpcError{Code: -32020, Message: "document.conflict", Data: object{"revision": f.library.Revision}}
	}
	var files []stagedFile
	if raw, ok := p["files"]; ok {
		decoder := json.NewDecoder(bytes.NewReader(raw))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&files) != nil {
			return nil, invalid("Invalid staged files")
		}
	}
	var changes struct {
		Updated map[string]struct {
			Kind   string
			Fields json.RawMessage
		}
		Deleted []string
	}
	dec := json.NewDecoder(bytes.NewReader(p["changes"]))
	dec.DisallowUnknownFields()
	if dec.Decode(&changes) != nil || changes.Updated == nil || changes.Deleted == nil {
		return nil, invalid("Expected updated records and deleted IDs")
	}
	for _, id := range changes.Deleted {
		if _, ok := changes.Updated[id]; ok {
			return nil, invalid("Cannot update and delete the same record")
		}
		if f.library.Footage[id] == nil && f.library.Sequences[id] == nil {
			return nil, invalid("Expected an existing top-level record")
		}
		delete(f.library.Footage, id)
		delete(f.library.Sequences, id)
	}
	for id, row := range changes.Updated {
		fields := json.NewDecoder(bytes.NewReader(row.Fields))
		fields.DisallowUnknownFields()
		if !uuidPattern.MatchString(id) {
			return nil, invalid("Invalid entity ID")
		}
		if f.library.Sequences[id] == nil && f.library.Footage[id] == nil {
			if id != strings.ToUpper(id) {
				return nil, invalid("Expected uppercase UUID for a new record")
			}
			switch row.Kind {
			case "imported":
				var record struct{ Name, RelativePath, Kind string }
				if fields.Decode(&record) != nil || strings.TrimSpace(record.Name) == "" ||
					(record.Kind != "image" && record.Kind != "video" && record.Kind != "audio") {
					return nil, invalid("Expected imported name, kind and relativePath")
				}
				media := &footage{ID: id, Name: record.Name, Kind: "imported", MediaKind: record.Kind, Extension: filepath.Ext(record.RelativePath)}
				path, err := media.mediaPath()
				if err != nil || path != record.RelativePath {
					return nil, invalid("Expected Media/Imported/<record UUID>.<extension>")
				}
				found := false
				for _, file := range files {
					if file.Path == path && file.Previous == nil && !file.Removed {
						found = true
					}
				}
				if !found {
					return nil, invalid("New imported footage requires staged media")
				}
				f.library.Footage[id] = media
			case "sequence":
				var record struct {
					Name     string
					Timeline json.RawMessage
				}
				if fields.Decode(&record) != nil || strings.TrimSpace(record.Name) == "" {
					return nil, invalid("Expected a sequence name and timeline")
				}
				cut, err := decodeTimeline(record.Timeline)
				if err != nil {
					return nil, err
				}
				f.library.Sequences[id] = &sequence{ID: id, Name: record.Name, Timeline: cut}
			default:
				return nil, invalid("Use footage.create for this record type")
			}
			continue
		}
		if seq := f.library.Sequences[id]; seq != nil {
			var next sequence
			if row.Kind != "sequence" || fields.Decode(&next) != nil || next.ID != id || next.Timeline.ID != seq.Timeline.ID || next.Name == "" {
				return nil, invalid("Invalid sequence record")
			}
			seq.Name, seq.Timeline = next.Name, next.Timeline
			seq.Revision++
			seq.LastMutation, seq.LastEdit = "", nil
			continue
		}
		item := f.library.Footage[id]
		var next footage
		if item == nil || item.Kind != row.Kind || fields.Decode(&next) != nil || strings.TrimSpace(next.Name) == "" {
			return nil, invalid("Expected existing portable footage")
		}
		// Only change editable fields. Keep paths, versions and take ownership under
		// the control of the import, render and generation operations.
		item.Name, item.Prompt = next.Name, next.Prompt
		if item.Kind == "remotion" && item.CompositionSource != next.CompositionSource {
			if item.Projects[""] == nil {
				return nil, invalid("Missing composition")
			}
			item.CompositionSource = next.CompositionSource
			item.Projects[""][entryFile] = next.CompositionSource
			item.Duration = compositionDuration(next.CompositionSource)
			if next.Projects[""] == nil {
				return nil, invalid("Missing composition")
			}
			next.Projects[""][entryFile] = next.CompositionSource
			next.Duration = item.Duration
		}
		if item.Kind == "caption" {
			for _, c := range next.Cues {
				if !uuidPattern.MatchString(c.ID) || c.Start < 0 || c.End <= c.Start || c.End > 86400000 {
					return nil, invalid("Invalid caption cue")
				}
			}
			item.Cues = next.Cues
		}
		expected, _ := json.Marshal(item)
		actual, _ := json.Marshal(next)
		if !bytes.Equal(expected, actual) {
			return nil, invalid("Cannot change managed footage fields")
		}
	}
	err := f.promote(ctx, files, func() error {
		for _, s := range f.library.Sequences {
			if err := f.validateTimeline(&s.Timeline); err != nil {
				return err
			}
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		f.library.LastMutation, f.library.LastDigest, f.library.LastRevision = mutation, digest, f.library.Revision+1
		return f.commit()
	})
	if err != nil {
		return nil, err
	}
	return object{"revision": f.library.LastRevision}, nil
}
