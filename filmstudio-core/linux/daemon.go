package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

type ownerRecord struct {
	PID     int    `json:"pid"`
	Socket  string `json:"socketPath,omitempty"`
	Session string `json:"sessionID"`
}

// The flock is authoritative. Never unlink its inode or use a PID alone to
// decide whether a copied package or a crashed owner still holds a film.
func (s *session) join(ctx context.Context, path string, persistent, allowAttach bool) (func(), error) {
	noop := func() {}
	if path == "" {
		return noop, nil
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return noop, nil
	} // dispatch handles missing films and creation
	defer root.Close()
	var meta metadata
	if readJSON(root, "Document.json", &meta) != nil || meta.Storage != portableStorage || meta.Format != portableFormatVersion {
		return noop, nil // never create Linux locks inside Apple packages
	}
	lock, err := root.OpenFile(".core.lock", os.O_CREATE|os.O_RDWR|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	defer func() {
		if lock != nil {
			lock.Close()
		}
	}()
	info, err := lock.Stat()
	if err != nil {
		return nil, err
	}
	entry, err := root.Lstat(".core.lock")
	if err != nil || !info.Mode().IsRegular() || !os.SameFile(info, entry) || !privateToUser(info) || info.Sys().(*syscall.Stat_t).Nlink != 1 {
		return nil, invalid("Invalid film session lock")
	}
	mode := syscall.LOCK_SH
	if persistent {
		mode = syscall.LOCK_EX
	}
	for attempt := 0; ; attempt++ {
		err = syscall.Flock(int(lock.Fd()), mode|syscall.LOCK_NB)
		if err == nil {
			release := lock.Close
			lockFile := lock
			lock = nil
			if !persistent {
				return func() { release() }, nil
			}
			d, err := startDaemon(ctx, path, s.id, lockFile, !s.noAttach)
			if err != nil {
				release()
				return nil, err
			}
			s.daemon = d
			return func() { d.finish(); release() }, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, err
		}
		var owner ownerRecord
		if json.NewDecoder(io.NewSectionReader(lock, 0, 4096)).Decode(&owner) == nil && owner.PID > 0 && uuidPattern.MatchString(owner.Session) {
			if !allowAttach || s.noAttach || (owner.Socket == "" && syscall.Kill(owner.PID, 0) == nil) {
				return nil, &rpcError{Code: -32001, Message: "film.locked", Data: owner}
			}
			c, err := dialOwner(owner)
			if err == nil {
				s.remote = c
				if err = c.initialize(ctx, *s, owner); err != nil {
					c.Close()
					return nil, err
				}
				return func() { c.Close() }, nil
			}
		}
		// The winner may still be opening the socket or publishing metadata.
		if attempt >= 50 {
			return nil, &rpcError{Code: -32001, Message: "film.locked", Data: owner}
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(10 * time.Millisecond):
		}
	}
}

type daemon struct {
	listener *net.UnixListener
	serial   chan struct{}
	mu       sync.Mutex
	peers    map[*rpcOutput]bool
	clients  int
	done     chan struct{}
}

type rpcOutput struct {
	mu     sync.Mutex
	writer *json.Encoder
	conn   *net.UnixConn
}

func (o *rpcOutput) send(packet object) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.conn != nil {
		o.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	}
	err := o.writer.Encode(packet)
	if err != nil && o.conn != nil {
		o.conn.Close()
	}
	return err
}

func (d *daemon) subscribe(o *rpcOutput) func() {
	d.mu.Lock()
	d.peers[o] = true
	d.mu.Unlock()
	return func() { d.mu.Lock(); delete(d.peers, o); d.mu.Unlock() }
}

func (d *daemon) broadcast(event object) {
	d.mu.Lock()
	var peers []*rpcOutput
	for p := range d.peers {
		peers = append(peers, p)
	}
	d.mu.Unlock()
	for _, p := range peers {
		p.send(object{"jsonrpc": "2.0", "method": "document.changed", "params": event})
	}
}

func startDaemon(ctx context.Context, path, id string, lock *os.File, attach bool) (*daemon, error) {
	d := &daemon{serial: make(chan struct{}, 1), peers: make(map[*rpcOutput]bool), clients: 1, done: make(chan struct{})}
	record := ownerRecord{PID: os.Getpid(), Session: id}
	if attach {
		dir, err := os.MkdirTemp("", "filmstudio-")
		if err != nil {
			return nil, err
		}
		record.Socket = filepath.Join(dir, "core.sock")
		d.listener, err = net.ListenUnix("unix", &net.UnixAddr{Name: record.Socket, Net: "unix"})
		if err != nil {
			os.Remove(dir)
			return nil, err
		}
	}
	err := lock.Truncate(0)
	if err == nil {
		err = json.NewEncoder(lock).Encode(record)
	}
	if err != nil {
		d.cleanup()
		return nil, err
	}
	if d.listener != nil {
		go d.accept(ctx, path, id)
	}
	return d, nil
}

func (d *daemon) accept(ctx context.Context, path, id string) {
	for {
		conn, err := d.listener.AcceptUnix()
		if err != nil {
			return
		}
		if !sameUser(conn, 0) {
			conn.Close()
			continue
		}
		d.mu.Lock()
		if d.clients == 0 {
			d.mu.Unlock()
			conn.Close()
			return
		}
		d.clients++
		d.mu.Unlock()
		go func() {
			defer d.leave()
			defer conn.Close()
			stop := context.AfterFunc(ctx, func() { conn.Close() })
			defer stop()
			conn.SetReadDeadline(time.Now().Add(10 * time.Second))
			peer := newSession()
			peer.daemon, peer.id, peer.attached = d, id, true
			peer.endpoint = "https://flowcy.dev"
			_ = peer.serve(ctx, conn, json.NewEncoder(conn), path, false)
		}()
	}
}

func (d *daemon) leave() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.clients--
	if d.clients == 0 {
		close(d.done)
	}
}

func (d *daemon) cleanup() {
	if d.listener != nil {
		d.listener.Close()
		os.Remove(filepath.Dir(d.listener.Addr().String()))
	}
}

func (d *daemon) finish() {
	d.leave()
	<-d.done
	d.cleanup()
}

// A CLI/MCP client uses the same JSON-RPC as a direct socket client. Keep
// the connection for its lifetime so limits and cancellations stay per peer.
type attachedClient struct {
	*net.UnixConn
	input  *json.Decoder
	output *json.Encoder
	seq    int
}

func dialOwner(record ownerRecord) (*attachedClient, error) {
	parent, err := os.Lstat(filepath.Dir(record.Socket))
	if err != nil || !parent.IsDir() || !privateToUser(parent) || !filepath.IsAbs(record.Socket) || filepath.Base(record.Socket) != "core.sock" {
		return nil, invalid("Invalid session socket")
	}
	conn, err := net.DialTimeout("unix", record.Socket, time.Second)
	if err != nil {
		return nil, err
	}
	c := conn.(*net.UnixConn)
	if !sameUser(c, record.PID) {
		c.Close()
		return nil, invalid("Unexpected socket owner")
	}
	return &attachedClient{UnixConn: c, input: json.NewDecoder(c), output: json.NewEncoder(c)}, nil
}

func (c *attachedClient) initialize(ctx context.Context, s session, owner ownerRecord) error {
	p := object{"auth": object{"mode": "host"}, "flowcyBaseURL": s.endpoint, "protocolVersion": protocolVersion}
	if s.models != nil {
		p["models"] = s.models
	}
	if s.limit != nil {
		p["maxCredits"] = *s.limit
	}
	c.SetDeadline(time.Now().Add(10 * time.Second))
	defer c.SetDeadline(time.Time{})
	raw, err := c.call(ctx, "initialize", p, s.notify)
	if err != nil {
		return err
	}
	var result struct{ SessionID string }
	if json.Unmarshal(raw, &result) != nil || result.SessionID != owner.Session {
		return invalid("Unexpected film session")
	}
	return nil
}

func (c *attachedClient) call(ctx context.Context, method string, p any, notify func(string, object)) (json.RawMessage, error) {
	c.seq++
	id := c.seq
	if err := c.output.Encode(object{"jsonrpc": "2.0", "method": method, "params": p, "id": id}); err != nil {
		return nil, err
	}
	done := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		defer close(done)
		c.SetDeadline(time.Now().Add(5 * time.Second))
		c.output.Encode(object{"jsonrpc": "2.0", "method": "$/cancelRequest", "params": object{"id": id}})
	})
	defer func() {
		if !stop() {
			<-done
			c.SetDeadline(time.Time{})
		}
	}()
	for {
		var packet struct {
			Method string
			Params object
			ID     int
			Error  *rpcError
			Result json.RawMessage
		}
		if err := c.input.Decode(&packet); err != nil {
			return nil, err
		}
		if packet.Method != "" {
			if packet.Method == "job.progress" || packet.Method == "render.progress" {
				notify(packet.Method, packet.Params)
			}
			continue
		}
		if packet.ID != id {
			return nil, invalid("Unexpected response ID")
		}
		if packet.Error != nil {
			return nil, packet.Error
		}
		return packet.Result, nil
	}
}

func (s session) forward(ctx context.Context, name string, p params) (any, error) {
	if name == "film.open" {
		name, p = "film.info", params{}
	}
	for _, key := range []string{"path", "outputDir"} {
		if path := get(p, key, ""); path != "" {
			absolute, err := filepath.Abs(path)
			if err != nil {
				return nil, err
			}
			p[key], _ = json.Marshal(absolute)
		}
	}
	if needsFlowcy(name) {
		token := s.token
		switch s.auth {
		case "standalone":
			base, err := serviceURL(s.endpoint)
			if err != nil {
				return nil, err
			}
			auth, err := newStandaloneAuth(base)
			if err != nil {
				return nil, err
			}
			token, err = auth.accessToken(ctx, "")
			if err != nil {
				return nil, err
			}
		case "env", "":
			token = os.Getenv("FLOWCY_ACCESS_TOKEN")
		}
		if token != "" {
			if _, err := s.remote.call(ctx, "auth.setToken", object{"accessToken": token}, s.notify); err != nil {
				return nil, err
			}
		}
	}
	return s.remote.call(ctx, name, p, s.notify)
}
