package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
)

var coreVersion = "0.0.0"

const protocolVersion = "1.0.0"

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
		return &rpcError{Code: -32000, Message: err.Error()}, 1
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

var methods = []method{
	{"film.importAppleSequence", "Copy a supported sequence from an Apple snapshot into a new portable film", true, "source snapshot sequenceID"},
	{"composition.render", "Render a local composition using the installed MotionSwift CLI", true, "project entry compositionID output props?:object"},
	{"auth.login", "Sign in with browser OAuth and save standalone credentials", true, "noBrowser?:boolean"},
	{"auth.logout", "Remove local standalone credentials", true, ""},
	{"models.list", "List Flowcy models using FLOWCY_ACCESS_TOKEN or standalone credentials", false, "capability?"},
	{"film.create", "Create a portable film package", true, "path? filmID? mode?"},
	{"film.open", "Open a film package", false, "path?"},
	{"film.info", "Read film package metadata", false, ""},
	{"workspace.load", "Read the saved workspace layout", false, ""},
	{"workspace.save", "Replace the workspace layout", true, "layout:object"},
	{"document.snapshot", "Read portable film records and revisions", false, "entityIDs?:array"},
	{"footage.list", "List footage and sequences", false, ""},
	{"footage.import", "Import a local video, audio file or still image", true, "path name?"},
	{"footage.create", "Create caption footage with optional cues", true, "kind name segments?:array"},
	{"footage.update", "Rename footage or a sequence", true, "id name"},
	{"footage.delete", "Delete an unreferenced library item or sequence", true, "id"},
	{"sequence.create", "Create an empty timeline", true, "name? width?:integer height?:integer fps?:integer"},
	{"sequence.get", "Read a timeline and revision", false, "sequenceID"},
	{"sequence.addClip", "Add a source clip to a timeline", true, "sequenceID sourceID trackID? start?:number duration?:number inPoint?:number ripple?:boolean expectedSequenceRevision?:integer"},
	{"sequence.findGaps", "Find timeline gaps", false, "sequenceID trackID?"},
	{"sequence.closeGap", "Close a gap by rippling clips or extending a neighbor", true, "sequenceID trackID? start?:number fill? expectedSequenceRevision?:integer"},
	{"sequence.applyEdit", "Replace a timeline at a known revision", true, "sequenceID expectedSequenceRevision:integer mutationID timeline:object"},
	{"sequence.previewSnapshot", "Read a timeline and its local playback sources", false, "sequenceID"},
	{"sequence.render", "Render a timeline with FFmpeg", true, "sequenceID outputDir? container? includeAudio?:boolean includeCaptions?:boolean expectedSequenceRevision?:integer"},
	{"caption.listSegments", "Read timed caption segments", false, "captionID language?"},
	{"caption.updateSegment", "Replace caption text", true, "captionID segmentID text language?"},
	{"caption.export", "Export captions to SRT", false, "captionID path language?"},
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
			if f.name == "entityIDs" {
				itemType = "string"
			}
			properties[f.name].(object)["items"] = object{"type": itemType}
		}
		if f.required {
			required = append(required, f.name)
		}
	}
	return object{"type": "object", "properties": properties, "required": required, "additionalProperties": false}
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
			case "json", "stdio", "help", "version":
				value = "true"
			case "ripple", "no-browser":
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

func parseParams(m method, flags map[string]string) (params, error) {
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
	return p, m.validate(p)
}

func noFlags(flags map[string]string) error {
	for flag := range flags {
		return invalid("Unknown option --" + flag)
	}
	return nil
}

func help() object {
	commands := []string{"schema", "--version", "serve --stdio", "mcp", "--apple-host <ssh-host> <command>"}
	for _, m := range methods {
		commands = append(commands, commandName(m.Name))
	}
	return object{"commands": commands, "usage": "filmstudio-core <command> [--film <path>] [--auth env|standalone] [--json] [--params '{...}']",
		"auth": "Run auth login [--no-browser], then use --auth standalone. Other commands default to FLOWCY_ACCESS_TOKEN. Run auth logout to remove saved credentials."}
}

func schema() object {
	descriptors := make([]object, 0, len(methods))
	for _, m := range methods {
		descriptors = append(descriptors, object{"name": m.Name, "summary": m.Summary, "mutating": m.Mutating, "inputSchema": m.schema()})
	}
	return object{"coreVersion": coreVersion, "protocolVersion": protocolVersion, "methods": descriptors}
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
	film := flags["film"]
	delete(flags, "film")
	var s session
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
		}
		if err := noFlags(flags); err != nil {
			return nil, err
		}
		return nil, s.serve(ctx, input, output, film, name == "mcp")
	}
	for _, m := range methods {
		if commandName(m.Name) != name {
			continue
		}
		p, err := parseParams(m, flags)
		if err != nil {
			return nil, err
		}
		return s.dispatch(ctx, film, m, p)
	}
	return nil, &rpcError{Code: -32601, Message: "Command unavailable on Linux. Run filmstudio-core schema for supported commands."}
}

func ffCommand(ctx context.Context, tool string, args ...string) ([]byte, error) {
	path, err := exec.LookPath(tool)
	if err != nil {
		return nil, fmt.Errorf("%s is required; install FFmpeg with your package manager", tool)
	}
	cmd := exec.CommandContext(ctx, path, args...)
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
