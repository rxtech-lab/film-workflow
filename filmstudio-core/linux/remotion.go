package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const entryFile = "src/Composition.tsx"
const defaultComposition = `import {AbsoluteFill} from "remotion";
export const COMPOSITION_FPS = 30;
export const COMPOSITION_DURATION_IN_FRAMES = 150;
export const COMPOSITION_WIDTH = 1920;
export const COMPOSITION_HEIGHT = 1080;
export const MyComposition = () => <AbsoluteFill style={{backgroundColor:"black", color:"white"}}>FlowcyCut</AbsoluteFill>;
`

type sources map[string]string

func scaffold(source string) sources {
	return sources{
		entryFile:      source,
		"src/index.ts": "import {registerRoot} from 'remotion';\nimport {RemotionRoot} from './Root';\nregisterRoot(RemotionRoot);\n",
		"src/Root.tsx": `import {Composition} from "remotion";
import {MyComposition, COMPOSITION_FPS, COMPOSITION_DURATION_IN_FRAMES, COMPOSITION_WIDTH, COMPOSITION_HEIGHT} from "./Composition";
export const RemotionRoot = () => <Composition id="Main" component={MyComposition}
  durationInFrames={COMPOSITION_DURATION_IN_FRAMES} fps={COMPOSITION_FPS}
  width={COMPOSITION_WIDTH} height={COMPOSITION_HEIGHT} />;
`,
	}
}

func (item *footage) sources(language string) (sources, string) {
	if files := item.Projects[language]; files != nil {
		return files, language
	}
	return item.Projects[""], ""
}

func sourcePath(path string) bool {
	return filepath.IsLocal(path) && filepath.Clean(path) == path && strings.HasPrefix(path, "src/") && !strings.ContainsAny(path, "\\\x00")
}

func (f *filmDocument) remotion(ctx context.Context, m method, p params) (object, error) {
	item := f.library.Footage[strings.ToUpper(get(p, "footageID", ""))]
	if item == nil || item.Kind != "remotion" || item.Projects[""] == nil {
		return nil, invalid("Remotion project not found")
	}
	lang := get(p, "language", "")
	files, effective := item.sources(lang)
	result := object{"footageID": item.ID, "language": effective}
	switch m.Name {
	case "remotion.readFiles":
		paths := slices.Sorted(maps.Keys(files))
		if raw, ok := p["paths"]; ok && json.Unmarshal(raw, &paths) != nil {
			return nil, invalid("Expected paths")
		}
		list := make([]object, 0, len(paths))
		for _, path := range paths {
			text, ok := files[path]
			if !ok {
				return nil, invalid("File not found: " + path)
			}
			list = append(list, object{"path": path, "source": text})
		}
		result["files"] = list
		return result, nil
	case "remotion.render", "remotion.screenshot":
		return f.renderProject(ctx, item, files, effective, p, m.Name == "remotion.screenshot")
	}
	// All sources live in the same atomic document commit. Invalid edits never
	// change the persisted files, even for a new translation.
	files = maps.Clone(files)
	paths, deleted := []string{}, []string{}
	switch m.Name {
	case "remotion.edit":
		files[entryFile] = get(p, "source", "")
		result["path"] = entryFile
	case "remotion.writeFiles":
		var writes []struct {
			Path   string
			Source *string
		}
		if json.Unmarshal(p["files"], &writes) != nil || (p["deletePaths"] != nil && json.Unmarshal(p["deletePaths"], &deleted) != nil) {
			return nil, invalid("Expected files and deletePaths")
		}
		for _, w := range writes {
			if !sourcePath(w.Path) || w.Source == nil || slices.Contains(paths, w.Path) {
				return nil, invalid("Invalid or duplicate source file")
			}
			files[w.Path] = *w.Source
			paths = append(paths, w.Path)
		}
		for _, path := range deleted {
			_, found := files[path]
			if !sourcePath(path) || !found || slices.Contains(paths, path) || path == entryFile || path == "src/index.ts" || path == "src/Root.tsx" {
				return nil, invalid("Invalid deletion: " + path)
			}
			delete(files, path)
		}
	case "remotion.editFiles":
		var edits []struct {
			Path, OldString string
			NewString       *string
		}
		if json.Unmarshal(p["edits"], &edits) != nil || len(edits) == 0 {
			return nil, invalid("Expected edits")
		}
		for _, e := range edits {
			if !sourcePath(e.Path) || e.OldString == "" || e.NewString == nil || strings.Count(files[e.Path], e.OldString) != 1 {
				return nil, invalid("Expected exactly one match in " + e.Path)
			}
			files[e.Path] = strings.Replace(files[e.Path], e.OldString, *e.NewString, 1)
			if !slices.Contains(paths, e.Path) {
				paths = append(paths, e.Path)
			}
		}
	default:
		return nil, invalid("Unknown Remotion operation")
	}
	if m.Name != "remotion.edit" {
		result["paths"], result["deletedPaths"] = paths, deleted
	}
	result["language"] = lang
	item.Projects[lang] = files
	if lang == "" {
		item.CompositionSource = files[entryFile]
		item.Duration = compositionDuration(item.CompositionSource)
	}
	return result, f.commit()
}

var compositionNumber = regexp.MustCompile(`(?m)\bconst\s+COMPOSITION_(DURATION_IN_FRAMES|FPS|WIDTH|HEIGHT)\s*=\s*([0-9]+)\b`)

func compositionDuration(source string) float64 {
	duration, fps := 150.0, 30.0
	for _, match := range compositionNumber.FindAllStringSubmatch(source, -1) {
		n, _ := strconv.ParseFloat(match[2], 64)
		switch match[1] {
		case "DURATION_IN_FRAMES":
			duration = n
		case "FPS":
			fps = n
		}
	}
	if fps > 0 && duration > 0 && durationValid(duration/fps) {
		return duration / fps
	}
	return 5
}

type movieVersion struct {
	ID        string `json:"renderID"`
	Hash      string `json:"sourceHash"`
	Extension string `json:"extension"`
}

func (f *filmDocument) renderProject(ctx context.Context, item *footage, files sources, lang string, p params, still bool) (object, error) {
	if files == nil {
		return nil, invalid("Missing composition sources")
	}
	files = maps.Clone(files)
	for key, limit := range map[string]int{"width": 16384, "height": 16384, "fps": 240} {
		if p[key] == nil {
			continue
		}
		v := get(p, key, 0)
		if v < 1 || v > limit || (key != "fps" && v < 2) {
			return nil, invalid("Invalid composition " + key)
		}
		// Override the scaffold's composition settings without modifying user source.
		symbol := "COMPOSITION_" + strings.ToUpper(key)
		root := files["src/Root.tsx"]
		setting := key + "={" + symbol + "}"
		if !strings.Contains(root, setting) {
			return nil, invalid("Set " + key + " in the custom Root.tsx")
		}
		files["src/Root.tsx"] = strings.ReplaceAll(root, setting, key+"={"+strconv.Itoa(v)+"}")
	}
	folder := filepath.Join("Renders", "Remotion", item.ID)
	dir, err := f.renderDirectory(p, folder)
	if err != nil {
		return nil, err
	}
	frame := get(p, "frame", 0)
	if frame < 0 {
		return nil, invalid("Invalid frame")
	}
	command, ext := "render", ".mp4"
	if still {
		command, ext = "still", ".png"
	} else if get(p, "preserveAlpha", false) {
		ext = ".mov"
	}
	data, _ := json.Marshal([]any{files, lang, ext, coreVersion})
	hash := fmt.Sprintf("%x", sha256.Sum256(data))
	if !still && !get(p, "force", false) {
		for i := len(item.Renders) - 1; i >= 0; i-- {
			r := item.Renders[i]
			if r.Hash == hash && uuidPattern.MatchString(r.ID) && r.Extension == ext {
				path := filepath.Join(dir, r.ID+ext)
				if info, err := os.Lstat(path); err == nil && info.Mode().IsRegular() && info.Size() > 0 {
					return object{"renderID": r.ID, "path": path, "version": i + 1, "cached": true}, nil
				}
			}
		}
	}
	tmp, err := os.MkdirTemp(dir, ".motion-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	output, err := renderSources(ctx, tmp, files, command, ext, frame)
	if err != nil {
		return nil, err
	}
	id := newID()
	path := filepath.Join(dir, id+ext)
	if still {
		path = filepath.Join(dir, fmt.Sprintf("frame-%d-%s.png", frame, id))
	}
	if err := os.Link(output, path); err != nil {
		return nil, err
	}
	if still {
		return object{"footageID": item.ID, "language": lang, "path": path}, nil
	}
	item.Renders = append(item.Renders, movieVersion{id, hash, ext})
	if err := f.commit(); err != nil {
		_ = os.Remove(path)
		return nil, err
	}
	return object{"renderID": id, "path": path, "version": len(item.Renders), "cached": false}, nil
}

// Timeline layers are temporary inputs. Only remotion.render publishes a
// version, so cancelling an export cannot leave extra renders in the library.
func renderSources(ctx context.Context, tmp string, files sources, command, ext string, frame int) (string, error) {
	for path, source := range files {
		if !sourcePath(path) {
			return "", invalid("Invalid stored source path")
		}
		file := filepath.Join(tmp, path)
		if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
			return "", err
		}
		if err := os.WriteFile(file, []byte(source), 0600); err != nil {
			return "", err
		}
	}
	output := filepath.Join(tmp, "render"+ext)
	args := []string{command, "src/index.ts", "Main", output}
	if command == "still" {
		args = append(args, "--frame="+strconv.Itoa(frame))
	} else if ext == ".mov" {
		args = append(args, "--codec=prores4444")
	}
	if err := runMotion(ctx, tmp, args, false); err != nil {
		return "", err
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if info, err := os.Lstat(output); err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return "", fmt.Errorf("Missing MotionSwift output")
	}
	return output, nil
}
