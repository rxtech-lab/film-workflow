package main

import (
	"context"
	"encoding/json"
	"math"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

type clipSource struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
	Name string `json:"displayName"`
}

type clip struct {
	ID       string     `json:"id"`
	Source   clipSource `json:"source"`
	Start    float64    `json:"start"`
	Duration float64    `json:"duration"`
	InPoint  float64    `json:"inPoint"`
	Enabled  *bool      `json:"isEnabled,omitempty"`
	Volume   *float64   `json:"volume,omitempty"`
	Opacity  *float64   `json:"opacity,omitempty"`
}

func (c clip) end() float64  { return c.Start + c.Duration }
func (c clip) enabled() bool { return c.Enabled == nil || *c.Enabled }

func uniformValue(value *float64) float64 {
	if value == nil {
		return 1
	}
	return *value
}

type track struct {
	ID      string `json:"id"`
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	Clips   []clip `json:"clips"`
	Muted   bool   `json:"isMuted"`
	Enabled *bool  `json:"isEnabled,omitempty"`
}

func (t track) enabled() bool { return t.Enabled == nil || *t.Enabled }

type timeline struct {
	ID         string  `json:"id"`
	Width      int     `json:"width"`
	Height     int     `json:"height"`
	FPS        int     `json:"fps"`
	Tracks     []track `json:"tracks"`
	Background string  `json:"backgroundHex,omitempty"`
}

var backgroundColor = regexp.MustCompile(`^#[a-fA-F0-9]{6}$`)

type sequence struct {
	ID           string                     `json:"id"`
	Name         string                     `json:"name"`
	Revision     int64                      `json:"sequenceRevision"`
	Timeline     timeline                   `json:"timeline"`
	Versions     int64                      `json:"renderVersion"`
	LastMutation string                     `json:"lastMutation,omitempty"`
	LastEdit     map[string]json.RawMessage `json:"lastEdit,omitempty"`
}

const timeTolerance = 0.000001

func durationValid(value float64) bool { return value >= 0 && value <= 86400 }

func laneFor(source string) string {
	switch source {
	case "image", "video":
		return "video"
	case "captions":
		return "caption"
	default:
		return "audio"
	}
}

func (f *filmDocument) source(id string) (*footage, string) {
	prefix, uuid, ok := strings.Cut(id, ":")
	if !ok || !uuidPattern.MatchString(uuid) {
		return nil, ""
	}
	uuid = strings.ToUpper(uuid)
	item := f.library.Footage[uuid]
	if item == nil || item.Kind != prefix {
		return nil, ""
	}
	return item, prefix + ":" + uuid
}

func (f *filmDocument) validateTimeline(t *timeline) error {
	if t.Width < 1 || t.Width > 16384 || t.Height < 1 || t.Height > 16384 || t.FPS < 1 || t.FPS > 240 {
		return invalid("Invalid timeline dimensions or frame rate")
	}
	if t.Tracks == nil || !uuidPattern.MatchString(t.ID) {
		return invalid("Invalid timeline")
	}
	if t.Background != "" && !backgroundColor.MatchString(t.Background) {
		return invalid("Expected backgroundHex in #RRGGBB format")
	}
	ids := make(map[string]bool)
	for i := range t.Tracks {
		lane := &t.Tracks[i]
		lane.ID = strings.ToUpper(lane.ID)
		if !uuidPattern.MatchString(lane.ID) || ids[lane.ID] || !slices.Contains([]string{"video", "audio", "caption"}, lane.Kind) {
			return invalid("Invalid track ID or kind")
		}
		ids[lane.ID] = true
		if lane.Clips == nil {
			lane.Clips = []clip{}
		}
		slices.SortStableFunc(lane.Clips, func(a, b clip) int {
			if a.Start < b.Start {
				return -1
			}
			if a.Start > b.Start {
				return 1
			}
			return 0
		})
		var end float64
		for j := range lane.Clips {
			c := &lane.Clips[j]
			c.ID = strings.ToUpper(c.ID)
			item, sourceID := f.source(c.Source.ID)
			if !uuidPattern.MatchString(c.ID) || ids[c.ID] || item == nil || lane.Kind != laneFor(item.MediaKind) {
				return invalid("Invalid clip ID, source or track")
			}
			if !durationValid(c.Start) || !durationValid(c.end()) || !durationValid(c.InPoint) || c.Start < end-timeTolerance || c.Duration <= timeTolerance ||
				(item.MediaKind != "image" && c.InPoint+c.Duration > item.Duration+timeTolerance) {
				return invalid("Overlapping clip or clip outside timeline or media bounds")
			}
			if opacity, volume := uniformValue(c.Opacity), uniformValue(c.Volume); opacity < 0 || opacity > 1 || volume < 0 || volume > 4 {
				return invalid("Opacity must be between 0 and 1 and volume between 0 and 4")
			}
			c.Source = clipSource{sourceID, item.MediaKind, item.Name}
			ids[c.ID] = true
			end = c.end()
		}
	}
	return nil
}

func sequenceInfo(s *sequence, revision int64) object {
	return object{"sequenceID": s.ID, "timeline": s.Timeline, "revision": revision, "sequenceRevision": s.Revision}
}

func (f *filmDocument) sequenceCommand(ctx context.Context, m method, p params) (any, error) {
	s := f.library.Sequences[strings.ToUpper(get(p, "sequenceID", ""))]
	if m.Name == "sequence.create" {
		width, height := get(p, "width", int64(1920)), get(p, "height", int64(1080))
		fps := get(p, "fps", int64(30))
		if width < 1 || width > 16384 || height < 1 || height > 16384 || fps < 1 || fps > 240 {
			return nil, invalid("Invalid timeline dimensions or frame rate")
		}
		s = &sequence{ID: newID(), Name: get(p, "name", "Sequence"), Timeline: timeline{ID: newID(),
			Width: int(width), Height: int(height), FPS: int(fps), Tracks: []track{
				{ID: newID(), Kind: "video", Name: "V1"}, {ID: newID(), Kind: "audio", Name: "A1"}, {ID: newID(), Kind: "caption", Name: "C1"},
			}}}
		if err := f.validateTimeline(&s.Timeline); err != nil {
			return nil, err
		}
		f.library.Sequences[s.ID] = s
		return sequenceInfo(s, f.library.Revision+1), f.commit()
	}
	if s == nil {
		return nil, invalid("Unknown sequence")
	}
	if err := f.validateTimeline(&s.Timeline); err != nil {
		return nil, err
	}
	mutation := get(p, "mutationID", "")
	if m.Name == "sequence.applyEdit" && mutation != "" && mutation == s.LastMutation {
		old, _ := json.Marshal(s.LastEdit)
		current, _ := json.Marshal(p)
		if string(old) != string(current) {
			return nil, invalid("mutationID reused")
		}
		return sequenceInfo(s, f.library.Revision), nil
	}
	if expected := get(p, "expectedSequenceRevision", s.Revision); expected != s.Revision {
		return nil, &rpcError{Code: -32020, Message: "sequence.conflict", Data: sequenceInfo(s, f.library.Revision)}
	}
	if m.Name == "sequence.render" {
		return f.render(ctx, s, p)
	}
	if m.Name == "sequence.previewSnapshot" {
		return f.preview(s)
	}
	lane := -1
	target := get(p, "trackID", "")
	if target != "" {
		lane = slices.IndexFunc(s.Timeline.Tracks, func(t track) bool { return t.ID == strings.ToUpper(target) || t.Name == target })
		if lane == -1 {
			return nil, invalid("Unknown track")
		}
	}
	answer := object{}
	switch m.Name {
	case "sequence.addClip":
		item, sourceID := f.source(get(p, "sourceID", ""))
		if item == nil {
			return nil, invalid("Unknown sourceID")
		}
		if lane == -1 {
			lane = slices.IndexFunc(s.Timeline.Tracks, func(t track) bool { return t.Kind == laneFor(item.MediaKind) })
		}
		if lane == -1 {
			return nil, invalid("No compatible track")
		}
		track := &s.Timeline.Tracks[lane]
		var end float64
		if len(track.Clips) > 0 {
			end = track.Clips[len(track.Clips)-1].end()
		}
		inPoint := get(p, "inPoint", float64(0))
		natural := item.Duration - inPoint
		if item.MediaKind == "image" {
			natural = 5
		}
		c := clip{ID: newID(), Source: clipSource{ID: sourceID}, Start: get(p, "start", end), Duration: get(p, "duration", natural), InPoint: inPoint}
		if get(p, "ripple", false) {
			for i := range track.Clips {
				if track.Clips[i].Start >= c.Start {
					track.Clips[i].Start += c.Duration
				}
			}
		}
		track.Clips = append(track.Clips, c)
		answer["clipID"], answer["trackID"] = c.ID, track.ID
	case "sequence.applyEdit":
		var t timeline
		decoder := json.NewDecoder(strings.NewReader(string(p["timeline"])))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&t); err != nil {
			return nil, invalid("Invalid or unsupported timeline field: " + err.Error())
		}
		if mutation == "" || !strings.EqualFold(t.ID, s.Timeline.ID) {
			return nil, invalid("Expected mutationID and matching timeline ID")
		}
		s.Timeline = t
	case "sequence.closeGap":
		if err := f.closeGap(&s.Timeline, lane, p); err != nil {
			return nil, err
		}
	case "sequence.get", "sequence.findGaps":
	}
	if m.Mutating {
		if err := f.validateTimeline(&s.Timeline); err != nil {
			return nil, err
		}
		s.Revision++
		s.LastMutation, s.LastEdit = mutation, nil
		if mutation != "" {
			s.LastEdit = p
		}
		if err := f.commit(); err != nil {
			return nil, err
		}
	}
	if m.Name == "sequence.findGaps" || m.Name == "sequence.closeGap" {
		answer["gaps"], answer["blankPicture"] = listGaps(s.Timeline, lane)
	}
	for key, value := range sequenceInfo(s, f.library.Revision) {
		answer[key] = value
	}
	return answer, nil
}

func (f *filmDocument) preview(s *sequence) (object, error) {
	sources := object{}
	for _, track := range s.Timeline.Tracks {
		for _, clip := range track.Clips {
			item, id := f.source(clip.Source.ID)
			if _, issued := sources[id]; issued {
				continue
			}
			source := object{"kind": item.MediaKind, "duration": item.Duration}
			if item.Kind == "caption" {
				cues := make([]object, 0, len(item.Cues))
				for _, cue := range item.Cues {
					cues = append(cues, object{"start": float64(cue.Start) / 1000, "end": float64(cue.End) / 1000,
						"text": cue.Text, "translations": object{}})
				}
				source["cues"] = cues
			} else {
				path, err := item.mediaPath()
				if err != nil {
					return nil, err
				}
				if info, err := f.root.Lstat(path); err == nil && info.Mode().IsRegular() {
					source["path"] = filepath.Join(f.path, path)
				} else {
					source["failure"] = "missing"
				}
			}
			sources[id] = source
		}
	}
	return object{"sequenceID": s.ID, "sequenceRevision": s.Revision, "previewRevision": f.library.Revision,
		"language": "", "timeline": s.Timeline, "sources": sources}, nil
}

type gap struct {
	start, end float64
	next       int
}

func trackGaps(t track, duration float64) []gap {
	if !t.enabled() || len(t.Clips) == 0 {
		return nil
	}
	var result []gap
	var position float64
	for i, c := range t.Clips {
		if !c.enabled() {
			continue
		}
		if c.Start-position > timeTolerance {
			result = append(result, gap{position, c.Start, i})
		}
		position = c.end()
	}
	if duration-position > timeTolerance {
		result = append(result, gap{position, duration, len(t.Clips)})
	}
	return result
}

func timelineLength(t timeline) float64 {
	var duration float64
	for _, lane := range t.Tracks {
		if !lane.enabled() {
			continue
		}
		for _, c := range lane.Clips {
			if c.enabled() {
				duration = math.Max(duration, c.end())
			}
		}
	}
	return duration
}

func listGaps(t timeline, selected int) ([]object, []object) {
	result, blank := []object{}, []object{}
	duration := timelineLength(t)
	var picture []clip
	for i, lane := range t.Tracks {
		if lane.Kind == "video" && lane.enabled() {
			for _, c := range lane.Clips {
				if c.enabled() {
					picture = append(picture, c)
				}
			}
		}
		if selected != -1 && selected != i {
			continue
		}
		for _, g := range trackGaps(lane, duration) {
			result = append(result, object{"trackID": lane.ID, "start": g.start, "end": g.end, "duration": g.end - g.start, "issues": []string{}})
		}
	}
	slices.SortFunc(picture, func(a, b clip) int {
		if a.Start < b.Start {
			return -1
		}
		if a.Start > b.Start {
			return 1
		}
		return 0
	})
	var end float64
	for _, c := range picture {
		if c.Start-end > timeTolerance {
			blank = append(blank, object{"start": end, "end": c.Start})
		}
		end = math.Max(end, c.end())
	}
	if duration-end > timeTolerance {
		blank = append(blank, object{"start": end, "end": duration})
	}
	return result, blank
}

func (f *filmDocument) closeGap(t *timeline, selected int, p params) error {
	fill := get(p, "fill", "ripple")
	if !slices.Contains([]string{"ripple", "extend_previous", "extend_next"}, fill) {
		return invalid("Unknown gap fill")
	}
	position := get(p, "start", float64(-1))
	duration := timelineLength(*t)
	for i := range t.Tracks {
		if selected != -1 && selected != i {
			continue
		}
		lane := &t.Tracks[i]
		for _, g := range trackGaps(*lane, duration) {
			if position != -1 && (position < g.start || position >= g.end) {
				continue
			}
			length := g.end - g.start
			switch fill {
			case "ripple":
				if g.next == len(lane.Clips) {
					continue
				}
				for j := g.next; j < len(lane.Clips); j++ {
					lane.Clips[j].Start -= length
				}
			case "extend_previous":
				previous := slices.IndexFunc(lane.Clips, func(c clip) bool { return c.enabled() && math.Abs(c.end()-g.start) <= timeTolerance })
				if previous == -1 {
					continue
				}
				lane.Clips[previous].Duration += length
			case "extend_next":
				if g.next == len(lane.Clips) {
					continue
				}
				c := &lane.Clips[g.next]
				c.Start, c.Duration = g.start, c.Duration+length
				if c.Source.Kind != "image" {
					c.InPoint -= length
				}
			}
			return nil
		}
	}
	return invalid("No matching gap")
}
