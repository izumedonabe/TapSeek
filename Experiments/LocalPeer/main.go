// IUA loopback-only WireGuard transport and device diagnostics.
package main

import "C"

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const serverIP = "10.7.0.1"
const clientIP = "10.7.0.10"

// The only real UDP socket is restricted to this device.
type loopBind struct {
	conn.StdNetBind
	socket           atomic.Pointer[net.UDPConn]
	rx, tx           atomic.Int64
	rxT1, rxT2, rxT4 atomic.Int64
	txT1, txT2, txT4 atomic.Int64
}

func (b *loopBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	s, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(port)})
	if err != nil {
		return nil, 0, err
	}
	if !b.socket.CompareAndSwap(nil, s) {
		s.Close()
		return nil, 0, conn.ErrBindAlreadyOpen
	}
	read := func(p [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
		n, src, err := s.ReadFromUDPAddrPort(p[0])
		if err != nil {
			return 0, err
		}
		if !src.Addr().IsLoopback() {
			return 0, nil
		}
		if n >= 4 {
			switch binary.LittleEndian.Uint32(p[0][:4]) {
			case 1:
				b.rxT1.Add(1)
			case 2:
				b.rxT2.Add(1)
			case 4:
				b.rxT4.Add(1)
			}
		}
		sizes[0] = n
		eps[0] = &conn.StdNetEndpoint{AddrPort: src}
		b.rx.Add(1)
		return 1, nil
	}
	return []conn.ReceiveFunc{read}, uint16(s.LocalAddr().(*net.UDPAddr).Port), nil
}
func (b *loopBind) BatchSize() int       { return 1 }
func (b *loopBind) SetMark(uint32) error { return nil }
func (b *loopBind) Close() error {
	if s := b.socket.Swap(nil); s != nil {
		return s.Close()
	}
	return nil
}
func (b *loopBind) Send(bufs [][]byte, ep conn.Endpoint) error {
	dst, ok := ep.(*conn.StdNetEndpoint)
	if !ok || !dst.DstIP().IsLoopback() {
		return conn.ErrWrongEndpointType
	}
	s := b.socket.Load()
	if s == nil {
		return net.ErrClosed
	}
	for _, buf := range bufs {
		if len(buf) >= 4 {
			switch buf[0] {
			case 1:
				b.txT1.Add(1)
			case 2:
				b.txT2.Add(1)
			case 4:
				b.txT4.Add(1)
			}
		}
		if _, err := s.WriteToUDPAddrPort(buf, dst.AddrPort); err != nil {
			return err
		}
		b.tx.Add(1)
	}
	return nil
}

// A standby node gets its own /32 and UDP socket. Never accept a
// destination address from a configuration file or a tool request.
type localRoute uint8

func (r localRoute) server() string { return fmt.Sprintf("10.7.%d.1", r) }
func (r localRoute) client() string { return fmt.Sprintf("10.7.%d.10", r) }

type peer struct {
	route localRoute
	bind  *loopBind
	dev   *device.Device
	stack *netstack.Net
}

func newPeerOnPort(key *ecdh.PrivateKey, remote []byte, listenPort, remotePort int) (*peer, error) {
	return newPeerOnRoute(key, remote, listenPort, remotePort, 0)
}

func newPeerOnRoute(key *ecdh.PrivateKey, remote []byte, listenPort, remotePort int, route localRoute) (*peer, error) {
	if route > 2 {
		return nil, errors.New("unknown local route")
	}
	local, other := route.server(), route.client()
	endpoint := ""
	if remotePort > 0 {
		local, other = other, local
		endpoint = fmt.Sprintf("endpoint=127.0.0.1:%d\n", remotePort)
	}
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(local)}, nil, 1280)
	if err != nil {
		return nil, err
	}
	b := new(loopBind)
	dev := device.NewDevice(tun, b, device.NewLogger(device.LogLevelSilent, ""))
	cfg := fmt.Sprintf("private_key=%x\nlisten_port=%d\npublic_key=%x\nallowed_ip=%s/32\n%s", key.Bytes(), listenPort, remote, other, endpoint)
	if err = dev.IpcSet(cfg); err == nil {
		err = dev.Up()
	}
	if err != nil {
		dev.Close()
		return nil, errors.New("peer setup")
	}
	return &peer{route, b, dev, stack}, nil
}
func newPeer(key *ecdh.PrivateKey, remote []byte, port int) (*peer, error) {
	return newPeerOnPort(key, remote, 0, port)
}
func (p *peer) port() int { return p.bind.socket.Load().LocalAddr().(*net.UDPAddr).Port }

type check struct {
	peer      *peer
	listener  net.Listener
	port      int
	nonce     [32]byte
	validated atomic.Bool
	connected atomic.Bool
	accepted  atomic.Bool
	once      sync.Once
}

func prepare(remote []byte) (*check, string, error) {
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return nil, "", err
	}
	p, err := newPeer(key, remote, 0)
	if err != nil {
		return nil, "", err
	}
	l, err := p.stack.ListenTCPAddrPort(netip.MustParseAddrPort(serverIP + ":0"))
	if err != nil {
		p.dev.Close()
		return nil, "", err
	}
	r := &check{peer: p, listener: l, port: l.Addr().(*net.TCPAddr).Port}
	rand.Read(r.nonce[:])
	go r.serve()
	return r, base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()), nil
}
func (r *check) close() { r.once.Do(func() { r.listener.Close(); r.peer.dev.Close() }) }
func (r *check) serve() {
	c, err := r.listener.Accept()
	if err != nil {
		return
	}
	defer c.Close()
	r.accepted.Store(true)
	c.SetDeadline(time.Now().Add(5 * time.Second))
	var msg [32]byte
	if _, err = io.ReadFull(c, msg[:]); err != nil || !bytes.Equal(msg[:], r.nonce[:]) {
		return
	}
	r.validated.Store(true)
	c.Write(append([]byte("IUA:"), msg[:]...))
}

type dialFunc func(context.Context, netip.AddrPort) (net.Conn, error)

func (r *check) probe(dial dialFunc) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return r.probeContext(ctx, dial)
}

func (r *check) probeContext(ctx context.Context, dial dialFunc) string {
	dst := netip.AddrPortFrom(netip.MustParseAddr(r.peer.route.server()), uint16(r.port))
	c, err := dial(ctx, dst)
	if err != nil {
		return "dialFailed"
	}
	defer c.Close()
	r.connected.Store(true)
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	deadline, _ := ctx.Deadline()
	c.SetDeadline(deadline)
	if _, err := c.Write(r.nonce[:]); err != nil {
		return "writeFailed"
	}
	var reply [36]byte
	if _, err := io.ReadFull(c, reply[:]); err != nil {
		return "readFailed"
	}
	if !r.validated.Load() || !bytes.Equal(reply[:], append([]byte("IUA:"), r.nonce[:]...)) {
		return "invalidReply"
	}
	return "verified"
}

func selfTest() string {
	clientKey, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		return "setupFailed"
	}
	r, serverKey, err := prepare(clientKey.PublicKey().Bytes())
	if err != nil {
		return "setupFailed"
	}
	defer r.close()
	pub, err := base64.StdEncoding.DecodeString(serverKey)
	if err != nil {
		return "setupFailed"
	}
	c, err := newPeer(clientKey, pub, r.peer.port())
	if err != nil {
		return "setupFailed"
	}
	defer c.dev.Close()
	result := r.probe(func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return c.stack.DialContextTCPAddrPort(ctx, dst)
	})
	if result == "verified" && (r.peer.bind.rx.Load() == 0 || r.peer.bind.tx.Load() == 0) {
		return "missingUDP"
	}
	return result
}

//export IUALocalSelfTest
func IUALocalSelfTest() C.int {
	result := selfTest()
	fmt.Printf("IUA_WG_SELF status=%s\n", result)
	if result == "verified" {
		return 1
	}
	return 0
}

//export IUALocalPeer
func IUALocalPeer(clientKey, tempDir *C.char) C.int {
	remote, err := base64.StdEncoding.DecodeString(C.GoString(clientKey))
	if err != nil || len(remote) != 32 {
		return -1
	}
	run, pub, err := prepare(remote)
	if err != nil {
		return -2
	}
	defer run.close()
	// This is a public key. Neither private key nor the challenge is logged.
	fmt.Printf("IUA_WG_READY udp=%d tcp=%d pub=%s\n", run.peer.port(), run.port, pub)
	// Require a fresh acknowledgement from the host after it verifies the WireGuard route.
	gate := filepath.Join(C.GoString(tempDir), fmt.Sprintf("iua-%d-%d.ready", run.peer.port(), run.port))
	defer os.Remove(gate)
	deadline := time.Now().Add(35 * time.Second)
	for {
		if time.Now().After(deadline) {
			fmt.Println("IUA_WG_RESULT status=noRouteConfirmation")
			return -3
		}
		if data, err := os.ReadFile(gate); err == nil && string(data) == pub {
			break
		}
		time.Sleep(150 * time.Millisecond)
	}
	result := run.probe(func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp4", dst.String())
	})
	fmt.Printf("IUA_WG_RESULT status=%s client=%t rx=%d tx=%d accepted=%t verifiedRequest=%t\n", result, run.connected.Load(), run.peer.bind.rx.Load(), run.peer.bind.tx.Load(), run.accepted.Load(), run.validated.Load())
	if result == "verified" {
		return 1
	}
	return 0
}

const rpHandshakeJSON = `{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}`

func probeRemotePairingConn(c net.Conn) string {
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	payload := []byte(rpHandshakeJSON)
	hdr := make([]byte, 11)
	copy(hdr[:9], "RPPairing")
	binary.BigEndian.PutUint16(hdr[9:11], uint16(len(payload)))
	if _, err := c.Write(hdr); err != nil {
		return "writeHdrFailed"
	}
	if _, err := c.Write(payload); err != nil {
		return "writeBodyFailed"
	}
	var rhdr [11]byte
	if nread, err := io.ReadFull(c, rhdr[:]); err != nil {
		return fmt.Sprintf("readHdrErr(%d:%s)", nread, strings.ReplaceAll(err.Error(), " ", "_"))
	}
	if string(rhdr[:9]) != "RPPairing" {
		return "badMagic"
	}
	n := int(binary.BigEndian.Uint16(rhdr[9:11]))
	if n == 0 || n > 8192 {
		return fmt.Sprintf("badLen_%d", n)
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(c, body); err != nil {
		return "readBodyErr"
	}
	if bytes.Contains(body, []byte("wireProtocolVersion")) && bytes.Contains(body, []byte("handshake")) {
		return fmt.Sprintf("rpHandshakeOK(%dB)", n)
	}
	return "unexpectedReply"
}

const queryTypePlist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>iua-probe</string>
	<key>ProtocolVersion</key>
	<string>2</string>
	<key>Request</key>
	<string>QueryType</string>
</dict>
</plist>`

func classifyDialErr(err error) string {
	if err == nil {
		return "ok"
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return "dialTimeout"
	}
	var errno syscall.Errno
	if errors.As(err, &errno) {
		switch errno {
		case syscall.ECONNREFUSED:
			return "connRefused"
		case syscall.EHOSTUNREACH:
			return "hostUnreach"
		case syscall.ENETUNREACH:
			return "netUnreach"
		case syscall.EACCES, syscall.EPERM:
			return "permDenied"
		default:
			return fmt.Sprintf("errno_%d", int(errno))
		}
	}
	if strings.Contains(err.Error(), "refused") {
		return "connRefused"
	}
	if strings.Contains(err.Error(), "reset") {
		return "connReset"
	}
	return "dialErr"
}

func probeLockdownConn(c net.Conn) string {
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	payload := []byte(queryTypePlist)
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := c.Write(hdr[:]); err != nil {
		return "writeHdrFailed"
	}
	if _, err := c.Write(payload); err != nil {
		return "writeBodyFailed"
	}
	var rhdr [4]byte
	if nread, err := io.ReadFull(c, rhdr[:]); err != nil {
		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return fmt.Sprintf("readEOF_%d", nread)
		}
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return fmt.Sprintf("readTimeout_%d", nread)
		}
		return fmt.Sprintf("readHdrErr(%d:%s)", nread, strings.ReplaceAll(err.Error(), " ", "_"))
	}
	n := binary.BigEndian.Uint32(rhdr[:])
	if n == 0 || n > 4096 {
		return fmt.Sprintf("badReplyLen_%d", n)
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(c, body); err != nil {
		return "readBodyErr"
	}
	if bytes.Contains(body, []byte("com.apple.mobile.lockdown")) {
		return "lockdownOK"
	}
	return "unexpectedReply"
}

func ipScope(ip net.IP) string {
	v4 := ip.To4()
	if v4 == nil {
		return "v6"
	}
	switch {
	case v4[0] == 127:
		return "loopback"
	case v4[0] == 10:
		return "rfc1918_10"
	case v4[0] == 172 && v4[1] >= 16 && v4[1] <= 31:
		return "rfc1918_172"
	case v4[0] == 192 && v4[1] == 168:
		return "rfc1918_192"
	case v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127:
		return "cgnat"
	case v4[0] == 169 && v4[1] == 254:
		return "linklocal"
	default:
		return "other"
	}
}

func probeDirectLockdown() int {
	okCount := 0
	checkAddr := func(label, scope, addr string) {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		c, err := new(net.Dialer).DialContext(ctx, "tcp4", addr)
		if err != nil {
			fmt.Printf("IUA_DIRECT_LD if=%s scope=%s status=%s\n", label, scope, classifyDialErr(err))
			return
		}
		st := probeLockdownConn(c)
		if st == "lockdownOK" {
			okCount++
		}
		fmt.Printf("IUA_DIRECT_LD if=%s scope=%s status=%s\n", label, scope, st)
	}

	checkAddr("lo0", "loopback", "127.0.0.1:62078")

	ifaces, err := net.Interfaces()
	if err == nil {
		for _, iface := range ifaces {
			if iface.Flags&net.FlagUp == 0 {
				continue
			}
			if !strings.HasPrefix(iface.Name, "en") && !strings.HasPrefix(iface.Name, "utun") {
				continue
			}
			addrs, err := iface.Addrs()
			if err != nil {
				continue
			}
			for _, a := range addrs {
				ipNet, ok := a.(*net.IPNet)
				if !ok {
					continue
				}
				v4 := ipNet.IP.To4()
				if v4 == nil || v4.IsLoopback() {
					continue
				}
				checkAddr(iface.Name, ipScope(v4), fmt.Sprintf("%s:62078", v4.String()))
			}
		}
	}
	return okCount
}

func probeInboundEcho(stack *netstack.Net, echoPort int) (string, string) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	dst := netip.AddrPortFrom(netip.MustParseAddr(clientIP), uint16(echoPort))
	c, err := stack.DialContextTCPAddrPort(ctx, dst)
	if err != nil {
		return classifyDialErr(err), "none"
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	var buf [7]byte
	if _, err := io.ReadFull(c, buf[:]); err != nil {
		return "readFailed", "none"
	}
	if string(buf[:]) != "ECHO_OK" {
		return "badEcho", "none"
	}
	return "echoOK", "matched"
}

//export IUALocalDirectLockdown
func IUALocalDirectLockdown() C.int {
	ok := probeDirectLockdown()
	fmt.Printf("IUA_DIRECT_LD_DONE ok=%d\n", ok)
	return C.int(ok)
}

//export IUALocalLockdownProbe
func IUALocalLockdownProbe(clientKey, tempDir *C.char) C.int {
	directOK := probeDirectLockdown()
	remote, err := base64.StdEncoding.DecodeString(C.GoString(clientKey))
	if err != nil || len(remote) != 32 {
		fmt.Printf("IUA_WG_PROBE_RESULT status=badKey directOK=%d\n", directOK)
		return -1
	}
	run, pub, err := prepare(remote)
	if err != nil {
		fmt.Printf("IUA_WG_PROBE_RESULT status=setupFailed directOK=%d\n", directOK)
		return -2
	}
	defer run.close()

	echoLn, err := net.Listen("tcp4", "0.0.0.0:0")
	if err != nil {
		fmt.Printf("IUA_WG_PROBE_RESULT status=echoListenFailed directOK=%d\n", directOK)
		return -2
	}
	defer echoLn.Close()
	echoPort := echoLn.Addr().(*net.TCPAddr).Port
	var echoPeerInfo atomic.Value
	echoPeerInfo.Store("none")
	go func() {
		c, err := echoLn.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		info := "unknown"
		if ra, ok := c.RemoteAddr().(*net.TCPAddr); ok {
			rStr := ipScope(ra.IP)
			if v4 := ra.IP.To4(); v4 != nil && (v4[0] == 10 || v4[0] == 127) {
				rStr = v4.String()
			}
			lStr := "unknown"
			if la, ok := c.LocalAddr().(*net.TCPAddr); ok {
				lStr = ipScope(la.IP)
				if v4 := la.IP.To4(); v4 != nil && (v4[0] == 10 || v4[0] == 127) {
					lStr = v4.String()
				}
			}
			info = fmt.Sprintf("%s->%s", rStr, lStr)
		}
		echoPeerInfo.Store(info)
		c.SetDeadline(time.Now().Add(2 * time.Second))
		c.Write([]byte("ECHO_OK"))
	}()

	fmt.Printf("IUA_WG_PROBE_READY udp=%d tcp=%d echo=%d pub=%s\n", run.peer.port(), run.port, echoPort, pub)
	gate := filepath.Join(C.GoString(tempDir), fmt.Sprintf("iua-%d-%d.ready", run.peer.port(), run.port))
	defer os.Remove(gate)
	deadline := time.Now().Add(35 * time.Second)
	for {
		if time.Now().After(deadline) {
			fmt.Printf("IUA_WG_PROBE_RESULT status=noRouteConfirmation directOK=%d\n", directOK)
			return -3
		}
		if data, err := os.ReadFile(gate); err == nil && string(data) == pub {
			break
		}
		time.Sleep(150 * time.Millisecond)
	}

	// Step A: outbound TCP through local WireGuard peer -> establishes live WireGuard session
	outStatus := run.probe(func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp4", dst.String())
	})

	// Step B: inbound TCP from gVisor (10.7.0.1) -> peer (10.7.0.10:<echoPort>)
	inEcho, _ := probeInboundEcho(run.peer.stack, echoPort)

	// Step C: inbound TCP from gVisor (10.7.0.1) -> peer (10.7.0.10:62078 lockdownd)
	inLockdown := "skipped"
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	ldDst := netip.AddrPortFrom(netip.MustParseAddr(clientIP), 62078)
	if ldc, err := run.peer.stack.DialContextTCPAddrPort(ctx, ldDst); err != nil {
		inLockdown = classifyDialErr(err)
	} else {
		inLockdown = probeLockdownConn(ldc)
	}

	// Step D: inbound TCP from gVisor (10.7.0.1) -> peer (10.7.0.10:49152 remotepairingd)
	inRP := "skipped"
	rpCtx, rpCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer rpCancel()
	rpDst := netip.AddrPortFrom(netip.MustParseAddr(clientIP), 49152)
	if rpc, err := run.peer.stack.DialContextTCPAddrPort(rpCtx, rpDst); err != nil {
		inRP = classifyDialErr(err)
	} else {
		inRP = probeRemotePairingConn(rpc)
	}

	// Control: direct 127.0.0.1:49152 from iOS app
	directRP := "skipped"
	drpCtx, drpCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer drpCancel()
	if drpc, err := new(net.Dialer).DialContext(drpCtx, "tcp4", "127.0.0.1:49152"); err != nil {
		directRP = classifyDialErr(err)
	} else {
		directRP = probeRemotePairingConn(drpc)
	}

	fmt.Printf(
		"IUA_WG_PROBE_RESULT directOK=%d directRP=%s outbound=%s inboundEcho=%s echoPair=%s inboundLockdown=%s inboundRP=%s rx=%d tx=%d\n",
		directOK, directRP, outStatus, inEcho, echoPeerInfo.Load().(string), inLockdown, inRP,
		run.peer.bind.rx.Load(), run.peer.bind.tx.Load(),
	)
	if strings.HasPrefix(inRP, "rpHandshakeOK") || inLockdown == "lockdownOK" || directOK > 0 {
		return 1
	}
	return 0
}

func main() {}
