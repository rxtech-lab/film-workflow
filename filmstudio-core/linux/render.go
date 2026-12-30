package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

var languagePattern = regexp.MustCompile(`^[a-zA-Z0-9]+(-[a-zA-Z0-9]+)*$`)

// Keep these defaults and long-edge presets in sync with TimelineExporter.Options.
// The shorthand flags default to H.264 + AAC. In an explicit options object,
// each absent codec disables its stream.
type renderOptions struct {
	Video, Audio, Container, Resolution, Captions string
}

func exportOptions(p params, t *timeline) (renderOptions, error) {
	o := renderOptions{Container: "mp4", Resolution: "source", Captions: "burnIn"}
	if raw, ok := p["options"]; ok {
		decoder := json.NewDecoder(strings.NewReader(string(raw)))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&o) != nil || (o.Video == "" && o.Audio == "") {
			return o, invalid("Invalid timeline export options")
		}
	} else {
		o.Video = get(p, "preset", "h264")
		o.Container = get(p, "container", "mp4")
		if o.Video == "" || o.Container == "m4a" {
			return o, invalid("Expected h264/hevc and mp4/mov")
		}
		if get(p, "includeAudio", true) {
			o.Audio = "aac"
		}
		if !get(p, "includeCaptions", true) {
			o.Captions = "none"
		}
	}
	if !slices.Contains([]string{"", "h264", "hevc"}, o.Video) || (o.Audio != "" && o.Audio != "aac") {
		return o, invalid("Portable export supports H.264 or HEVC video and AAC audio")
	}
	if len(get(p, "blenderMovies", params{})) != 0 {
		return o, invalid("Portable films cannot verify native 3D film generations. Import a reviewed movie with footage import")
	}
	if !slices.Contains([]string{"mp4", "mov", "m4a"}, o.Container) || !slices.Contains([]string{"burnIn", "embedded", "sidecar", "none"}, o.Captions) {
		return o, invalid("Unsupported container or caption mode")
	}
	edge, known := map[string]int{"source": 0, "p480": 854, "p720": 1280, "p1080": 1920, "p1440": 2560, "p2160": 3840}[o.Resolution]
	if !known {
		return o, invalid("Unsupported resolution")
	}
	if o.Video == "" {
		o.Container, o.Captions = "m4a", "none"
		return o, nil
	}
	if o.Container == "m4a" {
		o.Container = "mp4"
	}
	if edge > 0 {
		scale := float64(edge) / float64(max(t.Width, t.Height))
		even := func(n int) int { return max(2, 2*int(math.Round(float64(n)*scale/2))) }
		t.Width, t.Height = even(t.Width), even(t.Height)
	}
	if t.Width%2 != 0 || t.Height%2 != 0 {
		return o, invalid("Video export requires even dimensions")
	}
	return o, nil
}

func (f *filmDocument) render(ctx context.Context, s *sequence, p params) (object, error) {
	t := s.Timeline
	duration := timelineLength(t)
	if duration <= timeTolerance {
		return nil, invalid("Cannot render an empty timeline")
	}
	plan, err := t.planModifiers()
	if err != nil {
		return nil, err
	}
	options, err := exportOptions(p, &t)
	if err != nil {
		return nil, err
	}
	language := get(p, "language", "")
	captions, container := options.Captions, options.Container
	delivery := captionRequest{SidecarFormat: "srt"}
	if raw, ok := p["captions"]; ok {
		if json.Unmarshal(raw, &delivery) != nil || delivery.SidecarFormat != "srt" && delivery.SidecarFormat != "vtt" {
			return nil, invalid("Expected SRT or WebVTT caption options")
		}
	}
	if !validLanguages(delivery.FileLanguages) || !validLanguages(delivery.TrackLanguages) || !validLanguages([]string{delivery.BurnInLanguage}) {
		return nil, invalid("Invalid caption languages")
	}
	if captions == "sidecar" {
		delivery.SavesFiles = true
		delivery.FileLanguages = delivery.TrackLanguages
	}
	_, external := p["outputDir"]
	dir, err := f.renderDirectory(p, filepath.Join("Renders", "Sequences", s.ID))
	if err != nil {
		return nil, err
	}
	stage, err := os.MkdirTemp(dir, ".render-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(stage)

	args := []string{"-nostdin", "-v", "error", "-filter_complex_threads", "1"}
	color := "black"
	if t.Background != "" {
		color = "0x" + t.Background[1:]
	}
	var graph []string
	if options.Video != "" {
		graph = append(graph, fmt.Sprintf("color=c=%s:s=%dx%d:r=%d:d=%s[base]", color, t.Width, t.Height, t.FPS, decimal(duration)))
	}
	video := "[base]"
	var audio []string
	var subtitleInputs []string
	layers := map[string]string{}
	var subtitles []subtitleClip
	input := 0
	// Earlier video tracks are on top of later ones.
	for i := len(t.Tracks) - 1; i >= 0; i-- {
		lane := t.Tracks[i]
		if !lane.enabled() {
			continue
		}
		for _, c := range lane.Clips {
			if !c.enabled() {
				continue
			}
			item, _ := f.source(c.Source.ID)
			if item.MediaKind == "captions" {
				if !lane.Muted {
					subtitles = append(subtitles, subtitleClip{item, c})
				}
				continue
			}
			withAudio := item.HasAudio && !lane.Muted && options.Audio != ""
			if (lane.Kind == "audio" || options.Video == "") && !withAudio {
				continue
			}
			var inputPath string
			if item.Kind == "remotion" {
				inputPath = layers[item.ID]
				if inputPath == "" {
					dir, err := os.MkdirTemp(stage, "layer-")
					if err != nil {
						return nil, err
					}
					files, _ := item.sources(language)
					inputPath, err = renderSources(ctx, dir, files, "render", ".mov", 0)
					if err != nil {
						return nil, err
					}
					layers[item.ID] = inputPath
				}
			} else {
				path, err := item.mediaPath()
				if err != nil {
					return nil, err
				}
				info, err := f.root.Lstat(path)
				if err != nil {
					return nil, err
				}
				if !info.Mode().IsRegular() {
					return nil, invalid("Expected a regular file for imported media")
				}
				inputPath = filepath.Join(f.path, path)
			}
			args = append(args, "-threads", "2", "-protocol_whitelist", "file", "-format_whitelist", mediaFormats, "-i", inputPath)
			if options.Video != "" && lane.Kind != "audio" && (item.MediaKind == "video" || item.MediaKind == "image") {
				picture, output := plan.picture(t, c, item, input, video)
				graph = append(graph, picture...)
				video = output
			}
			if withAudio {
				label := fmt.Sprintf("[a%d]", input)
				graph = append(graph, fmt.Sprintf("[%d:a:0]atrim=start=%s:duration=%s,%sasetpts=PTS-STARTPTS,aresample=48000,volume=%s,adelay=%dS:all=1%s",
					input, decimal(c.InPoint), decimal(c.sourceDuration()), audioTiming(c), decimal(uniformValue(c.Volume)), int64(math.Round(c.Start*48000)), label))
				audio = append(audio, label)
			}
			input++
		}
		if options.Video != "" {
			fades, output := plan.colorFades(t, i, video)
			graph = append(graph, fades...)
			video = output
		}
	}
	delivery.narrow(subtitles)
	subtitle := func(code, format string) (string, error) {
		var cues []cue
		for _, sub := range subtitles {
			cues = append(cues, clipCues(sub.item.localized(code), sub.clip)...)
		}
		if len(cues) == 0 {
			return "", nil
		}
		slices.SortStableFunc(cues, func(a, b cue) int { return cmpTime(a.Start, b.Start) })
		file, err := os.CreateTemp(stage, "captions-*."+format)
		if err != nil {
			return "", err
		}
		return file.Name(), errors.Join(writeCaptions(file, cues, format), file.Close())
	}
	if captions == "burnIn" && len(subtitles) > 0 {
		// A fixed basename in the private staging directory keeps film paths out of filter syntax.
		active, err := burnCaptions(filepath.Join(stage, "captions.ass"), t, subtitles, delivery, language)
		if err != nil {
			return nil, err
		}
		if active {
			graph = append(graph, video+"ass=filename=captions.ass[captioned]")
			video = "[captioned]"
		}
	}
	if captions == "embedded" {
		for _, code := range delivery.TrackLanguages {
			path, err := subtitle(code, "srt")
			if err != nil {
				return nil, err
			}
			if path != "" {
				args = append(args, "-f", "srt", "-i", path)
				subtitleInputs = append(subtitleInputs, code)
			}
		}
	}
	if len(audio) != 0 {
		graph = append(graph, fmt.Sprintf("%samix=inputs=%d:normalize=0,apad[aout]", strings.Join(audio, ""), len(audio)))
	}
	if options.Video == "" && len(audio) == 0 {
		return nil, invalid("No enabled audio to export")
	}
	args = append(args, "-filter_complex", strings.Join(graph, ";"))
	if options.Video != "" {
		codec := map[string]string{"h264": "libx264", "hevc": "libx265"}[options.Video]
		args = append(args, "-map", video, "-c:v", codec, "-pix_fmt", "yuv420p", "-threads", "2", "-preset", "fast")
	}
	if len(audio) != 0 {
		args = append(args, "-map", "[aout]", "-c:a", "aac")
	}
	for i, code := range subtitleInputs {
		args = append(args, "-map", fmt.Sprintf("%d:s:0", input+i), fmt.Sprintf("-c:s:%d", i), "mov_text")
		if code != "" {
			args = append(args, fmt.Sprintf("-metadata:s:s:%d", i), "title="+code)
		}
	}
	tmp := filepath.Join(stage, "output."+container)
	args = append(args, "-t", decimal(duration), "-movflags", "+faststart", tmp)
	if _, err := ffCommandIn(ctx, stage, "ffmpeg", args...); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	version := s.Versions + 1
	stem := fmt.Sprintf("v%03d", version)
	if external {
		stem, err = externalStem(dir, s.Name, container)
		if err != nil {
			return nil, err
		}
	}
	path := filepath.Join(dir, stem+"."+container)
	var published []string
	committed := false
	defer func() {
		if !committed {
			for _, path := range published {
				_ = os.Remove(path)
			}
		}
	}()
	sidecars := []string{}
	if delivery.SavesFiles {
		for _, code := range delivery.FileLanguages {
			src, err := subtitle(code, delivery.SidecarFormat)
			if err != nil {
				return nil, err
			}
			if src == "" {
				continue
			}
			if code == "" {
				code = "original"
			}
			dest := filepath.Join(dir, fmt.Sprintf("%s.%s.%s", stem, code, delivery.SidecarFormat))
			if err := os.Link(src, dest); err != nil {
				return nil, err
			}
			sidecars = append(sidecars, dest)
			published = append(published, dest)
		}
	}
	if err := os.Link(tmp, path); err != nil {
		return nil, err
	}
	published = append(published, path)
	slices.Sort(sidecars)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	result := object{"path": path, "sequenceID": s.ID, "sequenceRevision": s.Revision, "language": language, "duration": duration, "captionFiles": sidecars}
	if !external {
		id, err := f.saveRender(ctx, s, version, t, options, language, duration, path, sidecars)
		if err != nil {
			return nil, err
		}
		result["renderID"], result["version"] = id, version
	}
	committed = true
	return result, nil
}

// Apple measures offsets in canvas fractions, with positive Y pointing up.
// FFmpeg overlays use a top-left origin and crop at the canvas boundary.
func picturePlacement(t timeline, x *clipTransform) (string, string) {
	if x == nil {
		x = &clipTransform{Fit: "fit"}
	}
	scale := uniformValue(x.Scale)
	even := func(n int) int { return max(2, int(math.Round(float64(n)*scale/2))*2) }
	size := fmt.Sprintf("scale=%d:%d", even(t.Width), even(t.Height))
	if x.Fit != "stretch" {
		direction := "decrease"
		if x.Fit == "fill" {
			direction = "increase"
		}
		size += ":force_original_aspect_ratio=" + direction + ":force_divisible_by=2"
	}
	position := fmt.Sprintf("x=(W-w)/2+(%s)*W:y=(H-h)/2-(%s)*H", decimal(x.OffsetX), decimal(x.OffsetY))
	return size, position
}

// Keep atempo stages between 0.5 and 2 to avoid dropping samples at high rates.
func audioTiming(c clip) string {
	var filters strings.Builder
	if c.Reversed {
		filters.WriteString("areverse,")
	}
	rate := c.rate()
	for rate > 2 {
		filters.WriteString("atempo=2,")
		rate /= 2
	}
	for rate < 0.5 {
		filters.WriteString("atempo=0.5,")
		rate *= 2
	}
	if rate != 1 {
		filters.WriteString("atempo=" + decimal(rate) + ",")
	}
	return filters.String()
}

func clipCues(cues []cue, c clip) []cue {
	var result []cue
	start := int64(math.Round(c.Start * 1000))
	end := int64(math.Round(c.end() * 1000))
	for _, cue := range cues {
		from := (float64(cue.Start)/1000 - c.InPoint) / c.rate()
		to := (float64(cue.End)/1000 - c.InPoint) / c.rate()
		if c.Reversed {
			from, to = c.Duration-to, c.Duration-from
		}
		cue.Start = max(start, int64(math.Round((c.Start+from)*1000)))
		cue.End = min(end, int64(math.Round((c.Start+to)*1000)))
		if cue.End > cue.Start {
			result = append(result, cue)
		}
	}
	return result
}
