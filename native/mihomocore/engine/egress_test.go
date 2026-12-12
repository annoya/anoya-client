package engine

import (
	"net"
	"net/netip"
	"runtime"
	"strings"
	"testing"
)

func TestPublicAddressesAreMaskedInTheEgressLine(t *testing.T) {
	for in, want := range map[string]string{
		"203.0.113.10":       "*.*.*.10",
		"2001:db8::1:abcd":   "*:abcd",
		"192.168.1.23":       "192.168.1.23",
		"10.0.0.5":           "10.0.0.5",
		"100.104.64.26":      "100.104.64.26",
		"fe80::1":            "fe80::1",
		"::ffff:203.0.113.7": "*.*.*.7",
	} {
		if got := maskAddr(netip.MustParseAddr(in)); got != want {
			t.Errorf("maskAddr(%s) = %s, want %s", in, got, want)
		}
	}
	if got := maskAddrPort(netip.MustParseAddrPort("[2001:db8::7]:51820")); got != "[*:7]:51820" {
		t.Errorf("IPv6 with a port = %s", got)
	}
}

func TestTheEgressLineSaysWhenTheSocketNoLongerLeavesWhereTheRouteDoes(t *testing.T) {
	s := udpSocket{
		local: netip.MustParseAddrPort("192.168.1.23:54321"),
		peer:  netip.MustParseAddrPort("203.0.113.10:443"),
	}
	cases := map[string]struct {
		sockets []udpSocket
		route   netip.Addr
		want    string
	}{
		"same source": {[]udpSocket{s}, netip.MustParseAddr("192.168.1.23"),
			"wireguard: server *.*.*.10:443, socket from 192.168.1.23:54321, the route still leaves from there"},
		"stale source": {[]udpSocket{s}, netip.MustParseAddr("192.168.1.40"),
			"wireguard: server *.*.*.10:443, socket from 192.168.1.23:54321, but the route now leaves from 192.168.1.40"},
		"no route": {[]udpSocket{s}, netip.Addr{},
			"wireguard: server *.*.*.10:443, socket from 192.168.1.23:54321, no route to the server now"},
		"no socket": {nil, netip.Addr{}, "wireguard: no socket to the server yet"},
	}
	for name, c := range cases {
		if got := describeEgress(c.sockets, c.route); got != c.want {
			t.Errorf("%s:\n got %s\nwant %s", name, got, c.want)
		}
	}
	if got := describeEgress([]udpSocket{s, s}, netip.MustParseAddr("192.168.1.23")); !strings.HasSuffix(got, " (2 sockets)") {
		t.Errorf("two sockets: %s", got)
	}
}

func TestTheConnectedSocketToTheServerIsFound(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("sockets are not listed on Windows")
	}
	server, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	serverAddr := server.LocalAddr().(*net.UDPAddr).AddrPort()
	client, err := net.DialUDP("udp4", nil, net.UDPAddrFromAddrPort(serverAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	found := connectedUDPSockets(serverAddr.Port(), serverAddr.Addr())
	if len(found) != 1 {
		t.Fatalf("found %d sockets, want 1: %v", len(found), found)
	}
	if want := client.LocalAddr().(*net.UDPAddr).AddrPort(); found[0].local != want || found[0].peer != serverAddr {
		t.Errorf("found %v, want local %v peer %v", found[0], want, serverAddr)
	}
	if other := connectedUDPSockets(serverAddr.Port()+1, serverAddr.Addr()); len(other) != 0 {
		t.Errorf("a socket to another port matched: %v", other)
	}
}
