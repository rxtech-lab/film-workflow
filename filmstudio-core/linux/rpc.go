package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"time"
)

type session struct {
	daemon              *daemon
	remote              *attachedClient
	clientID            string
	attached, noAttach  bool
	events              bool
	id, endpoint, token string
	models              map[string]string
	limit               *int64
	reserved            map[string]int64
	notify              func(string, object)

	auth string // Empty until explicitly selected, defaults to env.
}

func (s *session) setAuth(mode string) error {
	if mode != "env" && mode != "standalone" && mode != "host" {
		return invalid("Linux auth mode must be env, standalone or host")
	}
	if s.auth != "" && s.auth != mode {
		return invalid("Auth mode conflicts with --auth")
	}
	s.auth = mode
	return nil
}

func (s session) serve(ctx context.Context, input io.Reader, output *json.Encoder, film string, mcp bool) error {
	if mcp && film == "" {
		return invalid("mcp requires --film")
	}
	writer := &rpcOutput{writer: output}
	writer.conn, _ = input.(*net.UnixConn)
	closing := func() {
		writer.send(object{"jsonrpc": "2.0", "method": "session.closing", "params": object{"sessionID": s.id}})
	}
	stream, stop := context.WithCancel(ctx)
	defer stop()
	requests := readRequests(stream, input)
	initialized := false
	for {
		var packetIn pendingRequest
		var ok bool
		select {
		case packetIn, ok = <-requests:
		case <-stream.Done():
		}
		if !ok {
			break
		}
		if packetIn.readError != nil {
			return packetIn.readError
		}
		req := packetIn.request
		ctx := packetIn.ctx
		s.events = !mcp || s.daemon != nil
		s.notify = func(name string, value object) {
			if mcp {
				token := get(req.Params, "_meta", params{})["progressToken"]
				if token == nil || value["fraction"] == nil {
					return
				}
				name = "notifications/progress"
				value = object{"progressToken": token, "progress": value["fraction"], "total": 1}
			} else if name != "document.changed" {
				value["requestID"] = req.ID
			}
			_ = writer.send(object{"jsonrpc": "2.0", "method": name, "params": value})
		}
		var result any
		var err error
		quit := false
		switch {
		case packetIn.invalid != nil:
			err = packetIn.invalid
		case ctx.Err() != nil:
			err = ctx.Err()
		case req.Method == "initialize":
			if initialized {
				err = invalid("Session already initialized")
				break
			}
			if mcp {
				result = object{"protocolVersion": "2025-03-26", "capabilities": object{"tools": object{"listChanged": false}},
					"serverInfo": object{"name": "filmstudio-core", "version": coreVersion}}
			} else {
				if version := get(req.Params, "protocolVersion", protocolVersion); version != protocolVersion {
					err = &rpcError{Code: -32002, Message: "protocol.incompatible", Data: object{"protocolVersion": protocolVersion}}
					break
				}
				if s.attached {
					// Socket callers can supply their own host credential, never the launcher's.
					if req.Params == nil {
						req.Params = params{}
					}
					if a := get(req.Params, "auth", params{}); req.Params["auth"] == nil || get(a, "mode", "") == "env" {
						req.Params["auth"] = json.RawMessage(`{"mode":"host"}`)
					} else if get(a, "mode", "") != "host" {
						err = invalid("Attached sessions require host authentication")
						break
					}
				}
				if err = s.configure(req.Params, true); err != nil {
					break
				}
				names := make([]string, 0, len(methods))
				for _, m := range methods {
					names = append(names, m.Name)
				}
				result = object{"sessionID": s.id, "clientID": s.clientID, "protocolVersion": protocolVersion, "coreVersion": coreVersion, "schemaHash": schema()["schemaHash"], "capabilities": object{"methods": names, "notifications": notifications, "attach": !s.noAttach, "cancellation": true}}
			}
			initialized = true
			if writer.conn != nil {
				writer.conn.SetReadDeadline(time.Time{})
			}
			if s.daemon != nil && !mcp {
				defer s.daemon.subscribe(writer)()
			}
		case !initialized:
			err = invalid("Initialize the session first")
		case !mcp && req.Method == "auth.setToken":
			if s.auth != "host" || len(req.Params) != 1 || get(req.Params, "accessToken", "") == "" {
				err = invalid("auth.setToken requires host mode and an accessToken")
				break
			}
			s.token = get(req.Params, "accessToken", "")
			result = object{"ok": true}
		case req.Method == "ping":
			result = object{}
		case !mcp && req.Method == "session.disconnect":
			closing()
			result, quit = object{}, true
		case mcp:
			result, err = s.mcpCall(ctx, film, req.Method, req.Params)
		default:
			opening := req.Method == "film.create" || req.Method == "film.open"
			if opening && film != "" {
				err = invalid("A film is already open")
				break
			}
			result, err = s.callMethod(ctx, film, req.Method, req.Params, false)
			if err == nil && opening {
				path := result.(object)["path"].(string)
				var leave func()
				leave, err = s.join(stream, path, true, false)
				if err == nil {
					defer leave()
					film = path
					if s.daemon != nil {
						defer s.daemon.subscribe(writer)()
						result.(object)["sessionID"] = s.id
					}
				}
			}
		}
		packetIn.finish()
		packet := object{"jsonrpc": "2.0", "id": req.ID}
		if err != nil {
			packet["error"], _ = failure(err)
		} else {
			packet["result"] = result
		}
		if err := writer.send(packet); err != nil {
			return err
		}
		if quit {
			return nil
		}
	}
	if stream.Err() != nil && initialized && !mcp {
		closing()
	}
	return nil
}

func toolName(name string) string {
	return strings.NewReplacer(" ", "_", "-", "_").Replace(commandName(name))
}

func isTool(m method) bool {
	switch m.Name {
	case "initialize", "auth.setToken", "document.applyChanges", "auth.login", "auth.logout", "film.open", "film.create", "film.importAppleSequence", "composition.render":
		return false
	default:
		return true
	}
}

func (s session) callMethod(ctx context.Context, film, name string, p params, mcp bool) (any, error) {
	for _, m := range methods {
		if (!mcp && m.Name == name) || (mcp && isTool(m) && toolName(m.Name) == name) {
			if err := m.validate(p); err != nil {
				return nil, err
			}
			return s.dispatch(ctx, film, m, p)
		}
	}
	return nil, &rpcError{Code: -32601, Message: "method.notFound"}
}

func (s session) mcpCall(ctx context.Context, film, name string, p params) (any, error) {
	switch name {
	case "tools/list":
		var tools []object
		for _, m := range methods {
			if !isTool(m) {
				continue
			}
			tools = append(tools, object{"name": toolName(m.Name), "description": m.Summary, "inputSchema": m.schema(), "annotations": object{"readOnlyHint": !m.Mutating}})
		}
		return object{"tools": tools}, nil
	case "tools/call":
		tool := get(p, "name", "")
		found := false
		for _, m := range methods {
			if isTool(m) && toolName(m.Name) == tool {
				found = true
				break
			}
		}
		if !found {
			return nil, invalid("Unknown tool")
		}
		if token := get(p, "_meta", params{})["progressToken"]; token != nil {
			var v any
			_ = json.Unmarshal(token, &v)
			switch v.(type) {
			case string, float64:
			default:
				return nil, invalid("Invalid progress token")
			}
		}
		var args params
		if raw, exists := p["arguments"]; exists {
			if json.Unmarshal(raw, &args) != nil || args == nil {
				return nil, invalid("Expected tool arguments object")
			}
		}
		result, err := s.callMethod(ctx, film, get(p, "name", ""), args, true)
		if err != nil {
			result, _ = failure(err)
		}
		data, encodeErr := json.Marshal(result)
		if encodeErr != nil {
			return nil, encodeErr
		}
		return object{"isError": err != nil, "content": []object{{"type": "text", "text": string(data)}}}, nil
	}
	return nil, &rpcError{Code: -32601, Message: "method.notFound"}
}

func newSession() session {
	endpoint := os.Getenv("FLOWCY_BASE_URL")
	if endpoint == "" {
		endpoint = "https://flowcy.dev"
	}
	return session{id: newID(), clientID: newID(), endpoint: endpoint, reserved: map[string]int64{}, notify: func(string, object) {}}
}

func (s *session) configureFlags(flags map[string]string) error {
	p := params{}
	for _, key := range []string{"flowcyBaseURL", "models", "maxCredits"} {
		flag := commandName(key)
		if value, ok := flags[flag]; ok {
			delete(flags, flag)
			if key == "flowcyBaseURL" {
				p[key], _ = json.Marshal(value)
			} else {
				p[key] = json.RawMessage(value)
			}
		}
	}
	return s.configure(p, false)
}

func (s *session) configure(p params, rpc bool) error {
	var init method
	for _, m := range filmMethods {
		if m.Name == "initialize" {
			init = m
			break
		}
	}
	if err := init.validate(p); err != nil {
		return err
	}
	next := *s
	if raw, ok := p["auth"]; ok {
		var auth params
		if json.Unmarshal(raw, &auth) != nil {
			return invalid("Invalid auth")
		}
		mode := get(auth, "mode", "")
		if err := next.setAuth(mode); err != nil {
			return err
		}
		if mode == "host" && auth["accessToken"] != nil {
			if json.Unmarshal(auth["accessToken"], &next.token) != nil {
				return invalid("Expected accessToken")
			}
			delete(auth, "accessToken")
		}
		if len(auth) != 1 {
			return invalid("Expected auth.mode")
		}
	}
	if _, ok := p["flowcyBaseURL"]; ok {
		endpoint := get(p, "flowcyBaseURL", "")
		if rpc && next.auth != "host" && endpoint != s.endpoint {
			return invalid("Cannot redirect session credentials")
		}
		if _, err := serviceURL(endpoint); err != nil {
			return err
		}
		next.endpoint = endpoint
	}
	if raw, ok := p["models"]; ok {
		var models map[string]string
		if json.Unmarshal(raw, &models) != nil {
			return invalid("Expected model IDs")
		}
		next.models = models
	}
	if _, ok := p["maxCredits"]; ok {
		cap := get(p, "maxCredits", int64(-1))
		if cap < 0 {
			return invalid("Negative maxCredits")
		}
		if next.limit == nil || cap < *next.limit {
			next.limit = &cap
		}
	}
	*s = next
	return nil
}

var notifications = []string{"job.progress", "render.progress", "document.changed", "session.closing"}

type request struct {
	Version string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  params          `json:"params"`
}

type pendingRequest struct {
	request
	ctx                context.Context
	finish             func()
	invalid, readError error
}

// Keep reading cancellation notifications while the single writer is busy.
// Only the dispatch loop mutates session state or writes to the output stream.
func readRequests(ctx context.Context, input io.Reader) <-chan pendingRequest {
	out := make(chan pendingRequest, 8)
	go func() {
		defer close(out)
		reader := bufio.NewScanner(input)
		reader.Buffer(make([]byte, 4096), 8<<20)
		var active sync.Map
		for reader.Scan() {
			packet := pendingRequest{ctx: ctx, finish: func() {}}
			switch {
			case !json.Valid(reader.Bytes()):
				packet.invalid = &rpcError{Code: -32700, Message: "parse.error"}
			case json.Unmarshal(reader.Bytes(), &packet.request) != nil || packet.Version != "2.0" || packet.Method == "":
				packet.invalid = &rpcError{Code: -32600, Message: "invalid.request"}
			case len(packet.ID) == 0:
				var target json.RawMessage
				switch packet.Method {
				case "$/cancelRequest":
					target = packet.Params["id"]
				case "notifications/cancelled":
					target = packet.Params["requestId"]
				}
				if cancel, ok := active.Load(string(target)); ok {
					cancel.(context.CancelFunc)()
				}
				continue
			default:
				id := string(packet.ID)
				child, cancel := context.WithCancel(ctx)
				if _, duplicate := active.LoadOrStore(id, cancel); duplicate {
					cancel()
					packet.invalid = invalid("Duplicate request ID")
				} else {
					packet.ctx = child
					packet.finish = func() { active.Delete(id); cancel() }
				}
			}
			select {
			case out <- packet:
			case <-ctx.Done():
				packet.finish()
				return
			}
		}
		if err := reader.Err(); err != nil && ctx.Err() == nil {
			select {
			case out <- pendingRequest{readError: err}:
			case <-ctx.Done():
			}
		}
	}()
	return out
}
