package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

func renderComposition(ctx context.Context, p params) (object, error) {
	if runtime.GOARCH != "amd64" && runtime.GOARCH != "arm64" {
		return nil, invalid("MotionSwift supplies Linux renderers for amd64 and arm64")
	}
	project, err := filepath.Abs(get(p, "project", ""))
	if err != nil {
		return nil, err
	}
	entry := get(p, "entry", "")
	id := get(p, "compositionID", "")
	if entry == "" || filepath.IsAbs(entry) || !filepath.IsLocal(entry) || strings.HasPrefix(entry, "-") ||
		strings.TrimSpace(id) == "" || strings.HasPrefix(id, "-") {
		return nil, invalid("Expected a project-relative entry and a composition ID")
	}
	output, err := filepath.Abs(get(p, "output", ""))
	if err != nil {
		return nil, err
	}
	switch filepath.Ext(output) {
	case ".mp4", ".mov":
	default:
		return nil, invalid("Composition output must end in .mp4 or .mov")
	}
	if _, err := os.Lstat(output); err == nil {
		return nil, invalid("Composition output already exists")
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	launcher := filepath.Join(project, "node_modules", ".bin", "motionswift")
	if _, err := exec.LookPath(launcher); err != nil {
		return nil, fmt.Errorf("install @motionswift/cli in the composition project: %w", err)
	}
	stage, err := os.MkdirTemp(filepath.Dir(output), ".composition-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(stage)
	stagedOutput := filepath.Join(stage, "composition"+filepath.Ext(output))
	args := []string{"render", entry, id, stagedOutput}
	if props, ok := p["props"]; ok {
		propsPath := filepath.Join(stage, "props.json")
		if err := os.WriteFile(propsPath, props, 0600); err != nil {
			return nil, err
		}
		args = append(args, "--props="+propsPath)
	}
	cmd := exec.CommandContext(ctx, launcher, args...)
	cmd.Dir, cmd.Stdout, cmd.Stderr = project, os.Stderr, os.Stderr
	if err := cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, fmt.Errorf("MotionSwift render failed: %w", err)
	}
	info, err := os.Lstat(stagedOutput)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return nil, fmt.Errorf("MotionSwift produced no regular output file")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// Link on the same filesystem so a concurrent writer's output cannot be replaced.
	if err := os.Link(stagedOutput, output); err != nil {
		return nil, err
	}
	return object{"path": output, "renderer": "motionswift", "compositionID": id}, nil
}
