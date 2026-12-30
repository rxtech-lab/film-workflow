package main

import (
	"fmt"
	"math"
	"slices"
	"strings"
)

// The wire format is shared with VideoEffectsCore and TimelineModifiers.
// Only validated values and fixed expressions are used in FFmpeg filters.
type modifier struct {
	ID         string         `json:"id"`
	Definition string         `json:"definitionID"`
	Parameters map[string]any `json:"parameters"`
	Enabled    *bool          `json:"isEnabled"`
}

type edgeAttachment struct {
	Clip string `json:"_0"`
}
type joinAttachment struct {
	Outgoing string `json:"outgoing"`
	Incoming string `json:"incoming"`
}
type transition struct {
	modifier
	Duration   float64 `json:"duration"`
	Attachment struct {
		Start   *edgeAttachment `json:"start,omitempty"`
		End     *edgeAttachment `json:"end,omitempty"`
		Between *joinAttachment `json:"between,omitempty"`
	} `json:"attachment"`
}

func (m *modifier) normalize(ids map[string]bool) error {
	m.ID = strings.ToUpper(m.ID)
	if !uuidPattern.MatchString(m.ID) || ids[m.ID] || m.Definition == "" {
		return invalid("Invalid or duplicate modifier ID")
	}
	ids[m.ID] = true
	if m.Parameters == nil {
		m.Parameters = map[string]any{}
	}
	for _, value := range m.Parameters {
		switch value.(type) {
		case float64, string:
		default:
			return invalid("Expected numeric or text modifier parameters")
		}
	}
	if m.Enabled == nil {
		enabled := true
		m.Enabled = &enabled
	}
	return nil
}

func (m modifier) number(key string, fallback, low, high float64) float64 {
	n, ok := m.Parameters[key].(float64)
	if !ok {
		return fallback
	}
	return min(high, max(low, n))
}
func (m modifier) choice(key, fallback string) string {
	if value, ok := m.Parameters[key].(string); ok {
		return value
	}
	return fallback
}

func (c clip) effectFilters(t timeline) string {
	var filters strings.Builder
	for _, m := range c.Effects {
		if !*m.Enabled {
			continue
		}
		switch m.Definition {
		case "rx.brightness-contrast":
			fmt.Fprintf(&filters, ",eq=brightness=%s:contrast=%s", decimal(m.number("brightness", .1, -1, 1)), decimal(m.number("contrast", 1.1, 0, 4)))
		case "rx.saturation":
			fmt.Fprintf(&filters, ",eq=saturation=%s", decimal(m.number("amount", 0, 0, 2)))
		case "rx.gaussian-blur":
			radius := float64(min(t.Width, t.Height)) * m.number("radius", 1, 0, 10) / 100
			if radius > 0 {
				fmt.Fprintf(&filters, ",gblur=sigma=%s:steps=3", decimal(radius))
			}
		}
	}
	return filters.String()
}

type transitionSpan struct {
	Start, End       int // half-open range in timeline frames
	Modifier         modifier
	Incoming, Joined bool
}
type modifierPlan struct {
	Clips  map[string][]transitionSpan
	Colors map[string][]transitionSpan
}

// Plan joined transitions around the cut. With an odd number of frames the
// extra frame goes to the incoming side, as in TransitionInstance.range.
func (t timeline) planModifiers() (modifierPlan, error) {
	plan := modifierPlan{map[string][]transitionSpan{}, map[string][]transitionSpan{}}
	ids := map[string]bool{}
	pictures := map[string]clip{}
	lanes := map[string]string{}
	for _, lane := range t.Tracks {
		for _, c := range lane.Clips {
			if c.LinkGroup != "" && !uuidPattern.MatchString(c.LinkGroup) {
				return plan, invalid("Invalid clip link group")
			}
			if lane.Kind != "audio" && (c.Source.Kind == "image" || c.Source.Kind == "video") {
				pictures[c.ID] = c
				lanes[c.ID] = lane.ID
			} else if len(c.Effects) > 0 {
				return plan, invalid("Effects require a picture clip")
			}
			for j := range c.Effects {
				m := &c.Effects[j]
				if err := m.normalize(ids); err != nil {
					return plan, err
				}
				if *m.Enabled && !slices.Contains([]string{"rx.brightness-contrast", "rx.saturation", "rx.gaussian-blur"}, m.Definition) {
					return plan, invalid("Unsupported effect " + m.Definition)
				}
			}
		}
	}
	fps := float64(t.FPS)
	frame := func(seconds float64) int { return int(math.Round(seconds * fps)) }
	for i := range t.Transitions {
		tr := &t.Transitions[i]
		if err := tr.normalize(ids); err != nil {
			return plan, err
		}
		if *tr.Enabled {
			switch tr.Definition {
			case "rx.cross-dissolve":
			case "rx.directional-wipe":
				if !slices.Contains([]string{"Left", "Right", "Up", "Down"}, tr.choice("direction", "Right")) {
					return plan, invalid("Invalid wipe direction")
				}
			case "rx.fade-color":
				if !backgroundColor.MatchString(tr.choice("color", "#000000")) {
					return plan, invalid("Expected transition color #RRGGBB")
				}
			default:
				return plan, invalid("Unsupported transition " + tr.Definition)
			}
		}
		if !durationValid(tr.Duration) || tr.Duration < 1/fps-timeTolerance {
			return plan, invalid("Transition must last at least one frame")
		}
		a := tr.Attachment
		var first, last string
		var lower float64
		switch {
		case a.Start != nil && a.End == nil && a.Between == nil:
			a.Start.Clip = strings.ToUpper(a.Start.Clip)
			first, last = a.Start.Clip, a.Start.Clip
			lower = pictures[first].Start
		case a.End != nil && a.Start == nil && a.Between == nil:
			a.End.Clip = strings.ToUpper(a.End.Clip)
			first, last = a.End.Clip, a.End.Clip
			lower = pictures[first].end() - tr.Duration
		case a.Between != nil && a.Start == nil && a.End == nil:
			first, last = strings.ToUpper(a.Between.Outgoing), strings.ToUpper(a.Between.Incoming)
			a.Between.Outgoing, a.Between.Incoming = first, last
			if first == last || lanes[first] != lanes[last] || math.Abs(pictures[first].end()-pictures[last].Start) > timeTolerance {
				return plan, invalid("Joined clips must touch on the same picture track")
			}
			lower = pictures[first].end() - math.Floor(tr.Duration*fps/2+timeTolerance)/fps
		default:
			return plan, invalid("Expected one transition attachment")
		}
		if lanes[first] == "" || lanes[last] == "" || lower < pictures[first].Start-timeTolerance || lower+tr.Duration > pictures[last].end()+timeTolerance {
			return plan, invalid("Transition does not fit its picture clips")
		}
		span := transitionSpan{Start: frame(lower), End: frame(lower + tr.Duration), Joined: first != last, Modifier: tr.modifier}
		if span.End <= span.Start {
			return plan, invalid("Empty transition range")
		}
		for _, id := range slices.Compact([]string{first, last}) {
			span.Incoming = a.Start != nil || (span.Joined && id == last)
			for _, old := range plan.Clips[id] {
				if old.Start < span.End && span.Start < old.End {
					return plan, invalid("Overlapping transitions on a clip")
				}
			}
			plan.Clips[id] = append(plan.Clips[id], span)
		}
		if *tr.Enabled && tr.Definition == "rx.fade-color" && (pictures[first].enabled() || pictures[last].enabled()) {
			plan.Colors[lanes[first]] = append(plan.Colors[lanes[first]], span)
		}
	}
	return plan, nil
}

// Keep clip audio and timeline length unchanged. Extend the picture at a
// joined cut by holding the nearest frame when the source has no handles.
func (plan modifierPlan) picture(t timeline, c clip, item *footage, input int, base string) ([]string, string) {
	fps := float64(t.FPS)
	start, end := int(math.Round(c.Start*fps)), int(math.Round(c.end()*fps))
	from, to := start, end
	for _, span := range plan.Clips[c.ID] {
		if *span.Modifier.Enabled && span.Joined && span.Modifier.Definition != "rx.fade-color" {
			from, to = min(from, span.Start), max(to, span.End)
		}
	}
	var filters strings.Builder
	in, duration := c.InPoint, c.sourceDuration()
	padLeft, padRight := 0, 0
	if item.MediaKind == "image" {
		fmt.Fprintf(&filters, "loop=loop=-1:size=1:start=0,setpts=N/(%d*TB),", t.FPS)
		in, duration = 0, float64(to-from)/fps*c.rate()
	} else {
		before, after := start-from, to-end
		left, right := c.InPoint, item.Duration-c.InPoint-duration
		if c.Reversed {
			left, right = right, left
		}
		handles := func(seconds float64, frames int) int {
			return int(min(float64(frames), math.Floor(max(0, seconds)*fps/c.rate()+timeTolerance)))
		}
		pre, post := handles(left, before), handles(right, after)
		padLeft, padRight = before-pre, after-post
		if c.Reversed {
			pre, post = post, pre
		}
		in = max(0, in-float64(pre)*c.rate()/fps)
		duration += float64(pre+post) * c.rate() / fps
	}
	fmt.Fprintf(&filters, "trim=start=%s:duration=%s,", decimal(in), decimal(duration))
	if c.Reversed && item.MediaKind != "image" {
		filters.WriteString("reverse,")
	}
	size, placement := picturePlacement(t, c.Transform)
	fmt.Fprintf(&filters, "settb=AVTB,setpts=(PTS-STARTPTS)/%s,fps=%d,%s,format=yuva420p,setsar=1%s,colorchannelmixer=aa=%s,format=yuva420p",
		decimal(c.rate()), t.FPS, size, c.effectFilters(t), decimal(uniformValue(c.Opacity)))
	if padLeft+padRight > 0 {
		fmt.Fprintf(&filters, ",tpad=start=%d:start_mode=clone:stop=%d:stop_mode=clone", padLeft, padRight)
	}
	for _, span := range plan.Clips[c.ID] {
		filters.WriteString(span.alphaFilter(t, c, from))
	}
	fmt.Fprintf(&filters, ",setpts=PTS+%d", from)
	out := fmt.Sprintf("[layer%d]", input)
	return []string{fmt.Sprintf("[%d:V:0]%s[v%d]", input, filters.String(), input),
		fmt.Sprintf("%s[v%d]overlay=%s:eof_action=pass:repeatlast=0:enable='gte(t,%s)*lt(t,%s)'%s",
			base, input, placement, decimal(float64(from)/fps), decimal(float64(to)/fps), out)}, out
}

func alphaExpression(alpha string) string {
	return ",geq=lum='lum(X,Y)':cb='cb(X,Y)':cr='cr(X,Y)':a='alpha(X,Y)*(" + alpha + ")':interpolation=nearest"
}

func (span transitionSpan) alphaFilter(t timeline, c clip, from int) string {
	m := span.Modifier
	if !*m.Enabled || m.Definition == "rx.fade-color" || (span.Joined && !span.Incoming) {
		return ""
	}
	offset, length := span.Start-from, span.End-span.Start
	progress := fmt.Sprintf("clip((N-%d)/%d,0,1)", offset, length)
	if m.Definition == "rx.directional-wipe" {
		var ox, oy float64
		if c.Transform != nil {
			ox, oy = c.Transform.OffsetX, c.Transform.OffsetY
		}
		x := fmt.Sprintf("((X+0.5-W/2)/%d+0.5+(%s))", t.Width, decimal(ox))
		y := fmt.Sprintf("((Y+0.5-H/2)/%d+0.5-(%s))", t.Height, decimal(oy))
		axis := map[string]string{"Left": "1-" + x, "Right": x, "Down": y, "Up": "1-" + y}[m.choice("direction", "Right")]
		progress = fmt.Sprintf("lt(%s,%s)", axis, progress)
	} else if m.choice("curve", "Linear") == "Ease In Out" {
		progress = fmt.Sprintf("(%s)*(%s)*(3-2*(%s))", progress, progress, progress)
	} else {
		direction := "out"
		if span.Incoming {
			direction = "in"
		}
		return fmt.Sprintf(",fade=t=%s:start_frame=%d:nb_frames=%d:alpha=1", direction, offset, length)
	}
	if !span.Incoming {
		progress = "1-(" + progress + ")"
	}
	return alphaExpression(progress)
}

func (plan modifierPlan) colorFades(t timeline, lane int, base string) ([]string, string) {
	var graph []string
	for i, span := range plan.Colors[t.Tracks[lane].ID] {
		length := span.End - span.Start
		alpha := fmt.Sprintf("N/%d", length)
		if span.Joined {
			alpha = "1-abs(1-2*" + alpha + ")"
		} else if span.Incoming {
			alpha = "1-" + alpha
		}
		color := "0x" + span.Modifier.choice("color", "#000000")[1:]
		layer := fmt.Sprintf("[fade%d_%d]", lane, i)
		out := fmt.Sprintf("[faded%d_%d]", lane, i)
		graph = append(graph, fmt.Sprintf("color=c=%s:s=4x4:r=%d,format=yuva420p,trim=end_frame=%d%s,scale=%d:%d,setpts=PTS+%d%s", color, t.FPS, length, alphaExpression(alpha), t.Width, t.Height, span.Start, layer),
			fmt.Sprintf("%s%soverlay=eof_action=pass:repeatlast=0%s", base, layer, out))
		base = out
	}
	return graph, base
}
