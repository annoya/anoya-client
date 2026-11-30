package service

import "testing"

func TestTheProbeLineIsAcceptedAndNothingElseRidesOnIt(t *testing.T) {
	const ok = "log-level: silent\n" +
		`anoya-probe: {url: "https://probe.example/204", timeout-ms: 5000}` + "\n"
	if err := checkConfig(ok); err != nil {
		t.Fatalf("the probe line must be accepted: %v", err)
	}
	const extra = `anoya-probe: {url: "https://probe.example/204", listen: "0.0.0.0:9090"}` + "\n"
	if err := checkConfig(extra); err == nil {
		t.Fatal("an unknown key under the probe line must be refused")
	}
}
