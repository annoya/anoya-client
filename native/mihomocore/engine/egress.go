package engine

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

const egressSettle = 5 * time.Second

type udpSocket struct {
	local, peer netip.AddrPort
}

var lastEgress struct {
	sync.Mutex
	line string
}

func reportEgressLater(always bool) {
	time.Sleep(egressSettle)
	if !always && watchdogPaused.Load() {
		return
	}
	reportEgress(always)
}

func reportEgress(always bool) {
	line := wireguardEgress()
	if line == "" {
		return
	}
	lastEgress.Lock()
	changed := line != lastEgress.line
	lastEgress.line = line
	lastEgress.Unlock()
	if always || changed {
		journal("%s", line)
	}
}

func wireguardEgress() string {
	if !canListSockets {
		return ""
	}
	proxy, ok := tunnel.Proxies()["proxy"]
	if !ok || proxy.Type() != C.WireGuard {
		return ""
	}
	host, portText, err := net.SplitHostPort(proxy.Addr())
	if err != nil {
		return ""
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil {
		return ""
	}
	ip, _ := netip.ParseAddr(host)
	sockets := connectedUDPSockets(uint16(port), ip.Unmap())
	var route netip.Addr
	if len(sockets) > 0 {
		route = routeSource(sockets[0].peer)
	}
	return describeEgress(sockets, route)
}

func routeSource(peer netip.AddrPort) netip.Addr {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	conn, err := dialer.DialContext(ctx, "udp", peer.String())
	if err != nil {
		return netip.Addr{}
	}
	defer conn.Close()
	if a, ok := conn.LocalAddr().(*net.UDPAddr); ok {
		return a.AddrPort().Addr().Unmap()
	}
	return netip.Addr{}
}

func describeEgress(sockets []udpSocket, route netip.Addr) string {
	if len(sockets) == 0 {
		return "wireguard: no socket to the server yet"
	}
	s := sockets[0]
	line := fmt.Sprintf("wireguard: server %s, socket from %s", maskAddrPort(s.peer), maskAddrPort(s.local))
	switch {
	case !route.IsValid():
		line += ", no route to the server now"
	case route == s.local.Addr():
		line += ", the route still leaves from there"
	default:
		line += ", but the route now leaves from " + maskAddr(route)
	}
	if len(sockets) > 1 {
		line += fmt.Sprintf(" (%d sockets)", len(sockets))
	}
	return line
}

var sharedAddressSpace = netip.MustParsePrefix("100.64.0.0/10")

func maskAddr(a netip.Addr) string {
	a = a.Unmap()
	if !a.IsValid() {
		return "?"
	}
	if a.IsPrivate() || a.IsLoopback() || a.IsLinkLocalUnicast() || a.IsUnspecified() || sharedAddressSpace.Contains(a) {
		return a.String()
	}
	if a.Is4() {
		return fmt.Sprintf("*.*.*.%d", a.As4()[3])
	}
	b := a.As16()
	return fmt.Sprintf("*:%x", uint16(b[14])<<8|uint16(b[15]))
}

func maskAddrPort(ap netip.AddrPort) string {
	a := ap.Addr().Unmap()
	if a.Is6() {
		return fmt.Sprintf("[%s]:%d", maskAddr(a), ap.Port())
	}
	return fmt.Sprintf("%s:%d", maskAddr(a), ap.Port())
}
