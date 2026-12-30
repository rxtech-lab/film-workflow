package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strconv"
	"time"
)

// One local connection maps to one desktop selection. Linux hosts can use
// an SSH local forward to the Mac's loopback MCP server.
func desktopMCP(ctx context.Context, input io.Reader, out *json.Encoder, flags map[string]string) error {
	port := flags["port"]
	if port == "" {
		port = "7711"
	}
	n, err := strconv.ParseUint(port, 10, 16)
	if err != nil || n == 0 || flags["desktop"] != "true" {
		return invalid("Use mcp --desktop [--port 7711]")
	}
	delete(flags, "desktop")
	delete(flags, "port")
	if err := noFlags(flags); err != nil {
		return err
	}
	const header = "Mcp-Session-Id"
	endpoint := "http://127.0.0.1:" + port + "/mcp"
	client := http.Client{Timeout: time.Hour, Transport: &http.Transport{}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	defer client.CloseIdleConnections()
	headers := http.Header{"Content-Type": {"application/json"}}
	if token := os.Getenv("FILMSTUDIO_MCP_TOKEN"); token != "" {
		headers.Set("Authorization", "Bearer "+token)
	}
	defer func() {
		if headers.Get(header) == "" {
			return
		}
		cleanup, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		req, _ := http.NewRequestWithContext(cleanup, http.MethodDelete, endpoint, nil)
		req.Header = headers.Clone()
		if resp, err := client.Do(req); err == nil {
			resp.Body.Close()
		}
	}()
	forward := func(packet request, line []byte) (json.RawMessage, *rpcError) {
		init := packet.Method == "initialize"
		if init != (headers.Get(header) == "") {
			return nil, &rpcError{Code: -32002, Message: "Initialize the desktop session exactly once"}
		}
		req, _ := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(line))
		req.Header = headers.Clone()
		resp, err := client.Do(req)
		unavailable := &rpcError{Code: -32000, Message: "Check the FlowcyCut MCP server and port"}
		if err != nil {
			return nil, unavailable
		}
		defer resp.Body.Close()
		if resp.StatusCode == 401 {
			return nil, &rpcError{Code: -32010, Message: "Set FILMSTUDIO_MCP_TOKEN to the token in Settings > MCP Server"}
		}
		if resp.StatusCode != 200 {
			return nil, unavailable
		}
		raw, err := io.ReadAll(io.LimitReader(resp.Body, maxJSONSize+1))
		var reply params
		if err != nil || len(raw) > maxJSONSize || json.Unmarshal(raw, &reply) != nil || !bytes.Equal(packet.ID, reply["id"]) {
			return nil, &rpcError{Code: -32002, Message: "protocol.incompatible"}
		}
		if init && reply["result"] != nil {
			id := resp.Header.Get(header)
			if !uuidPattern.MatchString(id) {
				return nil, &rpcError{Code: -32002, Message: "protocol.incompatible"}
			}
			headers.Set(header, id)
		}
		return raw, nil
	}
	reader := bufio.NewScanner(input)
	reader.Buffer(make([]byte, 4096), 8<<20)
	for reader.Scan() {
		var packet request
		var reply json.RawMessage
		var failure *rpcError
		switch {
		case !json.Valid(reader.Bytes()):
			failure = &rpcError{Code: -32700, Message: "parse.error"}
		case json.Unmarshal(reader.Bytes(), &packet) != nil || packet.Version != "2.0" || packet.Method == "":
			failure = &rpcError{Code: -32600, Message: "invalid.request"}
		case len(packet.ID) == 0:
			continue
		default:
			reply, failure = forward(packet, reader.Bytes())
		}
		var result any = reply
		if failure != nil {
			result = object{"jsonrpc": "2.0", "id": packet.ID, "error": failure}
		}
		if err := out.Encode(result); err != nil {
			return err
		}
	}
	return reader.Err()
}
