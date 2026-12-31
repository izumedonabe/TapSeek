package main

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"
)

func bridgeKeys(t *testing.T) (string, string, int, *peer) {
	return keysOnRoute(t, 0)
}

func keysOnRoute(t *testing.T, route localRoute) (string, string, int, *peer) {
	t.Helper()
	server, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	client, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	port := socket.LocalAddr().(*net.UDPAddr).Port
	socket.Close()
	p, err := newPeerOnRoute(client, server.PublicKey().Bytes(), 0, port, route)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(p.dev.Close)
	return base64.StdEncoding.EncodeToString(server.Bytes()), base64.StdEncoding.EncodeToString(client.PublicKey().Bytes()), port, p
}

func TestBridgeRoundTrip(t *testing.T) {
	s, c, port, p := bridgeKeys(t)
	var r bridgeRegistry
	defer r.stop()
	dial := func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return p.stack.DialContextTCPAddrPort(ctx, dst)
	}
	if rc := r.start(s, c, port, dial, false); rc != 1 {
		t.Fatalf("wake %d", rc)
	}
	if rc := r.start(s, c, port, dial, false); rc != -6 {
		t.Fatalf("restarted active bridge %d", rc)
	}
	ln, err := p.stack.ListenTCPAddrPort(netip.MustParseAddrPort(clientIP + ":49152"))
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err == nil {
			defer conn.Close()
			io.Copy(conn, conn)
		}
	}()
	local := r.forward(49152)
	if local == 0 || r.forward(49152) != local || r.forward(80) != 0 {
		t.Fatal("forward policy or reuse")
	}
	addr := fmt.Sprintf("127.0.0.1:%d", local)
	conn, err := net.DialTimeout("tcp4", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := conn.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	var reply [5]byte
	if _, err := io.ReadFull(conn, reply[:]); err != nil || string(reply[:]) != "hello" {
		t.Fatal("duplex forward", err)
	}
	previous := r.active.peer
	if rc := r.start(s, c, port, dial, true); rc != 1 || previous != r.active.peer {
		t.Fatalf("peer refresh %d", rc)
	}
	if len(r.active.listeners) != 0 {
		t.Fatal("stale listeners after refresh")
	}
	r.stop()
	r.stop()
	if _, err := conn.Read(reply[:]); err == nil {
		t.Fatal("live stream after stop")
	}
	if r.forward(49152) != 0 {
		t.Fatal("forward after stop")
	}
	check, err := net.Listen("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	check.Close()
	checkUDP(t, port)
}
func checkUDP(t *testing.T, port int) {
	s, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		t.Fatal(err)
	}
	s.Close()
}
func TestStopDuringWake(t *testing.T) {
	s, c, port, _ := bridgeKeys(t)
	var r bridgeRegistry
	for range 3 {
		started := make(chan struct{})
		result := make(chan int, 1)
		go func() {
			result <- r.start(s, c, port, func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
				close(started)
				<-ctx.Done()
				return nil, ctx.Err()
			}, false)
		}()
		select {
		case <-started:
		case rc := <-result:
			t.Fatal("start", rc)
		}
		if r.forward(49152) != 0 {
			t.Fatal("forward before wake")
		}
		r.stop()
		if rc := <-result; rc != -5 {
			t.Fatal(rc)
		}
		checkUDP(t, port)
	}
}
func TestNoFalseWake(t *testing.T) {
	s, c, port, _ := bridgeKeys(t)
	var r bridgeRegistry
	if r.start(s, c, -1, nil, false) != -1 || r.start(s, c, 65536, nil, false) != -1 || r.start("bad", c, port, nil, false) != -1 {
		t.Fatal("invalid parameters")
	}
	// A local proxy that echoes bytes is insufficient to validate the route.
	key, _ := base64.StdEncoding.DecodeString(s)
	priv, _ := ecdh.X25519().NewPrivateKey(key)
	pub, _ := base64.StdEncoding.DecodeString(c)
	p, err := newPeerOnPort(priv, pub, port, 0)
	if err != nil {
		t.Fatal(err)
	}
	b := newBridge(p)
	defer b.close()
	if b.wake(func(context.Context, netip.AddrPort) (net.Conn, error) {
		a, z := net.Pipe()
		go func() {
			defer z.Close()
			data := make([]byte, 32)
			io.ReadFull(z, data)
			z.Write(append([]byte("IUA:"), data...))
		}()
		return a, nil
	}) {
		t.Fatal("accepted a proxy reply outside WireGuard")
	}
}

// The remote side retains its session after a process restart. Use a real
// wireguard-go peer to exercise the fixed-port path without changing the client peer.
func TestRestartWithLiveRemote(t *testing.T) {
	s, c, port, p := bridgeKeys(t)
	var r bridgeRegistry
	defer r.stop()
	dial := func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return p.stack.DialContextTCPAddrPort(ctx, dst)
	}
	for i := 0; i < 2; i++ {
		if rc := r.start(s, c, port, dial, false); rc != 1 {
			t.Fatalf("start %d failed: %d", i, rc)
		}
		r.stop()
	}
}

func TestPauseReleasesTCPAndResumesPeer(t *testing.T) {
	s, c, port, p := bridgeKeys(t)
	var r bridgeRegistry
	defer r.stop()
	dial := func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return p.stack.DialContextTCPAddrPort(ctx, dst)
	}
	if rc := r.start(s, c, port, dial, false); rc != 1 {
		t.Fatal(rc)
	}
	first := r.active.peer
	tcp := r.forward(49152)
	if tcp == 0 {
		t.Fatal("forward")
	}
	r.pause(30 * time.Second)
	if r.forward(49152) != 0 {
		t.Fatal("forward while paused")
	}
	ln, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", tcp))
	if err != nil {
		t.Fatal(err)
	}
	ln.Close()
	for i := 0; i < 3; i++ {
		if rc := r.start(s, c, port, dial, false); rc != 1 || r.active.peer != first {
			t.Fatal("resume", i, rc)
		}
		if i < 2 {
			r.pause(30 * time.Second)
		}
	}
	r.pause(10 * time.Millisecond)
	deadline := time.Now().Add(5 * time.Second)
	for {
		r.mu.Lock()
		expired := r.active == nil && r.expiry == nil
		r.mu.Unlock()
		if expired {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("peer not released")
		}
		time.Sleep(10 * time.Millisecond)
	}
	checkUDP(t, port)
}

// The dial stub returns immediately. Wait for the first fixture packet to
// reach the bind before counting failed probes, even on a busy race build.
func sendOldData(t *testing.T, ctx context.Context, r *bridgeRegistry, sender *net.UDPConn) {
	t.Helper()
	r.mu.Lock()
	bind := r.active.peer.bind
	r.mu.Unlock()
	var packet [32]byte
	packet[0] = 4
	if _, err := sender.Write(packet[:]); err != nil {
		t.Error(err)
		return
	}
	for bind.rx.Load() == 0 {
		select {
		case <-ctx.Done():
			t.Error("test datagram did not reach loopback socket")
			return
		case <-time.After(time.Millisecond):
		}
	}
}

func TestNoUDPAndOnlyOldData(t *testing.T) {
	s, c, port, _ := bridgeKeys(t)
	var r bridgeRegistry
	defer r.stop()
	offline := func(context.Context, netip.AddrPort) (net.Conn, error) { return nil, net.ErrClosed }
	if rc := r.start(s, c, port, offline, false); rc != -3 {
		t.Fatalf("no UDP: %d", rc)
	}
	checkUDP(t, port)
	sender, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	// Unauthenticated transport cannot redirect the peer or pass a probe.
	var count int
	waiting := make(chan struct{})
	result := make(chan int, 1)
	go func() {
		result <- r.start(s, c, port, func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
			sendOldData(t, ctx, &r, sender)
			count++
			if count == 9 {
				close(waiting)
				<-ctx.Done()
			}
			return nil, net.ErrClosed
		}, false)
	}()
	select {
	case rc := <-result:
		t.Fatalf("stopped before late re-handshake: %d", rc)
	case <-waiting:
	}
	sender.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if n, _, _ := sender.ReadFromUDP(make([]byte, 512)); n != 0 {
		t.Fatal("unsolicited data selected endpoint")
	}
	r.stop()
	if rc := <-result; rc != -5 {
		t.Fatalf("expected cancellation, got %d", rc)
	}
	checkUDP(t, port)
}

// Reproduce the iPhone failure: old traffic for eight probes, then a valid
// handshake at the end of a failed probe. The next fresh TCP probe must run.
func TestHandshakeAfterProbeExpiry(t *testing.T) {
	s, c, port, p := bridgeKeys(t)
	var r bridgeRegistry
	defer r.stop()
	sender, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	calls := 0
	dial := func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		calls++
		if calls <= 8 {
			sendOldData(t, ctx, &r, sender)
			return nil, net.ErrClosed
		}
		c, err := p.stack.DialContextTCPAddrPort(ctx, dst)
		if calls == 9 {
			if err != nil {
				t.Errorf("delayed handshake: %v", err)
			} else {
				c.Close()
			}
			return nil, context.DeadlineExceeded
		}
		return c, err
	}
	if rc := r.start(s, c, port, dial, false); rc != 1 || calls < 10 {
		t.Fatalf("start=%d attempts=%d", rc, calls)
	}
}

// Simulate three process starts without restarting any remote peer.
func TestIndependentPeerRoutes(t *testing.T) {
	var r bridgeRegistry
	defer r.stop()
	for i := localRoute(0); i <= 2; i++ {
		s, c, port, p := keysOnRoute(t, i)
		if i == 1 {
			offline := func(context.Context, netip.AddrPort) (net.Conn, error) { return nil, net.ErrClosed }
			if rc := r.startRoute(s, c, port, offline, false, i, true); rc != -3 {
				t.Fatalf("missing standby returned %d", rc)
			}
			checkUDP(t, port)
		}
		retry := i == 1
		dial := func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
			if dst.Addr().String() != i.server() {
				t.Errorf("wrong wake route %v", dst)
			}
			conn, err := p.stack.DialContextTCPAddrPort(ctx, dst)
			if retry && err == nil {
				retry = false
				conn.Close()
				return nil, context.DeadlineExceeded
			}
			return conn, err
		}
		if rc := r.startRoute(s, c, port, dial, false, i, true); rc != 1 {
			t.Fatalf("route %d start %d", i, rc)
		}
		ln, err := p.stack.ListenTCPAddrPort(netip.MustParseAddrPort(i.client() + ":49152"))
		if err != nil {
			t.Fatal(err)
		}
		go func() {
			conn, err := ln.Accept()
			if err == nil {
				defer conn.Close()
				io.Copy(conn, conn)
			}
		}()
		local := r.forward(49152)
		conn, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", local), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		conn.SetDeadline(time.Now().Add(8 * time.Second))
		if _, err := conn.Write([]byte{byte(i)}); err != nil {
			t.Fatal(err)
		}
		var reply [1]byte
		if _, err := io.ReadFull(conn, reply[:]); err != nil || reply[0] != byte(i) {
			t.Fatal("wrong relay", err)
		}
		conn.Close()
		ln.Close()
		r.stop()
		checkUDP(t, port)
	}
	if r.startRoute("", "", 0, nil, false, 3, true) != -1 {
		t.Fatal("route outside allowlist")
	}
}
