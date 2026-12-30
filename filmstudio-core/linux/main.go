package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var coreVersion = "0.0.0"

type object = map[string]any
type params map[string]json.RawMessage

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    any    `json:"data,omitempty"`
}

func (e *rpcError) Error() string { return e.Message }

func invalid(message string) error { return &rpcError{Code: -32602, Message: message} }

func failure(err error) (*rpcError, int) {
	var rpc *rpcError
	if errors.Is(err, context.Canceled) {
		return &rpcError{Code: -32800, Message: "cancelled"}, 6
	}
	if !errors.As(err, &rpc) {
		return &rpcError{Code: -32603, Message: err.Error()}, 1
	}
	switch rpc.Code {
	case -32600, -32601, -32602, -32700:
		return rpc, 2
	case -32001:
		return rpc, 3
	case -32010:
		return rpc, 4
	case -32011:
		return rpc, 5
	default:
		return rpc, 1
	}
}

// These descriptors drive both the command parser and the advertised Linux schema.
type method struct {
	Name     string `json:"name"`
	Summary  string `json:"summary"`
	Mutating bool   `json:"mutating"`
	fields   string
}

// Keep native Linux extensions separate from the shared command table.
var methods = append(filmMethods,
	method{"film.importAppleSequence", "Copy a supported sequence from an Apple snapshot into a new portable film", true, "source snapshot sequenceID"},
	method{"composition.render", "Render a local composition using MotionSwift", true, "project entry compositionID output props?:object"},
	method{"auth.logout", "Remove local standalone credentials", true, ""},
)

func connectionMethod(name string) bool {
	return name == "initialize" || name == "auth.setToken"
}

type field struct {
	name, kind string
	required   bool
}

func (m method) parameters() []field {
	var fields []field
	for _, item := range strings.Fields(m.fields) {
		key, kind, typed := strings.Cut(item, ":")
		if !typed {
			kind = "string"
		}
		fields = append(fields, field{strings.TrimSuffix(key, "?"), kind, !strings.HasSuffix(key, "?")})
	}
	return fields
}

func (m method) schema() object {
	properties := object{}
	required := []string{}
	for _, f := range m.parameters() {
		properties[f.name] = object{"type": f.kind}
		if f.kind == "array" {
			itemType := "object"
			if f.name == "entityIDs" || f.name == "paths" || f.name == "deletePaths" || f.name == "segmentIDs" {
				itemType = "string"
			}
			properties[f.name].(object)["items"] = object{"type": itemType}
		}
		if f.required {
			required = append(required, f.name)
		}
	}
	schema := object{"type": "object", "properties": properties, "required": required}
	if m.Name == "initialize" || strings.HasPrefix(m.Name, "generate.") || m.Name == "caption.transcribe" || m.Name == "caption.translate" {
		schema["additionalProperties"] = false
	}
	return schema
}

func commandName(name string) string {
	var command strings.Builder
	for i, letter := range name {
		if letter >= 'A' && letter <= 'Z' && i > 0 && ((name[i-1] >= 'a' && name[i-1] <= 'z') || (name[i-1] >= '0' && name[i-1] <= '9')) {
			command.WriteByte('-')
		}
		command.WriteRune(letter)
	}
	return strings.ReplaceAll(strings.ToLower(command.String()), ".", " ")
}

func get[T any](p params, key string, fallback T) T {
	if raw, ok := p[key]; ok {
		_ = json.Unmarshal(raw, &fallback)
	}
	return fallback
}

func (m method) validate(p params) error {
	keys := make(map[string]field)
	for _, f := range m.parameters() {
		keys[f.name] = f
		if _, ok := p[f.name]; f.required && !ok {
			return invalid("Missing " + f.name)
		}
	}
	for key, raw := range p {
		f, ok := keys[key]
		if !ok {
			return invalid("Unknown parameter " + key)
		}
		var dest any
		switch f.kind {
		case "string":
			dest = new(string)
		case "number":
			dest = new(float64)
		case "integer":
			dest = new(int64)
		case "boolean":
			dest = new(bool)
		case "object":
			dest = new(object)
		case "array":
			dest = new([]json.RawMessage)
		}
		if strings.TrimSpace(string(raw)) == "null" || json.Unmarshal(raw, dest) != nil {
			return invalid("Expected " + f.kind + " for " + key)
		}
	}
	return nil
}

func parseFlags(args []string) ([]string, map[string]string, error) {
	var words []string
	flags := make(map[string]string)
	for i := 0; i < len(args); i++ {
		word := args[i]
		if !strings.HasPrefix(word, "--") {
			words = append(words, word)
			continue
		}
		key, value, explicit := strings.Cut(word[2:], "=")
		if _, exists := flags[key]; exists {
			return nil, nil, invalid("Duplicate --" + key)
		}
		if !explicit {
			switch key {
			case "json", "stdio", "check", "help", "version", "create", "no-attach", "desktop":
				value = "true"
			case "ripple", "no-browser", "estimate", "force", "overwrite", "preserve-alpha":
				value = "true"
				if i+1 < len(args) && (args[i+1] == "true" || args[i+1] == "false") {
					i++
					value = args[i]
				}
			default:
				i++
				if i == len(args) || strings.HasPrefix(args[i], "--") {
					return nil, nil, invalid("Missing value for --" + key)
				}
				value = args[i]
			}
		}
		flags[key] = value
	}
	return words, flags, nil
}

func parseParams(m method, flags map[string]string, film string) (params, error) {
	p := params{}
	if raw, ok := flags["params"]; ok {
		delete(flags, "params")
		if json.Unmarshal([]byte(raw), &p) != nil || p == nil {
			return nil, invalid("Expected a JSON object for --params")
		}
	}
	for _, f := range m.parameters() {
		flag := commandName(f.name)
		if value, ok := flags[flag]; ok {
			delete(flags, flag)
			if f.kind == "string" {
				p[f.name], _ = json.Marshal(value)
			} else {
				p[f.name] = json.RawMessage(value)
			}
		}
	}
	if err := noFlags(flags); err != nil {
		return nil, err
	}
	if (m.Name == "film.create" || m.Name == "film.open") && film != "" && p["path"] == nil {
		p["path"], _ = json.Marshal(film)
	}
	return p, m.validate(p)
}

func noFlags(flags map[string]string) error {
	for flag := range flags {
		return invalid("Unknown option --" + flag)
	}
	return nil
}

func help() object {
	commands := []string{"schema", "--version", "check-update", "update [--check | --auto on|off]", "serve --stdio", "mcp", "mcp --desktop [--port 7711]", "--apple-host <ssh-host> <command>"}
	for _, m := range methods {
		if !connectionMethod(m.Name) {
			commands = append(commands, commandName(m.Name))
		}
	}
	return object{"commands": commands, "usage": "filmstudio-core <command> [--film <path>] [--auth env|host|standalone] [--json] [--params '{...}']",
		"auth": "Run auth login [--no-browser], then use --auth standalone. Other commands default to FLOWCY_ACCESS_TOKEN. Run auth logout to remove saved credentials."}
}

func schema() object {
	descriptors := make([]object, 0, len(methods))
	for _, m := range methods {
		descriptors = append(descriptors, object{"name": m.Name, "summary": m.Summary, "mutating": m.Mutating, "inputSchema": m.schema()})
	}
	// Include Linux extensions in the local change detector.
	h := fnv.New64a()
	data, _ := json.Marshal(descriptors)
	_, _ = h.Write(data)
	return object{"coreVersion": coreVersion, "protocolVersion": protocolVersion, "methods": descriptors, "schemaHash": strconv.FormatUint(h.Sum64(), 16), "notifications": notifications}
}

func run(ctx context.Context, args []string, input io.Reader, output *json.Encoder) (any, error) {
	words, flags, err := parseFlags(args)
	if err != nil {
		return nil, err
	}
	if _, ok := flags["version"]; ok {
		return object{"coreVersion": coreVersion, "protocolVersion": protocolVersion, "distribution": "standalone", "platform": runtime.GOOS, "architecture": runtime.GOARCH, "storage": portableStorage}, nil
	}
	if _, ok := flags["help"]; ok || len(args) == 0 {
		return help(), nil
	}
	delete(flags, "json")
	name := strings.Join(words, " ")
	if name == "update" || name == "check-update" {
		result, err := updateCLI(ctx, name, flags)
		var rpc *rpcError
		if err != nil && !errors.As(err, &rpc) {
			err = &rpcError{Code: -32006, Message: err.Error()}
		}
		return result, err
	}
	if name == "mcp" && flags["desktop"] != "" {
		return nil, desktopMCP(ctx, input, output, flags)
	}
	var schedule bool
	defer func() {
		if schedule {
			scheduleIfDue(ctx)
		}
	}()
	if runtime.GOOS == "linux" && name != "schema" {
		path, err := os.Executable()
		if err != nil {
			return nil, err
		}
		lock, err := lease(path, syscall.LOCK_SH)
		if err != nil {
			return nil, err
		}
		defer lock.Close()
	}
	film := flags["film"]
	delete(flags, "film")
	s := newSession()
	s.noAttach = flags["no-attach"] == "true" || runtime.GOOS != "linux"
	delete(flags, "no-attach")
	if err := s.configureFlags(flags); err != nil {
		return nil, err
	}
	if mode, ok := flags["auth"]; ok {
		if err := s.setAuth(mode); err != nil {
			return nil, err
		}
		delete(flags, "auth")
	} else if name == "auth login" || name == "auth logout" {
		s.auth = "standalone"
	}
	switch name {
	case "schema":
		return schema(), noFlags(flags)
	case "serve", "mcp":
		if name == "serve" {
			if flags["stdio"] != "true" {
				return nil, invalid("Use serve --stdio")
			}
			delete(flags, "stdio")
			if parent, ok := flags["parent-pid"]; ok {
				pid, err := strconv.Atoi(parent)
				if err != nil || pid <= 0 {
					return nil, invalid("Invalid parent PID")
				}
				delete(flags, "parent-pid")
				var stop context.CancelFunc
				ctx, stop = context.WithCancel(ctx)
				defer stop()
				go func() {
					ticker := time.NewTicker(500 * time.Millisecond)
					defer ticker.Stop()
					for {
						select {
						case <-ctx.Done():
							return
						case <-ticker.C:
							if syscall.Kill(pid, 0) == syscall.ESRCH {
								stop()
								return
							}
						}
					}
				}()
			}
			if flags["create"] == "true" {
				delete(flags, "create")
				m := method{fields: "filmID? mode?"}
				p, err := parseParams(m, flags, film)
				if err != nil {
					return nil, err
				}
				path, err := pathForFilm(film, "")
				if err != nil {
					return nil, err
				}
				if _, err := createFilm(path, p); err != nil {
					return nil, err
				}
			}
		}
		if err := noFlags(flags); err != nil {
			return nil, err
		}
		leave, err := s.join(ctx, film, true, name == "mcp")
		if err != nil {
			return nil, err
		}
		defer leave()
		return nil, s.serve(ctx, input, output, film, name == "mcp")
	}
	for _, m := range methods {
		if connectionMethod(m.Name) || commandName(m.Name) != name {
			continue
		}
		if m.Name == "auth.login" {
			m.fields = "noBrowser?:boolean"
		}
		p, err := parseParams(m, flags, film)
		if err != nil {
			return nil, err
		}
		if m.Name == "film.open" {
			film, err = pathForFilm(film, get(p, "path", ""))
			if err != nil {
				return nil, err
			}
		}
		if m.Name != "auth.login" && m.Name != "auth.logout" && m.Name != "composition.render" && m.Name != "film.importAppleSequence" && m.Name != "film.create" {
			leave, err := s.join(ctx, film, false, true)
			if err != nil {
				return nil, err
			}
			defer leave()
		}
		result, err := s.dispatch(ctx, film, m, p)
		schedule = err == nil
		return result, err
	}
	return nil, &rpcError{Code: -32601, Message: "Command unavailable on Linux. Run filmstudio-core schema for supported commands."}
}

func ffCommand(ctx context.Context, tool string, args ...string) ([]byte, error) {
	return ffCommandIn(ctx, "", tool, args...)
}

func ffCommandIn(ctx context.Context, dir, tool string, args ...string) ([]byte, error) {
	path, err := exec.LookPath(tool)
	if err != nil {
		path, err = exec.LookPath(bundledTool(filepath.Join("helpers", tool)))
	}
	if err != nil {
		return nil, fmt.Errorf("%s is required; install FFmpeg with your package manager", tool)
	}
	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Dir = dir
	cmd.Env = withoutFlowcyToken()
	data, err := cmd.Output()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return nil, fmt.Errorf("%s: %s", tool, strings.TrimSpace(string(exit.Stderr)))
		}
		return nil, err
	}
	return data, nil
}

func pathForFilm(film, param string) (string, error) {
	if param == "" && film == "" {
		return "", invalid("--film required")
	}
	if film == "" {
		film = param
	}
	absolute, err := filepath.Abs(film)
	if err != nil || param == "" {
		return absolute, err
	}
	other, err := filepath.Abs(param)
	if err == nil && other != absolute {
		return "", invalid("--film and path specify different films")
	}
	return absolute, err
}

func decimal(value float64) string { return strconv.FormatFloat(value, 'f', 9, 64) }

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	stopClose := context.AfterFunc(ctx, func() { _ = os.Stdin.Close() })
	defer stopClose()
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetEscapeHTML(false)
	args := os.Args[1:]
	var result any
	var err error
	if len(args) > 0 && args[0] == "--apple-host" {
		err = appleHost(args[1:])
	} else {
		result, err = run(ctx, args, os.Stdin, encoder)
	}
	if err != nil {
		rpc, status := failure(err)
		_ = encoder.Encode(object{"jsonrpc": "2.0", "id": nil, "error": rpc})
		os.Exit(status)
	}
	if result != nil {
		if err := encoder.Encode(result); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	}
}
