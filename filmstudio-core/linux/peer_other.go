//go:build !linux

package main

import "net"

// Non-Linux development builds never host or attach to the Linux socket.
func sameUser(*net.UnixConn, int) bool { return false }
