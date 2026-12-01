//go:build linux

// Echo server behind HAProxy. Listens on a Unix socket only.
package main

import (
	"bufio"
	"fmt"
	"log"
	"net"
	"os"
	"os/user"
	"strconv"
	"syscall"
	"time"
)

const sockPath = "/run/app/echo.sock"

func main() {
	u, err := user.Lookup("haproxy")
	if err != nil {
		log.Fatal(err)
	}
	allowed, err := strconv.ParseUint(u.Uid, 10, 32)
	if err != nil {
		log.Fatal(err)
	}

	// A socket left over from a previous run makes Listen fail.
	if err := os.Remove(sockPath); err != nil && !os.IsNotExist(err) {
		log.Fatal(err)
	}
	syscall.Umask(0o117) // socket is created 0660, with no wider window before a chmod
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: sockPath, Net: "unix"})
	if err != nil {
		log.Fatal(err)
	}
	// The group comes from the setgid directory, so this process needs no haproxy membership.
	log.Printf("listening on %s, allowed peer uid=%d", sockPath, allowed)

	for {
		c, err := l.AcceptUnix()
		if err != nil {
			log.Printf("accept: %v", err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go handle(c, uint32(allowed))
	}
}

func peerUID(c *net.UnixConn) (uint32, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *syscall.Ucred
	var credErr error
	if err := raw.Control(func(fd uintptr) {
		cred, credErr = syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if credErr != nil {
		return 0, credErr
	}
	return cred.Uid, nil
}

func handle(c *net.UnixConn, allowed uint32) {
	defer c.Close()
	uid, err := peerUID(c)
	if err != nil {
		log.Printf("rejected: SO_PEERCRED: %v", err)
		return
	}
	if uid != allowed {
		log.Printf("rejected peer uid=%d (SO_PEERCRED)", uid)
		return
	}

	r := bufio.NewReader(c)
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	src, cn, err := readProxyV2(r)
	if err != nil {
		log.Printf("rejected peer uid=%d: bad PROXY v2 header: %v", uid, err)
		return
	}
	c.SetReadDeadline(time.Time{})
	log.Printf("accepted peer uid=%d src=%s caller_cn=%q", uid, src, cn)

	s := bufio.NewScanner(r) // caps a line at 64 KiB
	for s.Scan() {
		log.Printf("src=%s caller_cn=%q line=%q", src, cn, s.Text())
		c.SetWriteDeadline(time.Now().Add(30 * time.Second))
		if _, err := fmt.Fprintf(c, "echo from server [cn=%s]: %s\n", cn, s.Text()); err != nil {
			break
		}
	}
	log.Printf("closed src=%s caller_cn=%q err=%v", src, cn, s.Err())
}
