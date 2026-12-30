package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// FilmMediaStaging uses Foundation's Codable Date (seconds since 2001).
type mediaStamp struct {
	Modified float64 `json:"modified"`
	Bytes    int64   `json:"bytes"`
}

func (stamp *mediaStamp) matches(info os.FileInfo) bool {
	if stamp == nil || info == nil {
		return stamp == nil && info == nil
	}
	modified := info.ModTime().Sub(time.Date(2001, 1, 1, 0, 0, 0, 0, time.UTC)).Seconds()
	return stamp.Bytes == info.Size() && math.Abs(stamp.Modified-modified) < 1e-6
}

type stagedFile struct {
	Path     string      `json:"path"`
	Source   string      `json:"source"`
	Previous *mediaStamp `json:"previous"`
	Staged   *mediaStamp `json:"staged"`
	Removed  bool        `json:"removed"`
}

func allowedMediaPath(path string) bool {
	if !filepath.IsLocal(path) || filepath.Clean(path) != path || strings.ContainsAny(path, "\\\x00") {
		return false
	}
	return path == "Broadcast.json" || strings.HasPrefix(path, "Media/") || strings.HasPrefix(path, "Remotion/") ||
		strings.HasPrefix(path, "Renders/") || strings.HasPrefix(path, "Cache/Thumbnails/") || strings.HasPrefix(path, "TemplateApplications/")
}

func mediaConflict(path string) error {
	return &rpcError{Code: -32020, Message: "media.conflict", Data: path}
}

func (m stagedFile) checkDestination(root *os.Root) error {
	var info os.FileInfo
	var path string
	for _, part := range strings.Split(m.Path, "/") {
		path = filepath.Join(path, part)
		var err error
		info, err = root.Lstat(path)
		if errors.Is(err, os.ErrNotExist) {
			info = nil
			break
		}
		if err != nil {
			return err
		}
		if (path == m.Path && !info.Mode().IsRegular()) || (path != m.Path && !info.IsDir()) {
			return invalid("Expected a regular media destination without symbolic links")
		}
	}
	if !m.Previous.matches(info) {
		return mediaConflict(m.Path)
	}
	return nil
}

func (m stagedFile) prepare(ctx context.Context, root *os.Root, tmp string) error {
	source, err := url.Parse(m.Source)
	if err != nil || source.Scheme != "file" || (source.Host != "" && source.Host != "localhost") || source.User != nil || !filepath.IsAbs(source.Path) || source.RawQuery != "" || source.Fragment != "" {
		return invalid("Expected a local file URL")
	}
	if m.Removed {
		if m.Previous == nil {
			return invalid("Missing original media stamp")
		}
		return nil
	}
	in, err := os.OpenFile(source.Path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return invalid("Cannot open staged media")
	}
	defer in.Close()
	info, err := in.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return invalid("Expected a regular media file")
	}
	if m.Staged != nil && !m.Staged.matches(info) {
		return mediaConflict(m.Path)
	}
	out, err := root.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	for left := info.Size(); left > 0; {
		if err = ctx.Err(); err != nil {
			break
		}
		var copied int64
		copied, err = io.CopyN(out, in, min(left, 1<<20))
		if err != nil {
			break
		}
		left -= copied
	}
	if err == nil {
		err = out.Sync()
	}
	if err = errors.Join(err, out.Close()); err != nil {
		return err
	}
	current, err := in.Stat()
	if err != nil || info.Size() != current.Size() || !current.ModTime().Equal(info.ModTime()) {
		return mediaConflict(m.Path)
	}
	return root.Chtimes(tmp, info.ModTime(), info.ModTime())
}

// The document writer holds the package lock from validation through commit.
// Keep backups on the same volume so a failed file operation or document save
// can restore the original inodes, including their modification times.
func (f *filmDocument) promote(ctx context.Context, files []stagedFile, commit func() error) (failure error) {
	if len(files) == 0 {
		return commit()
	}
	root := f.root
	stage := ".import-" + newID()
	if err := root.Mkdir(stage, 0700); err != nil {
		return err
	}
	var applied int
	defer func() {
		var rollback error
		if failure != nil {
			for i := applied - 1; i >= 0; i-- {
				m := files[i]
				if m.Previous != nil {
					rollback = errors.Join(rollback, root.Rename(fmt.Sprintf("%s/old-%d", stage, i), m.Path))
				} else {
					rollback = errors.Join(rollback, root.Remove(m.Path))
				}
			}
		}
		if rollback == nil {
			_ = root.RemoveAll(stage)
		} else {
			failure = errors.Join(failure, fmt.Errorf("media recovery needed in %s: %w", stage, rollback))
		}
	}()
	paths := make(map[string]bool, len(files))
	for i, m := range files {
		if _, exists := paths[m.Path]; exists || !allowedMediaPath(m.Path) {
			return invalid("Invalid or duplicate media path")
		}
		// Portable compositions are stored in the document. A loose copy
		// would appear to save successfully but never reach the renderer.
		if strings.HasPrefix(m.Path, "Remotion/") && strings.Contains(m.Path, "/src/") {
			return invalid("Use remotion write-files to change portable composition sources")
		}
		paths[m.Path] = m.Removed
		if err := m.checkDestination(root); err != nil {
			return err
		}
		if err := m.prepare(ctx, root, fmt.Sprintf("%s/new-%d", stage, i)); err != nil {
			return err
		}
	}
	for i, m := range files {
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := m.checkDestination(root); err != nil {
			return err
		}
		tmp := fmt.Sprintf("%s/new-%d", stage, i)
		if m.Previous != nil {
			if err := root.Link(m.Path, fmt.Sprintf("%s/old-%d", stage, i)); err != nil {
				return err
			}
			var err error
			if m.Removed {
				err = root.Remove(m.Path)
			} else {
				err = root.Rename(tmp, m.Path)
			}
			if err != nil {
				return err
			}
		} else {
			if err := root.MkdirAll(filepath.Dir(m.Path), 0700); err != nil {
				return err
			}
			if err := root.Link(tmp, m.Path); err != nil {
				return err
			}
		}
		applied++
	}
	f.mediaChanges = paths
	if err := f.refreshMedia(ctx); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return commit()
}

// Never commit a removal beneath live footage or accept a shorter replacement
// that would leave a clip beyond the end of its source.
func (f *filmDocument) refreshMedia(ctx context.Context) error {
	for _, parent := range f.library.Footage {
		for _, item := range append([]*footage{parent}, parent.Takes...) {
			if item.Extension == "" {
				continue
			}
			path, err := item.mediaPath()
			if err != nil {
				return err
			}
			removed, changed := f.mediaChanges[path]
			if !changed {
				continue
			}
			if removed {
				return invalid("Remove the footage record before its media")
			}
			replacement := footage{}
			if err := replacement.probe(ctx, filepath.Join(f.path, path)); err != nil {
				return err
			}
			if item.Kind == "caption" {
				if !replacement.HasAudio {
					return invalid("Caption input needs audio")
				}
				for _, cue := range item.Cues {
					replacement.Duration = max(replacement.Duration, float64(cue.End)/1000)
				}
			} else if item.MediaKind != "" && item.MediaKind != replacement.MediaKind {
				return invalid("Replacement media kind differs from footage")
			}
			if item.Kind != "caption" {
				item.MediaKind = replacement.MediaKind
			}
			item.HasAudio, item.Duration = replacement.HasAudio, replacement.Duration
		}
	}
	return nil
}
