package engine

import (
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

var t0 = time.Date(2026, 9, 30, 7, 53, 0, 0, time.UTC)

func at(seconds int) time.Time { return t0.Add(time.Duration(seconds) * time.Second) }

func unansweredConns(prefix string, n int, start time.Time) []connSample {
	out := make([]connSample, n)
	for i := range out {
		id := fmt.Sprintf("%s%d", prefix, i)
		out[i] = connSample{id: id, dest: id + ".example", up: 1200, start: start}
	}
	return out
}

func TestSilentProxyIsReportedAfterTheWindow(t *testing.T) {
	d := newStallDetector(t0)
	conns := unansweredConns("c", 6, t0)
	for s := 1; s < int(silenceWindow/time.Second); s++ {
		if stalled, _ := d.observe(at(s), conns); stalled {
			t.Fatalf("reported a stall after %ds, before the %s window", s, silenceWindow)
		}
	}
	stalled, unanswered := d.observe(at(int(silenceWindow/time.Second)), conns)
	if !stalled || unanswered != 6 {
		t.Fatalf("stalled=%v unanswered=%d, want a stall over 6 destinations", stalled, unanswered)
	}
}

func TestConnectionsClosedWithoutAnAnswerCount(t *testing.T) {
	d := newStallDetector(t0)
	var stalled bool
	for s := 1; s <= 16; s++ {
		batch := unansweredConns(fmt.Sprintf("s%d-", s), 1, at(s))
		stalled, _ = d.observe(at(s), batch)
	}
	if !stalled {
		t.Fatal("short-lived connections that never got a byte back must count as unanswered")
	}
}

func TestAnAnswerBetweenSamplesIsNotAMiss(t *testing.T) {
	d := newStallDetector(t0)
	var stalled bool
	for s := 1; s <= 30; s++ {
		lookup := unansweredConns(fmt.Sprintf("dns%d-", s), 1, at(s))
		lookup[0].final = func() int64 { return 60 }
		stalled, _ = d.observe(at(s), lookup)
		if stalled {
			break
		}
	}
	if stalled {
		t.Fatal("a lookup sampled before its answer and closed after it is answered, " +
			"not unanswered; through the proxy that is all an only-selected tunnel carries")
	}
}

func TestAnyAnswerKeepsTheTunnelHealthy(t *testing.T) {
	d := newStallDetector(t0)
	dead := unansweredConns("c", 10, t0)
	for s := 1; s <= 60; s++ {
		alive := connSample{id: "stream", up: 500, down: int64(100 * s), start: t0}
		if stalled, _ := d.observe(at(s), append(dead, alive)); stalled {
			t.Fatalf("reported a stall at %ds while a connection kept receiving", s)
		}
	}
}

func TestIdleTunnelIsNotAStall(t *testing.T) {
	d := newStallDetector(t0)
	idle := []connSample{{id: "push", up: 300, down: 900, start: t0}}
	for s := 1; s <= 120; s++ {
		if stalled, _ := d.observe(at(s), idle); stalled {
			t.Fatalf("an idle tunnel was reported as stalled at %ds", s)
		}
	}
}

func TestFewUnansweredConnectionsAreNotAStall(t *testing.T) {
	d := newStallDetector(t0)
	conns := unansweredConns("c", minUnanswered-1, t0)
	for s := 1; s <= 60; s++ {
		if stalled, _ := d.observe(at(s), conns); stalled {
			t.Fatalf("%d unanswered connections were enough for a stall", minUnanswered-1)
		}
	}
}

func TestOneDeadDestinationOnAnIdleDeviceIsNotAStall(t *testing.T) {
	d := newStallDetector(t0)
	for s := 1; s <= 120; s++ {
		retry := connSample{id: fmt.Sprintf("retry%d", s), dest: "telemetry.example", up: 400, start: at(s)}
		if stalled, _ := d.observe(at(s), []connSample{retry}); stalled {
			t.Fatalf("one app retrying one dead host reloaded the engine at %ds", s)
		}
	}
}

func TestConnectionThatSentNothingIsNotUnanswered(t *testing.T) {
	d := newStallDetector(t0)
	conns := make([]connSample, 10)
	for i := range conns {
		conns[i] = connSample{id: fmt.Sprintf("c%d", i), start: t0}
	}
	for s := 1; s <= 60; s++ {
		if stalled, _ := d.observe(at(s), conns); stalled {
			t.Fatal("a connection that sent nothing is not waiting for an answer")
		}
	}
}

func TestRecoverWithoutARunningEngineRefuses(t *testing.T) {
	if err := Recover("test"); !errors.Is(err, errNotRunning) {
		t.Fatalf("Recover before Start: got %v, want errNotRunning", err)
	}
}

type namedAdapter struct {
	*outbound.Direct
	name string
}

func (a namedAdapter) Name() string { return a.name }

func trackConn(t *testing.T, chain ...string) {
	t.Helper()
	local, remote := net.Pipe()
	t.Cleanup(func() { _ = remote.Close() })
	conn := outbound.NewConn(local, namedAdapter{outbound.NewDirect(), chain[0]})
	for _, hop := range chain[1:] {
		conn.AppendToChains(namedAdapter{outbound.NewDirect(), hop})
	}
	tracker := statistic.NewTCPTracker(conn, statistic.DefaultManager, &C.Metadata{}, nil, 1200, 0, false)
	t.Cleanup(func() { _ = tracker.Close() })
}

func TestOnlyConnectionsThroughTheProxyAreWatched(t *testing.T) {
	trackConn(t, "proxy", watchedGroup)
	trackConn(t, "DIRECT")
	samples := watchedSamples()
	if len(samples) != 1 {
		t.Fatalf("watched %d connection(s), want only the one through %s", len(samples), watchedGroup)
	}
	if samples[0].up != 1200 || samples[0].down != 0 {
		t.Fatalf("sample = %+v, want the tracker's own counters", samples[0])
	}
}

func TestSubscriptionRuleGroupsAreWatchedAndCountedToo(t *testing.T) {
	trackConn(t, "p0", "g1")
	trackConn(t, "DIRECT", "g2")
	trackConn(t, "REJECT")
	if samples := watchedSamples(); len(samples) != 1 {
		t.Fatalf("watched %d connection(s), want the one that leaves through a server", len(samples))
	}
	if up, _ := ProxyBytes(watchedGroup); up != 1200 {
		t.Fatalf("counted %d byte(s) up, want the proxied connection's 1200", up)
	}
	if closed := closeTrackedConnections(watchedGroup); closed != 1 {
		t.Fatalf("a recovery closed %d connection(s), want only the proxied one", closed)
	}
}

func TestASwitchOfServersLeavesDirectConnectionsAlone(t *testing.T) {
	trackConn(t, "proxy", watchedGroup)
	trackConn(t, "p0", "g1")
	trackConn(t, "DIRECT", "g2")
	trackConn(t, "DIRECT")
	trackConn(t, "REJECT")
	if closed := closeTrackedConnections(anyServer); closed != 3 {
		t.Fatalf("closed %d connection(s), want the three a server or a group carries", closed)
	}
}

func TestOnlyAChangeOutsideTheServersCountsAsARoutingChange(t *testing.T) {
	config := func(server, rule string) string {
		return "mode: rule\n" +
			"dns:\n  enable: true\n" +
			"proxies:\n  - name: proxy\n    type: vless\n    server: " + server + "\n" +
			"proxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n      - proxy\n" +
			"rules:\n  - " + rule + "\n  - MATCH,PROXY\n"
	}
	before := config("1.1.1.1", "DOMAIN-SUFFIX,corp.example,DIRECT")
	if routingOf(before) != routingOf(config("2.2.2.2", "DOMAIN-SUFFIX,corp.example,DIRECT")) {
		t.Fatal("another server read as a routing change")
	}
	if routingOf(before) == routingOf(config("1.1.1.1", "DOMAIN-SUFFIX,corp.example,PROXY")) {
		t.Fatal("another rule read as the same routing")
	}
	if strings.Contains(routingOf(before), "1.1.1.1") || !strings.Contains(routingOf(before), "MATCH,PROXY") {
		t.Fatalf("routing = %q, want the config without its servers", routingOf(before))
	}
}

func TestARecoveryLeavesDirectConnectionsAlone(t *testing.T) {
	trackConn(t, "proxy", watchedGroup)
	trackConn(t, "DIRECT")
	if closed := closeTrackedConnections(watchedGroup); closed != 1 {
		t.Fatalf("closed %d connection(s), want only the one through %s", closed, watchedGroup)
	}
	var left []string
	statistic.DefaultManager.Range(func(c statistic.Tracker) bool {
		left = append(left, c.Info().Chain...)
		return true
	})
	if len(left) != 1 || left[0] != "DIRECT" {
		t.Fatalf("still open: %v, want the DIRECT connection", left)
	}
}

func TestOnlyASilenceThatOutlivesAReloadIsReported(t *testing.T) {
	serverSilent.Store(false)
	t.Cleanup(func() { serverSilent.Store(false) })
	e := &silenceEpisode{}

	if e.stalled() || ServerSilent() {
		t.Fatal("the first silence is the watchdog's to heal, not the person's")
	}
	e.afterReload()
	if !e.stalled() || !ServerSilent() {
		t.Fatal("silent again after the reload must be reported")
	}
	if e.stalled() {
		t.Fatal("one report per episode, not one per stall")
	}
	if !e.answered() || ServerSilent() {
		t.Fatal("any answer ends the episode and clears the report")
	}
	if e.stalled() {
		t.Fatal("after an answer, a new silence starts over with a reload first")
	}
}

func TestStoppingTheEngineClearsTheReport(t *testing.T) {
	serverSilent.Store(true)
	stopWatchdog()
	if ServerSilent() {
		t.Fatal("a stopped tunnel has no silent server to report")
	}
}

func TestAStallIsOnlyBelievedAfterAProbeFailsToo(t *testing.T) {
	asked := 0
	answers := func(name, url string, timeoutMs int) (int, error) {
		asked++
		if name != watchedGroup || url != "https://probe.example/204" || timeoutMs != 5000 {
			t.Fatalf("probed %s %s %d", name, url, timeoutMs)
		}
		return 143, nil
	}
	silent := func(string, string, int) (int, error) {
		return 0, errors.New(`Head "https://probe.example/204": context deadline exceeded`)
	}
	p := probe{URL: "https://probe.example/204", TimeoutMs: 5000}

	if confirmed, detail := stallConfirmed(p, answers); confirmed || !strings.Contains(detail, "143 ms") {
		t.Fatalf("confirmed=%v detail=%q: a probe that answers must call the reload off", confirmed, detail)
	}
	confirmed, detail := stallConfirmed(p, silent)
	if !confirmed {
		t.Fatal("a probe that fails too confirms the stall")
	}
	if strings.Contains(detail, "probe.example") {
		t.Fatalf("the probe address must stay out of the log: %q", detail)
	}
	if confirmed, _ := stallConfirmed(probe{}, answers); !confirmed || asked != 1 {
		t.Fatalf("confirmed=%v asked=%d: with the check switched off nothing is sent and the silence decides", confirmed, asked)
	}
}

func TestTheProbeRidesTheConfigOnItsOwnLine(t *testing.T) {
	const line = `anoya-probe: {url: "https://probe.example/204", timeout-ms: 7000}`
	want := probe{URL: "https://probe.example/204", TimeoutMs: 7000}
	for _, cfg := range []string{
		line + "\nlog-level: silent\n",
		"log-level: silent\n" + line + "\nipv6: true\n",
		"log-level: silent\n" + line,
	} {
		if got := probeIn(cfg); got != want {
			t.Fatalf("probeIn = %+v, want %+v in %q", got, want, cfg)
		}
	}
	for _, cfg := range []string{
		"log-level: silent\n",
		"rules:\n  - anoya-probe: {url: x}\n",
		"anoya-probe: [not, a, mapping]\n",
	} {
		if got := probeIn(cfg); got != (probe{}) {
			t.Fatalf("probeIn = %+v, want none in %q", got, cfg)
		}
	}

	configureEngineGlobals()
	const cfg = "log-level: silent\n" + line + "\n" +
		"geox-url:\n  geoip: ''\n  geosite: ''\n  mmdb: ''\n  asn: ''\n" +
		"tun:\n  enable: true\n  stack: gvisor\n"
	if _, err := executor.ParseWithBytes([]byte(cfg)); err != nil {
		t.Fatalf("the engine must ignore the probe line: %v", err)
	}
}
