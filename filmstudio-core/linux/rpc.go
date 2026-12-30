package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"strings"
)

type session struct {
	auth string // Empty until explicitly selected, defaults to env.
}

func (s *session) setAuth(mode string) error {
	if mode != "env" && mode != "standalone" {
		return invalid("Linux auth mode must be env or standalone")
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
	reader := bufio.NewScanner(input)
	reader.Buffer(make([]byte, 4096), 8<<20)
	sessionID := newID()
	initialized := false
	for reader.Scan() {
		var req struct {
			Version string          `json:"jsonrpc"`
			ID      json.RawMessage `json:"id"`
			Method  string          `json:"method"`
			Params  params          `json:"params"`
		}
		var result any
		var err error
		quit := false
		switch {
		case !json.Valid(reader.Bytes()):
			err = &rpcError{Code: -32700, Message: "parse.error"}
		case json.Unmarshal(reader.Bytes(), &req) != nil || req.Version != "2.0" || req.Method == "":
			err = &rpcError{Code: -32600, Message: "invalid.request"}
		case len(req.ID) == 0:
			continue
		case req.Method == "initialize":
			if initialized {
				err = invalid("Session already initialized")
				break
			}
			if mcp {
				result = object{"protocolVersion": "2024-11-05", "capabilities": object{"tools": object{}},
					"serverInfo": object{"name": "filmstudio-core", "version": coreVersion}}
			} else {
				if version := get(req.Params, "protocolVersion", protocolVersion); version != protocolVersion {
					err = &rpcError{Code: -32002, Message: "protocol.incompatible", Data: object{"protocolVersion": protocolVersion}}
					break
				}
				if raw, ok := req.Params["auth"]; ok {
					var auth params
					if json.Unmarshal(raw, &auth) != nil || len(auth) != 1 {
						err = invalid("Expected auth.mode")
						break
					}
					if err = s.setAuth(get(auth, "mode", "")); err != nil {
						break
					}
				}
				result = object{"sessionID": sessionID, "clientID": sessionID, "protocolVersion": protocolVersion}
			}
			initialized = true
		case !initialized:
			err = invalid("Initialize the session first")
		case req.Method == "ping":
			result = object{}
		case !mcp && req.Method == "session.disconnect":
			result, quit = object{}, true
		case mcp:
			result, err = s.mcpCall(ctx, film, req.Method, req.Params)
		default:
			result, err = s.callMethod(ctx, film, req.Method, req.Params, false)
			if err == nil && (req.Method == "film.create" || req.Method == "film.open") {
				film = result.(object)["path"].(string)
			}
		}
		packet := object{"jsonrpc": "2.0", "id": req.ID}
		if err != nil {
			packet["error"], _ = failure(err)
		} else {
			packet["result"] = result
		}
		if err := output.Encode(packet); err != nil {
			return err
		}
		if quit {
			return nil
		}
	}
	if ctx.Err() != nil {
		return nil
	}
	return reader.Err()
}

func toolName(name string) string {
	return strings.NewReplacer(" ", "_", "-", "_").Replace(commandName(name))
}

func isTool(m method) bool {
	switch m.Name {
	case "auth.login", "auth.logout", "film.open", "film.create", "film.importAppleSequence", "composition.render":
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
		var args params
		if raw, exists := p["arguments"]; exists {
			if json.Unmarshal(raw, &args) != nil {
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
