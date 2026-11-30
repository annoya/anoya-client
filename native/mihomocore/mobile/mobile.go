package mobile

import (
	"fmt"
	"net/netip"
	"syscall"

	"github.com/metacubex/mihomo/component/dialer"

	"mihomocore/engine"
)

type SocketProtector interface {
	Protect(fd int) bool
}

func SetSocketProtector(p SocketProtector) {
	if p == nil {
		dialer.DefaultSocketHook = nil
		return
	}
	dialer.DefaultSocketHook = func(network, address string, conn syscall.RawConn) error {
		var protectErr error
		err := conn.Control(func(fd uintptr) {
			if !p.Protect(int(fd)) {
				protectErr = fmt.Errorf("protect failed for %s %s", network, address)
			}
		})
		if err != nil {
			return err
		}
		return protectErr
	}
}

func Version() string { return engine.Version() }

func SetHomeDir(path string) { engine.SetHomeDir(path) }

func SetLogLevel(level string) { engine.SetLogLevel(level) }

func SetJournal(path string) { engine.SetJournal(path) }

func SetEngineLog(path string) { engine.SetEngineLog(path) }

func ServerSilent() bool { return engine.ServerSilent() }

func SetWatchdogPaused(paused bool) { engine.SetWatchdogPaused(paused) }

func Start(fd int, configYAML string) error {
	return closeUnclaimed(fd, engine.Start(fd, configYAML))
}

func Reload(fd int, configYAML string) error {
	return closeUnclaimed(fd, engine.Reload(fd, configYAML))
}

// Android keeps the VPN interface up for as long as its fd is open.
func closeUnclaimed(fd int, err error) error {
	if engine.LeftTunFdOpen(fd, err) {
		_ = syscall.Close(fd)
	}
	return err
}

func Stop() { engine.Stop() }

// gomobile cannot return two integers.
func ProxyBytes(name string) string {
	up, down := engine.ProxyBytes(name)
	return fmt.Sprintf("%d:%d", up, down)
}

func URLTest(name, url string, timeoutMs int) (int, error) {
	return engine.URLTest(name, url, timeoutMs)
}

func GroupMember(group string) string { return engine.GroupMember(group) }

type PackageResolver interface {
	OwnerPackage(network, srcIP string, srcPort int, dstIP string, dstPort int) string
}

func SetPackageResolver(r PackageResolver) {
	if r == nil {
		engine.SetPackageLookup(nil)
		return
	}
	engine.SetPackageLookup(func(network string, src, dst netip.AddrPort) string {
		return r.OwnerPackage(network, src.Addr().String(), int(src.Port()), dst.Addr().String(), int(dst.Port()))
	})
}
