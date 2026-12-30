package main

import (
	"net"
	"os"
	"syscall"
)

func sameUser(conn *net.UnixConn, pid int) bool {
	fd, err := conn.SyscallConn()
	if err != nil {
		return false
	}
	var ok bool
	err = fd.Control(func(raw uintptr) {
		u, err := syscall.GetsockoptUcred(int(raw), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
		ok = err == nil && u.Uid == uint32(os.Geteuid()) && (pid == 0 || int(u.Pid) == pid)
	})
	return err == nil && ok
}
