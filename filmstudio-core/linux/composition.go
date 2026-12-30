package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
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
	if err := runMotion(ctx, project, args, true); err != nil {
		return nil, err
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

// os.Executable resolves the installation even when launched from a PATH symlink.
func bundledTool(name string) string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	return filepath.Join(filepath.Dir(exe), "MotionSwift", "payload", name)
}

func runMotion(ctx context.Context, project string, args []string, externalProject bool) error {
	if runtime.GOARCH != "amd64" && runtime.GOARCH != "arm64" {
		return invalid("MotionSwift supplies Linux renderers for amd64 and arm64")
	}
	launcher := bundledTool("motionswift")
	env := withoutFlowcyToken()
	if _, err := exec.LookPath(launcher); err == nil {
		env = append(env, "PATH="+bundledTool("helpers")+":"+os.Getenv("PATH"))
	} else if externalProject {
		// Preserve standalone builds using an explicitly supplied trusted project.
		launcher = filepath.Join(project, "node_modules", ".bin", "motionswift")
		if _, err := exec.LookPath(launcher); err != nil {
			return invalid("Install the complete Linux archive or @motionswift/cli in the composition project")
		}
	} else {
		return invalid("Install the MotionSwift directory beside filmstudio-core")
	}
	cmd := exec.CommandContext(ctx, launcher, args...)
	cmd.Dir, cmd.Env = project, env
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	// Output captures bounded stderr in ExitError and keeps stdout off the RPC stream.
	if _, err := cmd.Output(); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			return &rpcError{Code: -32603, Message: "MotionSwift: " + strings.TrimSpace(string(exit.Stderr))}
		}
		return fmt.Errorf("MotionSwift render failed: %w", err)
	}
	return nil
}
