package engine

import "net/netip"

const canListSockets = false

func connectedUDPSockets(uint16, netip.Addr) []udpSocket { return nil }
