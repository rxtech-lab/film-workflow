package main

import (
	"strings"
	"testing"
)

func TestJoinedModifierFrames(t *testing.T) {
	first := clip{ID: newID(), Duration: 1, Source: clipSource{Kind: "video"}}
	second := clip{ID: newID(), Start: 1, Duration: 1, Source: clipSource{Kind: "video"}}
	join := transition{modifier: modifier{ID: newID(), Definition: "rx.cross-dissolve"}, Duration: 5.0 / 24}
	join.Attachment.Between = &joinAttachment{Outgoing: first.ID, Incoming: second.ID}
	cut := timeline{FPS: 24, Width: 96, Height: 64, Tracks: []track{{ID: newID(), Kind: "video", Clips: []clip{first, second}}}, Transitions: []transition{join}}
	plan, err := cut.planModifiers()
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []clip{first, second} {
		span := plan.Clips[c.ID][0]
		if span.Start != 22 || span.End != 27 || span.Incoming != (c.ID == second.ID) {
			t.Fatalf("wrong five-frame join: %+v", span)
		}
	}
	// Use the two available frames after the cut, holding only the third.
	media := footage{MediaKind: "video", Duration: 1 + 2.0/24}
	graph, _ := plan.picture(cut, first, &media, 0, "[base]")
	if !strings.Contains(graph[0], "stop=1:stop_mode=clone") {
		t.Fatal(graph)
	}
	first.Reversed = true
	graph, _ = plan.picture(cut, first, &media, 0, "[base]")
	if !strings.Contains(graph[0], "stop=3:stop_mode=clone") {
		t.Fatal(graph)
	}
	cut.Tracks[0].Clips[1].Start += 1.0 / 24
	if _, err := cut.planModifiers(); err == nil {
		t.Fatal("accepted a join across a gap")
	}
}

func TestDisabledModifier(t *testing.T) {
	disabled := false
	c := clip{ID: newID(), Source: clipSource{Kind: "image"}, Effects: []modifier{
		{ID: newID(), Definition: "external", Enabled: &disabled},
		{ID: newID(), Definition: "rx.saturation", Parameters: map[string]any{"amount": 10.0}},
	}}
	cut := timeline{FPS: 30, Tracks: []track{{ID: newID(), Kind: "video", Clips: []clip{c}}}}
	if _, err := cut.planModifiers(); err != nil {
		t.Fatal(err)
	}
	if filter := c.effectFilters(cut); filter != ",eq=saturation=2.000000000" {
		t.Fatal(filter)
	}
	c.Effects[0].Enabled = nil
	if _, err := cut.planModifiers(); err == nil {
		t.Fatal("accepted an active external effect")
	}
}
