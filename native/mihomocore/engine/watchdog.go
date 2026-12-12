package engine

import (
	"fmt"
	"slices"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

const (
	watchedGroup      = "PROXY"
	sampleInterval    = time.Second
	answerTimeout     = 5 * time.Second
	silenceWindow     = 15 * time.Second
	minUnanswered     = 3
	minRecoverBackoff = time.Minute
	maxRecoverBackoff = 10 * time.Minute
)

type connSample struct {
	id       string
	dest     string
	up, down int64
	start    time.Time
	final    func() int64
}

type miss struct {
	at   time.Time
	dest string
}

type stallDetector struct {
	lastAnswer time.Time
	last       map[string]connSample
	gaveUp     map[string]bool
	misses     []miss
}

func newStallDetector(now time.Time) *stallDetector {
	return &stallDetector{
		lastAnswer: now,
		last:       map[string]connSample{},
		gaveUp:     map[string]bool{},
	}
}

func (d *stallDetector) observe(now time.Time, samples []connSample) (stalled bool, unanswered int) {
	alive := make(map[string]connSample, len(samples))
	for _, s := range samples {
		alive[s.id] = s
		if s.down > d.last[s.id].down {
			d.lastAnswer = now
		}
		if s.up > 0 && s.down == 0 && now.Sub(s.start) >= answerTimeout && !d.gaveUp[s.id] {
			d.gaveUp[s.id] = true
			d.misses = append(d.misses, miss{now, s.dest})
		}
	}
	for id, s := range d.last {
		if _, ok := alive[id]; ok {
			continue
		}
		switch {
		case s.final != nil && s.final() > s.down:
			d.lastAnswer = now
		case s.up > 0 && s.down == 0 && !d.gaveUp[id]:
			d.misses = append(d.misses, miss{now, s.dest})
		}
		delete(d.gaveUp, id)
	}
	d.last = alive

	cutoff := now.Add(-silenceWindow)
	d.misses = slices.DeleteFunc(d.misses, func(m miss) bool { return m.at.Before(cutoff) })

	dests := make(map[string]bool, len(d.misses))
	for _, m := range d.misses {
		dests[m.dest] = true
	}
	unanswered = len(dests)
	stalled = now.Sub(d.lastAnswer) >= silenceWindow && unanswered >= minUnanswered
	return stalled, unanswered
}

func watchedSamples() []connSample {
	var out []connSample
	statistic.DefaultManager.Range(func(t statistic.Tracker) bool {
		info := t.Info()
		if carries(info.Chain, watchedGroup) {
			out = append(out, connSample{
				id:    info.UUID.String(),
				dest:  destination(info.Metadata),
				up:    info.UploadTotal.Load(),
				down:  info.DownloadTotal.Load(),
				start: info.Start,
				final: info.DownloadTotal.Load,
			})
		}
		return true
	})
	return out
}

var localOutbounds = []string{"DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"}

const anyServer = "\x00any server"

// Subscription rules name their own groups, so nothing there passes through watchedGroup.
func carries(chain C.Chain, name string) bool {
	switch name {
	case watchedGroup:
		return len(chain) > 0 && !slices.Contains(localOutbounds, chain.Last())
	case anyServer:
		return len(chain) > 1 || carries(chain, watchedGroup)
	}
	return slices.Contains(chain, name)
}

func destination(m *C.Metadata) string {
	if m == nil {
		return ""
	}
	if m.Host != "" {
		return m.Host
	}
	return m.DstIP.String()
}

var watchdogStop chan struct{}

var watchdogPaused atomic.Bool

func SetWatchdogPaused(paused bool) {
	if watchdogPaused.Swap(paused) == paused {
		return
	}
	if paused {
		log.Infoln("[watchdog] paused: the device is asleep or has no network")
	} else {
		log.Infoln("[watchdog] resumed")
		go reportEgressLater(false)
	}
}

type urlTester func(name, url string, timeoutMs int) (int, error)

func stallConfirmed(p probe, test urlTester) (confirmed bool, detail string) {
	if p.URL == "" {
		return true, ""
	}
	delay, err := test(watchedGroup, p.URL, p.TimeoutMs)
	if err != nil {
		return true, "a probe failed too: " + briefError(err)
	}
	return false, fmt.Sprintf("a probe answered in %d ms", delay)
}

var serverSilent atomic.Bool

func ServerSilent() bool { return serverSilent.Load() }

type silenceEpisode struct {
	reloaded bool
}

func (e *silenceEpisode) answered() bool {
	e.reloaded = false
	return serverSilent.Swap(false)
}

func (e *silenceEpisode) stalled() bool {
	if !e.reloaded {
		return false
	}
	return !serverSilent.Swap(true)
}

func (e *silenceEpisode) afterReload() { e.reloaded = true }

func startWatchdog() {
	stopWatchdog()
	stop := make(chan struct{})
	watchdogStop = stop
	go runWatchdog(stop)
}

func stopWatchdog() {
	if watchdogStop != nil {
		close(watchdogStop)
		watchdogStop = nil
	}
	serverSilent.Store(false)
}

func runWatchdog(stop <-chan struct{}) {
	ticker := time.NewTicker(sampleInterval)
	defer ticker.Stop()
	detector := newStallDetector(time.Now())
	lastRotate := time.Now()
	memory := &memoryGuard{}
	episode := &silenceEpisode{}
	backoff := minRecoverBackoff
	var notBefore time.Time
	wasPaused := false
	for {
		select {
		case <-stop:
			return
		case now := <-ticker.C:
			if now.Sub(lastRotate) >= logRotateInterval {
				rotateEngineLog()
				lastRotate = now
			}
			memory.check(now)
			if watchdogPaused.Load() {
				wasPaused = true
				continue
			}
			if wasPaused {
				wasPaused = false
				detector = newStallDetector(now)
			}
			answeredBefore := detector.lastAnswer
			stalled, unanswered := detector.observe(now, watchedSamples())
			if detector.lastAnswer.After(answeredBefore) {
				backoff = minRecoverBackoff
				if episode.answered() {
					journal("watchdog: the server answers again")
				}
			}
			if !stalled || now.Before(notBefore) {
				continue
			}
			silence := now.Sub(detector.lastAnswer).Round(time.Second)
			reportEgress(true)
			confirmed, detail := stallConfirmed(runningProbe(), URLTest)
			select {
			case <-stop:
				return
			default:
			}
			if !confirmed {
				log.Infoln("[watchdog] nothing came back through %s for %s, %d destination(s) unanswered, but %s; the engine is left alone",
					watchedGroup, silence, unanswered, detail)
				journal("watchdog: nothing came back through %s for %s, but %s; the engine is left alone",
					watchedGroup, silence, detail)
				if episode.answered() {
					journal("watchdog: the server answers again")
				}
				notBefore = now.Add(backoff)
				backoff = min(backoff*2, maxRecoverBackoff)
				detector = newStallDetector(time.Now())
				continue
			}
			if detail != "" {
				detail = "; " + detail
			}
			log.Warnln("[watchdog] nothing came back through %s for %s, %d destination(s) unanswered%s",
				watchedGroup, silence, unanswered, detail)
			journal("watchdog: nothing came back through %s for %s, %d destination(s) unanswered%s; reloading the engine",
				watchedGroup, silence, unanswered, detail)
			if episode.stalled() {
				journal("watchdog: still silent after a reload; the person is told")
			}
			select {
			case <-stop:
				return
			default:
			}
			if err := Recover("watchdog"); err != nil {
				log.Warnln("[watchdog] reload failed: %v", err)
				journal("watchdog: reload failed: %s", briefError(err))
			}
			episode.afterReload()
			notBefore = now.Add(backoff)
			backoff = min(backoff*2, maxRecoverBackoff)
			detector = newStallDetector(time.Now())
		}
	}
}
