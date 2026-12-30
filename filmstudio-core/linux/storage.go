package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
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
	path     string
	root     *os.Root
	metadata metadata
	library  library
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

func (s session) dispatch(ctx context.Context, filmPath string, m method, p params) (any, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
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
		return nil, invalid("This command requires a portable Linux film. Use --apple-host for an existing SwiftData project.")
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
		return f.info(), nil
	}
	if m.Name == "workspace.save" {
		return object{"saved": true}, writeAtomic(root, "Workspace.json", p["layout"])
	}
	if m.Name == "document.snapshot" {
		return f.snapshot(p)
	}
	return f.edit(ctx, m, p)
}

func (f *filmDocument) commit() error {
	f.library.Revision++
	return writeAtomic(f.root, "Portable.json", f.library)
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
	revs := map[string]int64{}
	for id, item := range f.library.Footage {
		if !filtered || filter[id] {
			records[id] = object{"kind": item.Kind, "fields": item}
		}
	}
	for id, item := range f.library.Sequences {
		if !filtered || filter[id] {
			records[id] = object{"kind": "sequence", "fields": item}
		}
		revs[id] = item.Revision
	}
	return object{"filmID": f.metadata.ID, "revision": f.library.Revision, "records": records, "sequenceRevisions": revs}, nil
}
