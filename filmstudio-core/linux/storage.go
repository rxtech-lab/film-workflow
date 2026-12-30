package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

const portableStorage = "filmstudio-portable-v1"

// Apple versions through format 2 reject this package before SwiftData opens it.
const portableFormatVersion = 3
const maxJSONSize = 64 << 20

type metadata struct {
	ID         string    `json:"id"`
	Format     int       `json:"formatVersion"`
	CreatedAt  time.Time `json:"createdAt"`
	AppVersion string    `json:"appVersion"`
	Mode       string    `json:"mode"`
	Storage    string    `json:"storage,omitempty"`
}

type library struct {
	Jobs         map[string]*receipt `json:"jobs,omitempty"`
	LastMutation string              `json:"lastMutation,omitempty"`
	LastDigest   string              `json:"lastDigest,omitempty"`
	LastRevision int64               `json:"lastRevision,omitempty"`

	Revision  int64                `json:"revision"`
	Footage   map[string]*footage  `json:"footage"`
	Sequences map[string]*sequence `json:"sequences"`
}

func (l *library) UnmarshalJSON(data []byte) error {
	type portableLibrary library
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	return decoder.Decode((*portableLibrary)(l))
}

type filmDocument struct {
	mediaChanges map[string]bool
	path         string
	root         *os.Root
	metadata     metadata
	library      library
}

var uuidPattern = regexp.MustCompile(`(?i)^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$`)

func newID() string {
	var id [16]byte
	_, _ = rand.Read(id[:])
	id[6] = id[6]&0x0f | 0x40
	id[8] = id[8]&0x3f | 0x80
	return strings.ToUpper(fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:]))
}

func writeAtomic(root *os.Root, name string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(data) >= maxJSONSize {
		return fmt.Errorf("%s exceeds the portable package JSON size limit", name)
	}
	tmp := ".write-" + newID()
	file, err := root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer root.Remove(tmp)
	_, err = file.Write(append(data, '\n'))
	if err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err = errors.Join(err, closeErr); err != nil {
		return err
	}
	return root.Rename(tmp, name)
}

func readJSON(root *os.Root, name string, value any) error {
	file, err := root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() > maxJSONSize {
		return fmt.Errorf("invalid %s file", name)
	}
	data, err := io.ReadAll(io.LimitReader(file, maxJSONSize+1))
	if err != nil {
		return err
	}
	if len(data) > maxJSONSize {
		return fmt.Errorf("invalid %s JSON", name)
	}
	if err := json.Unmarshal(data, value); err != nil {
		return fmt.Errorf("invalid %s JSON: %w", name, err)
	}
	return nil
}

func createFilm(path string, p params) (object, error) {
	id := strings.ToUpper(get(p, "filmID", ""))
	if id == "" {
		id = newID()
	}
	if !uuidPattern.MatchString(id) {
		return nil, invalid("Invalid filmID")
	}
	mode := get(p, "mode", "video")
	if mode != "video" {
		return nil, invalid("Linux supports video films")
	}
	if err := os.Mkdir(path, 0700); err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		_ = os.Remove(path)
		return nil, err
	}
	defer root.Close()
	film := filmDocument{path: path, root: root, metadata: metadata{id, portableFormatVersion, time.Now().UTC(), coreVersion, mode, portableStorage},
		library: library{Footage: map[string]*footage{}, Sequences: map[string]*sequence{}}}
	err = writeAtomic(root, "Portable.json", film.library)
	if err == nil {
		err = writeAtomic(root, "Document.json", film.metadata)
	}
	if err != nil {
		_ = root.Remove("Portable.json")
		_ = os.Remove(path)
		return nil, err
	}
	return film.info(), nil
}

func (f *filmDocument) info() object {
	storage := f.metadata.Storage
	if storage == "" {
		storage = "swiftdata"
	}
	return object{"filmID": f.metadata.ID, "path": f.path, "mode": f.metadata.Mode, "formatVersion": f.metadata.Format, "storage": storage, "revision": f.library.Revision}
}

func needsFlowcy(name string) bool {
	return name == "models.list" || strings.HasPrefix(name, "generate.") || name == "caption.translate" || name == "caption.transcribe"
}

func (s session) dispatch(ctx context.Context, filmPath string, m method, p params) (answer any, failure error) {
	if language := get(p, "language", ""); language != "" && !languagePattern.MatchString(language) {
		return nil, invalid("Expected a language code")
	}

	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if s.remote != nil {
		return s.forward(ctx, m.Name, p)
	}
	if s.attached && (m.Name == "auth.login" || m.Name == "auth.logout" || m.Name == "film.importAppleSequence" || m.Name == "composition.render") {
		return nil, invalid("Run this command outside an attached session")
	}
	if s.daemon != nil {
		select {
		case s.daemon.serial <- struct{}{}:
			defer func() { <-s.daemon.serial }()
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	switch m.Name {
	case "auth.login", "auth.logout", "models.list":
		return s.flowcy(ctx, m.Name, p)
	case "composition.render":
		return renderComposition(ctx, p)
	case "film.importAppleSequence":
		return importAppleSequence(ctx, filmPath, p)
	}
	var alternate string
	if m.Name == "film.open" || m.Name == "film.create" {
		alternate = get(p, "path", "")
	}
	path, err := pathForFilm(filmPath, alternate)
	if err != nil {
		return nil, err
	}
	if m.Name == "film.create" {
		return createFilm(path, p)
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	f := filmDocument{path: path, root: root}
	if err := readJSON(root, "Document.json", &f.metadata); err != nil {
		return nil, err
	}
	if !uuidPattern.MatchString(f.metadata.ID) || f.metadata.Format < 1 || f.metadata.CreatedAt.IsZero() {
		return nil, invalid("Invalid film metadata")
	}
	if f.metadata.Mode == "" {
		f.metadata.Mode = "video"
	}
	if m.Name == "workspace.load" {
		layout := object{}
		if err := readJSON(root, "Workspace.json", &layout); err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		if layout == nil {
			return nil, invalid("Expected workspace layout object")
		}
		return layout, nil
	}
	if f.metadata.Storage != portableStorage || f.metadata.Format != portableFormatVersion {
		if m.Name == "film.info" {
			return f.info(), nil
		}
		return nil, invalid("Use film create for a portable film or film import-apple-sequence with an Apple snapshot. Direct SwiftData editing requires --apple-host.")
	}
	lockMode := syscall.LOCK_SH
	if m.Mutating {
		lockMode = syscall.LOCK_EX
	}
	lock, err := root.OpenFile(".portable.lock", os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0600)
	if err != nil {
		return nil, err
	}
	defer lock.Close()
	info, err := lock.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, invalid("Invalid film lock")
	}
	if err := syscall.Flock(int(lock.Fd()), lockMode|syscall.LOCK_NB); err != nil {
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, &rpcError{Code: -32001, Message: "film.locked"}
		}
		return nil, err
	}
	if err := readJSON(root, "Portable.json", &f.library); err != nil {
		return nil, err
	}
	if f.library.Footage == nil || f.library.Sequences == nil {
		return nil, invalid("Invalid portable library")
	}
	for id, item := range f.library.Footage {
		if item != nil {
			for _, t := range item.Takes {
				if t == nil || !uuidPattern.MatchString(t.ID) || t.Kind != item.Kind || len(t.Takes) > 0 {
					return nil, invalid("Invalid take")
				}
			}
		}
		if item == nil || id != item.ID || !uuidPattern.MatchString(id) {
			return nil, invalid("Invalid portable footage record")
		}
	}
	for id, item := range f.library.Sequences {
		if item == nil || id != item.ID || !uuidPattern.MatchString(id) {
			return nil, invalid("Invalid portable sequence record")
		}
	}
	if m.Name == "film.info" || m.Name == "film.open" {
		result := f.info()
		if s.daemon != nil {
			result["sessionID"] = s.id
		}
		return result, nil
	}
	if m.Name == "workspace.save" {
		return object{"saved": true}, writeAtomic(root, "Workspace.json", p["layout"])
	}
	if m.Name == "document.snapshot" {
		result, err := f.snapshot(p)
		if err == nil {
			result["sessionID"] = s.id
			previews := map[string]int64{}
			for id := range f.library.Sequences {
				previews[id] = f.library.Revision
			}
			result["previewRevisions"] = previews
		}
		return result, err
	}
	if s.events && m.Mutating {
		before := f.fingerprints()
		revision := f.library.Revision
		defer func() {
			if revision != f.library.Revision {
				s.publish(&f, before, revision, get(p, "mutationID", ""))
			}
		}()
	}
	if m.Name == "sequence.render" || m.Name == "remotion.render" {
		progress := func(n float64) {
			s.notify("render.progress", object{"sequenceID": get(p, "sequenceID", ""), "footageID": get(p, "footageID", ""), "fraction": n})
		}
		progress(0)
		defer func() {
			if failure == nil {
				progress(1)
			}
		}()
	}
	if m.Name == "document.applyChanges" {
		return f.applyChanges(ctx, p)
	}
	if strings.HasPrefix(m.Name, "generate.") || m.Name == "caption.translate" || m.Name == "caption.transcribe" {
		return s.job(ctx, &f, m.Name, p)
	}
	return f.edit(ctx, m, p)
}

func (f *filmDocument) commit() error {
	f.library.Revision++
	if err := writeAtomic(f.root, "Portable.json", f.library); err != nil {
		f.library.Revision--
		return err
	}
	return nil
}

func (f *filmDocument) snapshot(p params) (object, error) {
	filter := map[string]bool{}
	if raw, ok := p["entityIDs"]; ok {
		var ids []string
		if err := json.Unmarshal(raw, &ids); err != nil {
			return nil, invalid("Expected string entityIDs")
		}
		for _, id := range ids {
			filter[strings.ToUpper(id)] = true
		}
	}
	_, filtered := p["entityIDs"]
	records := object{}
	child := func(id, parent, kind string, value any) {
		if !filtered || filter[id] {
			records[id] = object{"kind": kind, "parentID": parent, "fields": value}
		}
	}
	revs := map[string]int64{}
	for id, item := range f.library.Footage {
		if !filtered || filter[id] {
			records[id] = object{"kind": item.Kind, "fields": item}
		}
		for _, t := range item.Takes {
			child(t.ID, id, item.Kind+"Take", t)
		}
		for _, r := range item.Renders {
			child(r.ID, id, "remotionRender", r)
		}
	}
	for id, item := range f.library.Sequences {
		if !filtered || filter[id] {
			records[id] = object{"kind": "sequence", "fields": item}
		}
		for _, r := range item.Renders {
			child(r.ID, id, "sequenceRender", r.fields(id))
		}
		revs[id] = item.Revision
	}
	return object{"filmID": f.metadata.ID, "revision": f.library.Revision, "records": records, "sequenceRevisions": revs}, nil
}

// Compute change sets only for persistent RPC clients. The hash avoids retaining
// a second copy of all composition sources during a render.
func (f *filmDocument) fingerprints() map[string][32]byte {
	out := map[string][32]byte{}
	snapshot, _ := f.snapshot(nil)
	for id, record := range snapshot["records"].(object) {
		raw, _ := json.Marshal(record)
		out[id] = sha256.Sum256(raw)
	}
	return out
}

func (s session) publish(f *filmDocument, before map[string][32]byte, revision int64, mutation string) {
	after := f.fingerprints()
	changed, deleted := map[string]bool{}, map[string]bool{}
	for id, digest := range after {
		if digest != before[id] {
			changed[id] = true
		}
	}
	for id := range before {
		if _, ok := after[id]; !ok {
			deleted[id] = true
		}
	}
	for id, item := range f.library.Footage {
		for _, entry := range append([]*footage{item}, item.Takes...) {
			if path, err := entry.mediaPath(); err == nil {
				if _, ok := f.mediaChanges[path]; ok {
					changed[id] = true
					changed[entry.ID] = true
				}
			}
		}
	}
	if len(changed)+len(deleted)+len(f.mediaChanges) == 0 {
		return
	}
	seqs, sources := map[string]bool{}, map[string]bool{}
	for id, seq := range f.library.Sequences {
		if changed[id] {
			seqs[id] = true
		}
		for _, track := range seq.Timeline.Tracks {
			for _, clip := range track.Clips {
				_, source, _ := strings.Cut(clip.Source.ID, ":")
				if changed[source] {
					seqs[id] = true
					sources[clip.Source.ID] = true
				}
			}
		}
	}
	ids := func(set map[string]bool) []string {
		if len(set) == 0 {
			return []string{}
		}
		return slices.Sorted(maps.Keys(set))
	}
	event := object{"sessionID": s.id, "originClientID": s.clientID, "previousRevision": revision, "revision": f.library.Revision,
		"changedEntityIDs": ids(changed), "deletedEntityIDs": ids(deleted), "affectedSequenceIDs": ids(seqs), "affectedSourceIDs": ids(sources)}
	if len(f.mediaChanges) > 0 {
		event["mediaPaths"] = slices.Sorted(maps.Keys(f.mediaChanges))
	}
	if mutation != "" {
		event["mutationID"] = mutation
	}
	if s.daemon != nil {
		s.daemon.broadcast(event)
	} else {
		s.notify("document.changed", event)
	}
}
