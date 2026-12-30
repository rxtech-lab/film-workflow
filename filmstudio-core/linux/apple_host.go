package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

func quoteShellArg(arg string) string {
	return "'" + strings.ReplaceAll(arg, "'", `'\''`) + "'"
}

func appleHost(args []string) error {
	if len(args) < 2 || strings.HasPrefix(args[0], "-") || strings.ContainsAny(args[0], " \t\r\n") || args[0] == "" {
		return invalid("Use --apple-host <ssh-host> <command>")
	}
	program := os.Getenv("FILMSTUDIO_APPLE_CLI")
	command := `exec "$HOME"/.local/bin/filmstudio-core`
	if program != "" {
		if !filepath.IsAbs(program) {
			return invalid("FILMSTUDIO_APPLE_CLI must be an absolute path on the Mac")
		}
		command = "exec " + quoteShellArg(program)
	}
	for _, value := range args[1:] {
		command += " " + quoteShellArg(value)
	}
	ssh, err := exec.LookPath("ssh")
	if err != nil {
		return err
	}
	// OpenSSH carries the arguments through a remote login shell. Passing one
	// quoted command also preserves JSON and literal shell metacharacters.
	return syscall.Exec(ssh, []string{"ssh", "-T", "-o", "BatchMode=yes", "--", args[0], command}, withoutFlowcyToken())
}

func withoutFlowcyToken() []string {
	return slices.DeleteFunc(os.Environ(), func(entry string) bool {
		return strings.HasPrefix(entry, "FLOWCY_ACCESS_TOKEN=") || strings.HasPrefix(entry, "FILMSTUDIO_MCP_TOKEN=")
	})
}
