//go:build !windows

package engine

import (
	"net/netip"
	"syscall"
)

const canListSockets = true

func connectedUDPSockets(port uint16, ip netip.Addr) []udpSocket {
	limit := 4096
	var rl syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &rl) == nil {
		limit = int(min(rl.Cur, 65536))
	}
	var out []udpSocket
	for fd := 0; fd < limit; fd++ {
		typ, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, syscall.SO_TYPE)
		if err != nil || typ != syscall.SOCK_DGRAM {
			continue
		}
		peerSa, err := syscall.Getpeername(fd)
		if err != nil {
			continue
		}
		peer, ok := sockaddrAddrPort(peerSa)
		if !ok || peer.Port() != port || (ip.IsValid() && peer.Addr() != ip) {
			continue
		}
		localSa, err := syscall.Getsockname(fd)
		if err != nil {
			continue
		}
		local, _ := sockaddrAddrPort(localSa)
		out = append(out, udpSocket{local: local, peer: peer})
	}
	return out
}

func sockaddrAddrPort(sa syscall.Sockaddr) (netip.AddrPort, bool) {
	switch sa := sa.(type) {
	case *syscall.SockaddrInet4:
		return netip.AddrPortFrom(netip.AddrFrom4(sa.Addr), uint16(sa.Port)), true
	case *syscall.SockaddrInet6:
		return netip.AddrPortFrom(netip.AddrFrom16(sa.Addr).Unmap(), uint16(sa.Port)), true
	}
	return netip.AddrPort{}, false
}
