package main

import (
	"encoding/binary"
	"io"
	"net"
	"testing"
)

func TestLocalPeer(t *testing.T) {
	if status := selfTest(); status != "verified" {
		t.Fatal(status)
	}
}

func TestLockdownQueryTypeCodec(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		var hdr [4]byte
		if _, err := io.ReadFull(c, hdr[:]); err != nil {
			return
		}
		req := make([]byte, binary.BigEndian.Uint32(hdr[:]))
		if _, err := io.ReadFull(c, req); err != nil {
			return
		}
		resp := []byte(`<plist><dict><key>Type</key><string>com.apple.mobile.lockdown</string></dict></plist>`)
		binary.BigEndian.PutUint32(hdr[:], uint32(len(resp)))
		c.Write(hdr[:])
		c.Write(resp)
	}()
	c, err := net.Dial("tcp4", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	if st := probeLockdownConn(c); st != "lockdownOK" {
		t.Fatalf("expected lockdownOK, got %s", st)
	}
}
