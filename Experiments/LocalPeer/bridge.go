package main

import "C"

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// The diagnostic and CoreDevice paths use exactly the same bridge.
// The registry serializes creation, forwarding and teardown. A stop can
// interrupt a pending wake, but no new peer can bind until close returns.
type peerIdentity struct {
	server, client [32]byte // public keys only
	udp            int
}

type bridge struct {
	identity  peerIdentity
	peer      *peer
	ctx       context.Context
	cancel    context.CancelFunc
	listeners map[uint16]net.Listener
	workers   sync.WaitGroup
	ready     bool
}

func newBridge(p *peer) *bridge {
	ctx, cancel := context.WithCancel(context.Background())
	return &bridge{peer: p, ctx: ctx, cancel: cancel, listeners: make(map[uint16]net.Listener)}
}

func (b *bridge) closeForwards() {
	b.cancel()
	for _, ln := range b.listeners {
		ln.Close()
	}
	b.workers.Wait()
}

func (b *bridge) close() {
	b.closeForwards()
	b.peer.dev.Close()
}

// A TCP connect may terminate at the proxy. Require our nonce to arrive at
// the virtual listener and return to the caller within the same deadline.
func (b *bridge) wake(dial dialFunc) bool {
	// A previous successful probe can keep the virtual TCP port in TIME_WAIT.
	// The local WireGuard peer routes the entire /32. Only the UDP endpoint must stay fixed.
	ln, err := b.peer.stack.ListenTCPAddrPort(netip.MustParseAddrPort(b.peer.route.server() + ":0"))
	if err != nil {
		return false
	}
	r := &check{peer: b.peer, listener: ln, port: ln.Addr().(*net.TCPAddr).Port}
	rand.Read(r.nonce[:])
	b.workers.Go(r.serve)
	defer ln.Close()
	defer ln.Shutdown()
	ctx, cancel := context.WithTimeout(b.ctx, 3*time.Second)
	defer cancel()
	return r.probeContext(ctx, dial) == "verified"
}

// The local WireGuard peer may continue sending data for the previous process until its own
// handshake timer fires. Keep the same UDP socket. Never learn an endpoint
// from unverified datagrams. Only the end-to-end probe can declare success.
func (b *bridge) waitReady(dial dialFunc, quick bool) int {
	bind := b.peer.bind
	before := bind.rx.Load()
	responses := bind.txT2.Load()
	previous := bind.rxT4.Load()
	start := time.Now()
	lastData := start
	waiting := false
	for attempt := 0; ; attempt++ {
		if b.ctx.Err() != nil {
			return -5
		}
		if b.wake(dial) {
			return 1
		}
		if b.ctx.Err() != nil {
			return -5
		}
		if quick {
			// A handshake response at the deadline deserves one fresh TCP probe.
			if attempt == 0 && bind.txT2.Load() != responses {
				continue
			}
			if bind.rx.Load() == before {
				return -3
			}
			return -4
		}
		now := time.Now()
		if data := bind.rxT4.Load(); data != previous {
			lastData = now
			previous = data
		}
		if attempt >= 2 && bind.rx.Load() == before {
			return -3
		}
		if attempt >= 7 {
			// The delayed handshake can land just as the outstanding TCP
			// probe expires. A response is progress, not a failed probe.
			if now.Sub(start) >= 147*time.Second {
				return -4
			}
			if bind.tx.Load() == 0 {
				if now.Sub(lastData) > 10*time.Second {
					return -4
				}
				if !waiting {
					fmt.Println("IUA_BRIDGE_WAIT reason=transport_without_handshake")
					waiting = true
				}
			} else if !waiting {
				return -4
			}
		}
		select {
		case <-b.ctx.Done():
			return -5
		case <-time.After(400 * time.Millisecond):
		}
	}
}

func (b *bridge) forward(target uint16) uint16 {
	if !b.ready || target < 49152 || b.ctx.Err() != nil {
		return 0
	}
	if ln := b.listeners[target]; ln != nil {
		return uint16(ln.Addr().(*net.TCPAddr).Port)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return 0
	}
	b.listeners[target] = ln
	b.workers.Go(func() {
		for {
			local, err := ln.Accept()
			if err != nil {
				return
			}
			b.workers.Go(func() { b.proxy(local, target) })
		}
	})
	return uint16(ln.Addr().(*net.TCPAddr).Port)
}

func (b *bridge) proxy(local net.Conn, target uint16) {
	defer local.Close()
	ctx, cancel := context.WithTimeout(b.ctx, 8*time.Second)
	remote, err := b.peer.stack.DialContextTCPAddrPort(ctx, netip.AddrPortFrom(netip.MustParseAddr(b.peer.route.client()), target))
	cancel()
	if err != nil {
		return
	}
	defer remote.Close()
	closeBoth := func() { local.Close(); remote.Close() }
	stop := context.AfterFunc(b.ctx, closeBoth)
	defer stop()
	// These are long-lived duplex sessions. An EOF invalidates the pair.
	// Wake the opposite copy even if the other end never sends another byte.
	var copies sync.WaitGroup
	copies.Go(func() { io.Copy(remote, local); closeBoth() })
	copies.Go(func() { io.Copy(local, remote); closeBoth() })
	copies.Wait()
}

type bridgeRegistry struct {
	mu     sync.Mutex
	active *bridge
	expiry *time.Timer
}

func (r *bridgeRegistry) start(server, client string, udp int, dial dialFunc, refresh bool) int {
	return r.startRoute(server, client, udp, dial, refresh, 0, false)
}

func (r *bridgeRegistry) startRoute(server, client string, udp int, dial dialFunc, refresh bool, route localRoute, quick bool) int {
	if route > 2 {
		return -1
	}
	s, err := base64.StdEncoding.Strict().DecodeString(server)
	if err != nil || len(s) != 32 || bytes.Equal(s, make([]byte, 32)) {
		return -1
	}
	c, err := base64.StdEncoding.Strict().DecodeString(client)
	if err != nil || len(c) != 32 || bytes.Equal(c, make([]byte, 32)) || udp < 1025 || udp > 65535 {
		return -1
	}
	key, err := ecdh.X25519().NewPrivateKey(s)
	if err != nil || bytes.Equal(key.PublicKey().Bytes(), c) {
		return -1
	}
	id := peerIdentity{[32]byte(key.PublicKey().Bytes()), [32]byte(c), udp}
	r.mu.Lock()
	var p *peer
	mode := "cold"
	if r.expiry != nil {
		r.expiry.Stop()
		r.expiry = nil
		if r.active.identity == id && r.active.peer.route == route {
			p = r.active.peer
			mode = "resume"
		} else {
			r.active.peer.dev.Close()
		}
		r.active = nil
	}
	if old := r.active; old != nil {
		if !refresh || !old.ready || old.identity != id || old.peer.route != route {
			r.mu.Unlock()
			return -6
		}
		old.closeForwards()
		p = old.peer
		mode = "refresh"
	}
	if p == nil {
		p, err = newPeerOnRoute(key, c, udp, 0, route)
		if err != nil {
			r.mu.Unlock()
			return -2
		}
	}
	b := newBridge(p)
	b.identity = id
	r.active = b
	b.workers.Add(1)
	r.mu.Unlock()
	started := time.Now()
	status := b.waitReady(dial, quick)
	fmt.Printf("IUA_BRIDGE_OPEN mode=%s code=%d ms=%d route=%d\n", mode, status, time.Since(started).Milliseconds(), route)
	b.workers.Done()
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.active != b {
		return -5
	}
	if status != 1 {
		bind := p.bind
		fmt.Printf("IUA_BRIDGE_WAKE code=%d rx=%d(%d/%d/%d) tx=%d(%d/%d/%d)\n",
			status, bind.rx.Load(), bind.rxT1.Load(), bind.rxT2.Load(), bind.rxT4.Load(),
			bind.tx.Load(), bind.txT1.Load(), bind.txT2.Load(), bind.txT4.Load())
		r.active = nil
		b.close()
	} else {
		b.ready = true
	}
	return status
}

func (r *bridgeRegistry) forward(target uint16) uint16 {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.active == nil {
		return 0
	}
	return r.active.forward(target)
}

// Drop every TCP listener and stream immediately. Only the authenticated
// UDP peer may be reused, and only with the same keys and local port.
func (r *bridgeRegistry) pause(ttl time.Duration) {
	r.mu.Lock()
	defer r.mu.Unlock()
	b := r.active
	if b == nil || !b.ready {
		return
	}
	b.ready = false
	b.closeForwards()
	b.listeners = nil
	r.expiry = time.AfterFunc(ttl, func() {
		r.mu.Lock()
		defer r.mu.Unlock()
		if r.active == b {
			b.peer.dev.Close()
			r.active = nil
			r.expiry = nil
		}
	})
}

func (r *bridgeRegistry) stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.expiry != nil {
		r.expiry.Stop()
		r.expiry = nil
	}
	if r.active != nil {
		r.active.close()
		r.active = nil
	}
}

var activeBridge bridgeRegistry

func systemDial(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
	return new(net.Dialer).DialContext(ctx, "tcp4", dst.String())
}

//export IUALocalBridgeStart
func IUALocalBridgeStart(server, client *C.char, udp C.int) C.int {
	return C.int(activeBridge.start(C.GoString(server), C.GoString(client), int(udp), systemDial, false))
}

//export IUALocalBridgeRoute
func IUALocalBridgeRoute(server, client *C.char, udp, slot, quick, refresh C.int) C.int {
	if slot < 0 || slot > 2 {
		return -1
	}
	return C.int(activeBridge.startRoute(C.GoString(server), C.GoString(client), int(udp), systemDial, refresh != 0, localRoute(slot), quick != 0))
}

//export IUALocalBridgeForward
func IUALocalBridgeForward(target C.ushort) C.ushort {
	return C.ushort(activeBridge.forward(uint16(target)))
}

//export IUALocalBridgePause
func IUALocalBridgePause() { activeBridge.pause(90 * time.Second) }

//export IUALocalBridgeStop
func IUALocalBridgeStop() { activeBridge.stop() }

//export IUALocalBridgeCheck
func IUALocalBridgeCheck(server, client *C.char, udp, rp C.int) C.int {
	if rp < 49152 || rp > 65535 {
		return -1
	}
	rc := IUALocalBridgeStart(server, client, udp)
	if rc != 1 {
		fmt.Printf("IUA_BRIDGE_RESULT status=startFailed code=%d\n", rc)
		return rc
	}
	defer IUALocalBridgeStop()
	port := activeBridge.forward(uint16(rp))
	if port == 0 {
		return -2
	}
	c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", port), 3*time.Second)
	status := classifyDialErr(err)
	if err == nil {
		status = probeRemotePairingConn(c)
	}
	fmt.Printf("IUA_BRIDGE_RESULT status=%s udp=%d rp=%d\n", status, udp, rp)
	if strings.HasPrefix(status, "rpHandshakeOK") {
		return 1
	}
	return 0
}
