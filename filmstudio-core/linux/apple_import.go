package main

import (
	"context"
	"encoding/json"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

type appleRecord struct {
	ParentID string `json:"parentID"`
	Kind     string `json:"kind"`
	Fields   params `json:"fields"`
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
	cut, err := decodeTimeline(envelope.Timeline)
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
			if prefix != asset.Kind || !uuidPattern.MatchString(id) {
				return nil, invalid("Apple sequence references unsupported footage " + c.Source.ID)
			}
			if result.library.Footage[id] != nil {
				continue
			}
			switch prefix {
			case "imported":
				err = result.copyAppleMedia(ctx, source, id, asset)
			case "caption":
				result.library.Footage[id], err = appleCaption(id, asset, snapshot.Records)
			case "remotion":
				result.library.Footage[id], err = appleComposition(ctx, source, id, asset)
			default:
				return nil, invalid("Unsupported Apple source " + prefix)
			}
			if err != nil {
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

func decodeTimeline(data []byte) (timeline, error) {
	var cut timeline
	var raw params
	if err := json.Unmarshal(data, &raw); err != nil || raw == nil {
		return cut, invalid("Invalid timeline")
	}
	var lanes []params
	if json.Unmarshal(raw["tracks"], &lanes) != nil || lanes == nil {
		return cut, invalid("Invalid timeline tracks")
	}
	for _, lane := range lanes {
		var clips []params
		if json.Unmarshal(lane["clips"], &clips) != nil {
			return cut, invalid("Invalid clips")
		}
		for _, c := range clips {
			defaults := map[string]string{"recordingInstanceID": "null", "recording": "null", "recordingShortcuts": "null",
				"recordingZoom": "null"}
			for key, value := range defaults {
				if !appleDefault(c, key, value) {
					return cut, invalid("Clip uses unsupported " + key)
				}
			}
			delete(c, "sourceDuration") // Linux measures the copied media.
			var source params
			if json.Unmarshal(c["source"], &source) != nil || source == nil {
				return cut, invalid("Invalid clip source")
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
		return cut, invalid("Unsupported timeline: " + err.Error())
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

// Only the selected caption version is on the timeline. Preserve its segment
// IDs and translations so the same edit commands continue to address them.
func appleCaption(id string, asset appleRecord, records map[string]appleRecord) (*footage, error) {
	version := get(asset.Fields, "activeVersionID", "")
	if !uuidPattern.MatchString(version) {
		return nil, invalid("Missing active caption version")
	}
	item := &footage{ID: id, Kind: "caption", MediaKind: "captions", Name: get(asset.Fields, "name", "Captions"), CaptionVersion: version,
		Duration: float64(get(asset.Fields, "audioDurationMs", int64(0))) / 1000}
	for segmentID, row := range records {
		if row.Kind != "segment" || !strings.EqualFold(row.ParentID, id) || !strings.EqualFold(get(row.Fields, "versionID", ""), version) {
			continue
		}
		c := cue{ID: strings.ToUpper(segmentID), Start: get(row.Fields, "startMs", int64(-1)), End: get(row.Fields, "endMs", int64(-1))}
		if !uuidPattern.MatchString(c.ID) || c.Start < 0 || c.End <= c.Start || c.End > 86400000 || json.Unmarshal(row.Fields["text"], &c.Text) != nil {
			return nil, invalid("Invalid Apple caption segment")
		}
		var lines []struct{ LanguageCode, Text string }
		if translations := row.Fields["translations"]; translations != nil && json.Unmarshal(translations, &lines) != nil {
			return nil, invalid("Invalid Apple caption translations")
		}
		if len(lines) > 0 {
			c.Translations = map[string]string{}
		}
		for _, line := range lines {
			if !languagePattern.MatchString(line.LanguageCode) {
				return nil, invalid("Invalid caption language")
			}
			c.Translations[line.LanguageCode] = line.Text
		}
		item.Cues = append(item.Cues, c)
		item.Duration = max(item.Duration, float64(c.End)/1000)
	}
	type versionInfo struct {
		ID           string
		SegmentCount int
	}
	var versions []versionInfo
	if json.Unmarshal(asset.Fields["versions"], &versions) != nil {
		return nil, invalid("Invalid Apple caption versions")
	}
	index := slices.IndexFunc(versions, func(v versionInfo) bool { return strings.EqualFold(v.ID, version) })
	if index < 0 || versions[index].SegmentCount != len(item.Cues) || !durationValid(item.Duration) {
		return nil, invalid("Incomplete caption snapshot. Export an unfiltered snapshot.")
	}
	slices.SortFunc(item.Cues, func(a, b cue) int {
		if a.Start != b.Start {
			return cmpTime(a.Start, b.Start)
		}
		return strings.Compare(a.ID, b.ID)
	})
	return item, nil
}

func appleComposition(ctx context.Context, source *os.Root, id string, asset appleRecord) (*footage, error) {
	for _, key := range []string{"imagePaths", "audioFilePaths"} {
		if !appleDefault(asset.Fields, key, "[]") {
			return nil, invalid("Composition references external assets")
		}
	}
	if get(asset.Fields, "referenceImagePath", "") != "" {
		return nil, invalid("Composition references an external image")
	}
	item := &footage{ID: id, Kind: "remotion", MediaKind: "video", Name: get(asset.Fields, "name", "Composition"), Projects: map[string]sources{}}
	var translations []struct{ LanguageCode string }
	if data := asset.Fields["translations"]; data != nil && json.Unmarshal(data, &translations) != nil {
		return nil, invalid("Invalid Apple composition translations")
	}
	paths := map[string]string{"": filepath.Join("Remotion", id)}
	for _, translation := range translations {
		code := translation.LanguageCode
		if !languagePattern.MatchString(code) || len(code) > 64 {
			return nil, invalid("Invalid composition language")
		}
		paths[code] = filepath.Join(paths[""], "translations", code)
	}
	remaining := int64(maxJSONSize)
	for lang, path := range paths {
		project, err := source.OpenRoot(path)
		if err != nil {
			return nil, err
		}
		files, err := appleSources(ctx, project, &remaining)
		project.Close()
		if err != nil {
			return nil, err
		}
		item.Projects[lang] = files
	}
	item.CompositionSource = item.Projects[""][entryFile]
	item.Duration = compositionDuration(item.CompositionSource)
	return item, nil
}

// Read the actual project tree. The snapshot's compositionSource alone omits
// sibling TSX files, imports and per-language entry points.
func appleSources(ctx context.Context, project *os.Root, remaining *int64) (sources, error) {
	files := sources{}
	err := fs.WalkDir(project.FS(), "src", func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		if !sourcePath(path) || !entry.Type().IsRegular() || len(files) >= 4096 {
			return invalid("Invalid Apple composition file")
		}
		file, err := project.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
		if err != nil {
			return err
		}
		defer file.Close()
		if info, err := file.Stat(); err != nil || !info.Mode().IsRegular() || info.Size() > *remaining {
			return invalid("Invalid Apple source file size or type")
		}
		data, err := io.ReadAll(io.LimitReader(file, *remaining+1))
		if err != nil {
			return err
		}
		*remaining -= int64(len(data))
		if *remaining < 0 || !utf8.Valid(data) {
			return invalid("Expected UTF-8 composition sources within the portable size limit")
		}
		files[path] = string(data)
		return nil
	})
	if err != nil {
		return nil, err
	}
	if files[entryFile] == "" || files["src/index.ts"] == "" {
		return nil, invalid("Missing Apple composition entry points")
	}
	return files, nil
}
