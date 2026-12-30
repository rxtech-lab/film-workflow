package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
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

type clipTransform struct {
	Fit     string   `json:"fit"`
	Scale   *float64 `json:"scale,omitempty"`
	OffsetX float64  `json:"offsetX"`
	OffsetY float64  `json:"offsetY"`
}
type captionOptions struct {
	Languages         []string `json:"languages"`
	StripsPunctuation bool     `json:"stripsPunctuation"`
}
type clip struct {
	Effects      []modifier      `json:"effects,omitempty"`
	LinkGroup    string          `json:"linkGroupID,omitempty"`
	Captions     *captionOptions `json:"captions,omitempty"`
	Transform    *clipTransform  `json:"transform,omitempty"`
	PlaybackRate *float64        `json:"playbackRate,omitempty"`
	Reversed     bool            `json:"isReversed,omitempty"`
	Text         json.RawMessage `json:"text,omitempty"`
	ID           string          `json:"id"`
	Source       clipSource      `json:"source"`
	Start        float64         `json:"start"`
	Duration     float64         `json:"duration"`
	InPoint      float64         `json:"inPoint"`
	Enabled      *bool           `json:"isEnabled,omitempty"`
	Volume       *float64        `json:"volume,omitempty"`
	Opacity      *float64        `json:"opacity,omitempty"`
}

func (c clip) rate() float64           { return uniformValue(c.PlaybackRate) }
func (c clip) sourceDuration() float64 { return c.Duration * c.rate() }
func (c clip) end() float64            { return c.Start + c.Duration }
func (c clip) enabled() bool           { return c.Enabled == nil || *c.Enabled }

func uniformValue(value *float64) float64 {
	if value == nil {
		return 1
	}
	return *value
}

type track struct {
	Alias   string `json:"alias,omitempty"`
	Pinned  bool   `json:"isPinned,omitempty"`
	ID      string `json:"id"`
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	Clips   []clip `json:"clips"`
	Muted   bool   `json:"isMuted"`
	Enabled *bool  `json:"isEnabled,omitempty"`
}

func (t track) enabled() bool { return t.Enabled == nil || *t.Enabled }

type timeline struct {
	Transitions []transition `json:"transitions,omitempty"`
	ID          string       `json:"id"`
	Width       int          `json:"width"`
	Height      int          `json:"height"`
	FPS         int          `json:"fps"`
	Tracks      []track      `json:"tracks"`
	Background  string       `json:"backgroundHex,omitempty"`
}

var backgroundColor = regexp.MustCompile(`^#[a-fA-F0-9]{6}$`)

type sequence struct {
	Renders      []sequenceRender           `json:"renders,omitempty"`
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

func (t track) accepts(item *footage) bool {
	switch t.Kind {
	case "overlay":
		return item.MediaKind == "image" || item.Kind == "remotion" || item.Kind == "caption"
	case "audio":
		return item.MediaKind == "audio" || item.MediaKind == "video"
	default:
		return t.Kind == laneFor(item.MediaKind)
	}
}

func (f *filmDocument) source(id string) (*footage, string) {
	prefix, uuid, ok := strings.Cut(id, ":")
	if !ok || !uuidPattern.MatchString(uuid) {
		return nil, ""
	}
	uuid = strings.ToUpper(uuid)
	item := f.library.Footage[uuid]
	if item == nil {
		for _, parent := range f.library.Footage {
			for _, take := range parent.Takes {
				if take.ID == uuid {
					item = take
					break
				}
			}
		}
	}
	if item == nil || item.Kind != prefix || item.MediaKind == "" {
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
		if !uuidPattern.MatchString(lane.ID) || ids[lane.ID] || !slices.Contains([]string{"video", "audio", "caption", "overlay"}, lane.Kind) {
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
			c.LinkGroup = strings.ToUpper(c.LinkGroup)
			item, sourceID := f.source(c.Source.ID)
			if !uuidPattern.MatchString(c.ID) || ids[c.ID] || item == nil || !lane.accepts(item) {
				return invalid("Invalid clip ID, source or track")
			}
			if x := c.Transform; x != nil {
				scale := uniformValue(x.Scale)
				if !slices.Contains([]string{"fit", "fill", "stretch"}, x.Fit) || scale <= 0 || scale*float64(max(t.Width, t.Height)) > 16384 || math.Abs(x.OffsetX) > 16384 || math.Abs(x.OffsetY) > 16384 {
					return invalid("Invalid clip transform or scaled frame size")
				}
			}
			if c.rate() <= 0 || !durationValid(c.sourceDuration()) || c.sourceDuration() < 1e-9 {
				return invalid("Invalid playback rate or source duration")
			}
			if c.Captions != nil || (len(c.Text) > 0 && string(c.Text) != "null") {
				if item.Kind != "caption" {
					return invalid("Only caption clips can carry text styling")
				}
				if c.Captions != nil && !validLanguages(c.Captions.Languages) {
					return invalid("Invalid caption languages")
				}
				if _, err := c.captionStyle(); err != nil {
					return err
				}
			}
			if !durationValid(c.Start) || !durationValid(c.end()) || !durationValid(c.InPoint) || c.Start < end-timeTolerance || c.Duration <= timeTolerance ||
				(item.MediaKind != "image" && c.InPoint+c.sourceDuration() > item.Duration+timeTolerance) {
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
	_, err := t.planModifiers()
	return err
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
		return f.preview(s, p)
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
			lane = slices.IndexFunc(s.Timeline.Tracks, func(t track) bool { return t.accepts(item) })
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
		// Snap explicit insertions to frames. An implicit append must still
		// touch the last clip when a measured audio duration ends mid-frame.
		if p["start"] != nil {
			fps := float64(s.Timeline.FPS)
			c.Start = math.Round(c.Start*fps) / fps
		}
		if get(p, "ripple", false) {
			if err := s.Timeline.makeRoom(track, c.Start, c.Duration); err != nil {
				return nil, err
			}
		}
		track.Clips = append(track.Clips, c)
		answer["clipID"], answer["trackID"] = c.ID, track.ID
	case "sequence.applyEdit":
		t, err := decodeTimeline(p["timeline"])
		if err != nil {
			return nil, err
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

func (f *filmDocument) preview(s *sequence, p params) (object, error) {
	lang := get(p, "language", "")
	versions := map[string]string{}
	known := get(p, "knownSourceVersions", map[string]string{})
	sources := object{}
	for _, track := range s.Timeline.Tracks {
		for _, clip := range track.Clips {
			item, id := f.source(clip.Source.ID)
			if _, issued := versions[id]; issued {
				continue
			}
			var identity string
			source := object{"kind": item.MediaKind, "duration": item.Duration}
			if item.Kind == "remotion" {
				files, _ := item.sources(lang)
				source["files"] = files
				source["kind"] = "remotion"
			} else if item.Kind == "caption" {
				cues := make([]object, 0, len(item.Cues))
				for i, cue := range item.localized(lang) {
					translations := object{"": item.Cues[i].Text}
					for key, line := range cue.Translations {
						translations[key] = line
					}
					cues = append(cues, object{"start": float64(cue.Start) / 1000, "end": float64(cue.End) / 1000,
						"text": cue.Text, "translations": translations})
				}
				source["cues"] = cues
			} else {
				path, err := item.mediaPath()
				if err != nil {
					return nil, err
				}
				if info, err := f.root.Lstat(path); err == nil && info.Mode().IsRegular() {
					source["path"] = filepath.Join(f.path, path)
					identity = fmt.Sprintf("%d:%d", info.Size(), info.ModTime().UnixNano())
				} else {
					source["failure"] = "missing"
				}
			}
			data, _ := json.Marshal([]any{source, identity})
			versions[id] = fmt.Sprintf("%x", sha256.Sum256(data))
			if versions[id] != known[id] {
				sources[id] = source
			}
		}
	}
	return object{"sequenceID": s.ID, "sequenceRevision": s.Revision, "previewRevision": f.library.Revision,
		"language": lang, "timeline": s.Timeline, "sources": sources, "sourceVersions": versions}, nil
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

// A ripple insertion may bisect a source. Retain the original leading edge
// and move trailing transitions to the new clip along with the source tail.
func (t *timeline) makeRoom(lane *track, at, length float64) error {
	for _, c := range lane.Clips {
		if c.end() > at && c.LinkGroup != "" {
			return invalid("Ripple insertion would break linked clips")
		}
	}
	for i, c := range lane.Clips {
		if c.Start >= at || c.end() <= at {
			continue
		}
		fps := float64(t.FPS)
		if min(at-c.Start, c.end()-at) <= .5/fps {
			return invalid("Ripple split too close to the clip edge")
		}
		plan, err := t.planModifiers()
		if err != nil {
			return err
		}
		frame := int(math.Round(at * fps))
		for _, span := range plan.Clips[c.ID] {
			if frame >= span.Start && frame <= span.End {
				return invalid("Cannot split inside a transition")
			}
		}
		left, right := c, c
		left.Duration = at - c.Start
		right.ID, right.Start, right.Duration = newID(), at, c.end()-at
		right.Effects = slices.Clone(c.Effects)
		for j := range right.Effects {
			right.Effects[j].ID = newID()
		}
		if c.Reversed {
			left.InPoint += right.sourceDuration()
		} else if c.Source.Kind != "image" {
			right.InPoint += left.sourceDuration()
		}
		lane.Clips[i] = left
		lane.Clips = slices.Insert(lane.Clips, i+1, right)
		for _, tr := range t.Transitions {
			if a := tr.Attachment.End; a != nil && a.Clip == c.ID {
				a.Clip = right.ID
			}
			if a := tr.Attachment.Between; a != nil && a.Outgoing == c.ID {
				a.Outgoing = right.ID
			}
		}
		break
	}
	for i := range lane.Clips {
		if lane.Clips[i].Start >= at {
			lane.Clips[i].Start += length
		}
	}
	return nil
}

// Explicit edit groups trim together. Moving a group also moves every clip
// connected through a joined transition, even across several linked tracks.
func (t *timeline) gapSelection(selected []clip, move bool) []*clip {
	members := map[string]*clip{}
	groups := map[string]string{}
	links := map[string][]string{}
	connect := func(a, b string) {
		links[a] = append(links[a], b)
		links[b] = append(links[b], a)
	}
	for _, lane := range t.Tracks {
		for i := range lane.Clips {
			c := &lane.Clips[i]
			members[c.ID] = c
			if group := c.LinkGroup; group != "" {
				if first := groups[group]; first != "" {
					connect(first, c.ID)
				} else {
					groups[group] = c.ID
				}
			}
		}
	}
	if move {
		for _, tr := range t.Transitions {
			if a := tr.Attachment.Between; a != nil {
				connect(a.Outgoing, a.Incoming)
			}
		}
	}
	var result []*clip
	visit := func(id string) {
		if c := members[id]; c != nil {
			result = append(result, c)
			delete(members, id)
		}
	}
	for _, c := range selected {
		visit(c.ID)
	}
	for i := 0; i < len(result); i++ {
		for _, id := range links[result[i].ID] {
			visit(id)
		}
	}
	return result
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
				for _, c := range t.gapSelection(lane.Clips[g.next:], true) {
					if c.Start < length-timeTolerance {
						return invalid("Linked clip would move before the timeline start")
					}
					c.Start = max(0, c.Start-length)
				}
			case "extend_previous":
				previous := slices.IndexFunc(lane.Clips, func(c clip) bool { return c.enabled() && math.Abs(c.end()-g.start) <= timeTolerance })
				if previous == -1 {
					continue
				}
				for _, c := range t.gapSelection(lane.Clips[previous:previous+1], false) {
					c.Duration += length
					if c.Reversed && c.Source.Kind != "image" {
						c.InPoint -= length * c.rate()
					}
				}
			case "extend_next":
				if g.next == len(lane.Clips) {
					continue
				}
				for _, c := range t.gapSelection(lane.Clips[g.next:g.next+1], false) {
					c.Start, c.Duration = c.Start-length, c.Duration+length
					if c.Source.Kind != "image" && !c.Reversed {
						c.InPoint -= length * c.rate()
					}
				}
			}
			return nil
		}
	}
	return invalid("No matching gap")
}
