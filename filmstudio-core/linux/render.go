package main

import (
	"context"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

func (f *filmDocument) render(ctx context.Context, s *sequence, p params) (object, error) {
	t := s.Timeline
	duration := timelineLength(t)
	if duration <= timeTolerance {
		return nil, invalid("Cannot render an empty timeline")
	}
	if t.Width%2 != 0 || t.Height%2 != 0 {
		return nil, invalid("H.264 export requires even dimensions")
	}
	container := get(p, "container", "mp4")
	if container != "mp4" && container != "mov" {
		return nil, invalid("Expected mp4 or mov")
	}
	dir := get(p, "outputDir", "")
	if dir == "" {
		if !uuidPattern.MatchString(s.ID) {
			return nil, invalid("Invalid sequence ID")
		}
		local := filepath.Join("Renders", "Sequences", s.ID)
		if err := f.root.MkdirAll(local, 0700); err != nil {
			return nil, err
		}
		dir = filepath.Join(f.path, local)
	}
	dir, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(dir, 0755); err != nil {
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
	graph := []string{fmt.Sprintf("color=c=%s:s=%dx%d:r=%d:d=%s[base]", color, t.Width, t.Height, t.FPS, decimal(duration))}
	video := "[base]"
	var audio []string
	var cues []cue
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
				if get(p, "includeCaptions", true) && !lane.Muted {
					cues = append(cues, clipCues(item.Cues, c)...)
				}
				continue
			}
			withAudio := item.HasAudio && !lane.Muted && get(p, "includeAudio", true)
			if item.MediaKind == "audio" && !withAudio {
				continue
			}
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
			args = append(args, "-threads", "2", "-protocol_whitelist", "file", "-format_whitelist", mediaFormats, "-i", filepath.Join(f.path, path))
			if item.MediaKind == "video" || item.MediaKind == "image" {
				prefix, in := "", c.InPoint
				if item.MediaKind == "image" {
					prefix, in = fmt.Sprintf("loop=loop=-1:size=1:start=0,setpts=N/(%d*TB),", t.FPS), 0
				}
				graph = append(graph, fmt.Sprintf("[%d:V:0]%strim=start=%s:duration=%s,setpts=PTS-STARTPTS+%s/TB,"+
					"fps=%d,scale=%d:%d:force_original_aspect_ratio=decrease:force_divisible_by=2,"+
					"format=yuva420p,pad=%d:%d:(ow-iw)/2:(oh-ih)/2:color=black@0,setsar=1,colorchannelmixer=aa=%s[v%d]", input, prefix, decimal(in), decimal(c.Duration), decimal(c.Start),
					t.FPS, t.Width, t.Height, t.Width, t.Height, decimal(uniformValue(c.Opacity)), input))
				layer := fmt.Sprintf("[layer%d]", input)
				graph = append(graph, fmt.Sprintf("%s[v%d]overlay=eof_action=pass:repeatlast=0:enable='gte(t,%s)*lt(t,%s)'%s", video, input, decimal(c.Start), decimal(c.end()), layer))
				video = layer
			}
			if withAudio {
				label := fmt.Sprintf("[a%d]", input)
				graph = append(graph, fmt.Sprintf("[%d:a:0]atrim=start=%s:duration=%s,asetpts=PTS-STARTPTS,aresample=48000,volume=%s,adelay=%dS:all=1%s",
					input, decimal(c.InPoint), decimal(c.Duration), decimal(uniformValue(c.Volume)), int64(math.Round(c.Start*48000)), label))
				audio = append(audio, label)
			}
			input++
		}
	}
	if len(cues) != 0 {
		slices.SortStableFunc(cues, func(a, b cue) int { return cmpTime(a.Start, b.Start) })
		path := filepath.Join(stage, "captions.srt")
		file, err := os.Create(path)
		if err != nil {
			return nil, err
		}
		err = writeSRT(file, cues)
		if err = errors.Join(err, file.Close()); err != nil {
			return nil, err
		}
		args = append(args, "-f", "srt", "-i", path)
	}
	if len(audio) != 0 {
		graph = append(graph, fmt.Sprintf("%samix=inputs=%d:normalize=0,apad[aout]", strings.Join(audio, ""), len(audio)))
	}
	args = append(args, "-filter_complex", strings.Join(graph, ";"), "-map", video, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-threads", "2", "-preset", "fast")
	if len(audio) != 0 {
		args = append(args, "-map", "[aout]", "-c:a", "aac")
	}
	if len(cues) != 0 {
		args = append(args, "-map", fmt.Sprintf("%d:s:0", input), "-c:s", "mov_text")
	}
	tmp := filepath.Join(stage, "output."+container)
	args = append(args, "-t", decimal(duration), "-movflags", "+faststart", tmp)
	if _, err := ffCommand(ctx, "ffmpeg", args...); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	s.Versions++
	path := filepath.Join(dir, fmt.Sprintf("Render-%d-%s.%s", s.Versions, newID(), container))
	if err := os.Rename(tmp, path); err != nil {
		return nil, err
	}
	if err := f.commit(); err != nil {
		_ = os.Remove(path)
		return nil, err
	}
	return object{"path": path, "sequenceID": s.ID, "version": s.Versions, "duration": duration}, nil
}

func clipCues(cues []cue, c clip) []cue {
	var result []cue
	in := int64(math.Round(c.InPoint * 1000))
	start := int64(math.Round(c.Start * 1000))
	end := int64(math.Round(c.end() * 1000))
	for _, cue := range cues {
		cue.Start = max(start, start+cue.Start-in)
		cue.End = min(end, start+cue.End-in)
		if cue.End > cue.Start {
			result = append(result, cue)
		}
	}
	return result
}
