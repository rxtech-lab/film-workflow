package main

import (
	"context"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Older portable projects retained only the three identifiers. Never infer a
// package-relative path for an old record, as it may have been an external export.
type sequenceRender struct {
	ID       string          `json:"renderID"`
	Version  int64           `json:"version"`
	Filename string          `json:"filename"`
	Metadata *renderMetadata `json:"metadata,omitempty"`
}

type renderMetadata struct {
	FilePath  string   `json:"filePath"`
	Thumbnail string   `json:"thumbnailFilePath,omitempty"`
	Captions  []string `json:"captionFilePaths"`
	Width     int      `json:"width"`
	Height    int      `json:"height"`
	FPS       int      `json:"fps"`
	Duration  float64  `json:"durationSeconds"`
	Preset    string   `json:"preset"`
	Language  string   `json:"languageCode"`
	CreatedAt float64  `json:"createdAt"`
}

// Keep the portable keys for existing clients and expose the same render
// fields as the native document.snapshot record.
func (r sequenceRender) fields(sequenceID string) any {
	return struct {
		ID            string `json:"renderID"`
		Version       int64  `json:"version"`
		Filename      string `json:"filename"`
		SequenceID    string `json:"sequenceID"`
		VersionNumber int64  `json:"versionNumber"`
		*renderMetadata
	}{r.ID, r.Version, r.Filename, sequenceID, r.Version, r.Metadata}
}

// Resolve existing ancestors before creating an export directory. A symlink
// pointing into a project must not turn an external export into a project write.
func externalDirectory(path, film string) (string, error) {
	if path == "" {
		return "", invalid("Invalid outputDir")
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	parent := absolute
	for {
		resolved, err := filepath.EvalSymlinks(parent)
		if err == nil {
			suffix, err := filepath.Rel(parent, absolute)
			if err != nil {
				return "", err
			}
			absolute = filepath.Join(resolved, suffix)
			break
		}
		if !errors.Is(err, os.ErrNotExist) || filepath.Dir(parent) == parent {
			return "", err
		}
		parent = filepath.Dir(parent)
	}
	// The Linux CLI also accepts a package without the usual extension.
	project, err := filepath.EvalSymlinks(film)
	if err != nil {
		return "", err
	}
	relative, err := filepath.Rel(project, absolute)
	if err != nil {
		return "", err
	}
	if filepath.IsLocal(relative) {
		return "", invalid("Choose an output directory outside the current film")
	}
	for _, component := range strings.Split(absolute, string(filepath.Separator)) {
		name := strings.ToLower(component)
		if strings.HasSuffix(name, ".flowcycut") || strings.HasSuffix(name, ".rxfilmstudio") {
			return "", invalid("Choose an output directory outside a film, or omit outputDir to save a version")
		}
	}
	return absolute, os.MkdirAll(absolute, 0755)
}

func (f *filmDocument) renderDirectory(p params, folder string) (string, error) {
	if _, external := p["outputDir"]; external {
		return externalDirectory(get(p, "outputDir", ""), f.path)
	}
	if err := f.root.MkdirAll(folder, 0700); err != nil {
		return "", err
	}
	return filepath.Join(f.path, folder), nil
}

func externalStem(dir, name, ext string) (string, error) {
	base := strings.NewReplacer("/", "-", ":", "-").Replace(name)
	if base == "" || strings.HasPrefix(base, ".") {
		base = "Sequence"
	}
	stem := base
	for i := 2; ; i++ {
		if _, err := os.Lstat(filepath.Join(dir, stem+"."+ext)); errors.Is(err, os.ErrNotExist) {
			return stem, nil
		} else if err != nil {
			return "", err
		}
		stem = fmt.Sprintf("%s %d", base, i)
	}
}

func (f *filmDocument) saveRender(ctx context.Context, s *sequence, version int64, t timeline, options renderOptions, language string, duration float64, path string, sidecars []string) (string, error) {
	// Swift's default Codable Date representation is seconds since 2001-01-01.
	epoch := time.Date(2001, 1, 1, 0, 0, 0, 0, time.UTC)
	folder := filepath.Join("Renders", "Sequences", s.ID)
	info := &renderMetadata{FilePath: filepath.Join(folder, filepath.Base(path)), Language: language,
		Width: t.Width, Height: t.Height, FPS: t.FPS, Duration: duration, Preset: options.Video, CreatedAt: time.Since(epoch).Seconds(),
		Captions: make([]string, 0, len(sidecars))}
	for _, file := range sidecars {
		info.Captions = append(info.Captions, filepath.Join(folder, filepath.Base(file)))
	}
	if options.Video == "" {
		info.Width, info.Height, info.FPS, info.Preset = 0, 0, 0, "audio"
	} else {
		info.Thumbnail = f.renderThumbnail(ctx, path, duration)
	}
	id := newID()
	previous := s.Versions
	s.Versions = version
	s.Renders = append(s.Renders, sequenceRender{ID: id, Version: version, Filename: filepath.Base(path), Metadata: info})
	err := ctx.Err()
	if err == nil {
		err = f.commit()
	}
	if err != nil {
		s.Renders = s.Renders[:len(s.Renders)-1]
		s.Versions = previous
		if info.Thumbnail != "" {
			_ = f.root.Remove(info.Thumbnail)
		}
		return "", err
	}
	return id, nil
}

// Like the Mac writer, keep the movie if thumbnail generation is unavailable.
func (f *filmDocument) renderThumbnail(ctx context.Context, path string, duration float64) string {
	data, err := ffCommand(ctx, "ffmpeg", "-nostdin", "-v", "error", "-ss", decimal(math.Min(0.5, duration/2)),
		"-i", path, "-frames:v", "1", "-threads", "1", "-c:v", "mjpeg", "-q:v", "3", "-f", "image2pipe", "pipe:1")
	if err != nil || len(data) == 0 {
		return ""
	}
	folder := filepath.Join("Media", "Images")
	if f.root.MkdirAll(folder, 0700) != nil {
		return ""
	}
	relative := filepath.Join(folder, newID()+".jpg")
	file, err := f.root.OpenFile(relative, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return ""
	}
	_, err = file.Write(data)
	if errors.Join(err, file.Close()) != nil {
		_ = f.root.Remove(relative)
		return ""
	}
	return relative
}
