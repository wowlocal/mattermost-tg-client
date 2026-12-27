package main

import (
	"testing"
	"time"
)

// Claim a page action after the device has reported a successful navigation.
// Advance the plugin clock only between requests. No network sleep in these tests.
func claimBeforeDisconnect(t *testing.T, beforeClaim func(*Plugin, *time.Time)) (*Plugin, *fakeService, *time.Time) {
	t.Helper()
	_, p, svc := cloudSetup(t)
	now := time.Now()
	p.now = func() time.Time { return now }
	p.OnWebSocketConnect("phone", personID)
	cloudCmd(p, cid(1), "navigate", "t1", nav("example.com"), 5000)
	if a := ack(p, cid(1), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	if code := result(p, cid(1), deviceA, `{"ok":true}`); code >= 300 {
		t.Fatalf("navigation result: %d", code)
	}
	p.cloud.wg.Wait()
	now = now.Add(time.Second)
	if beforeClaim != nil {
		beforeClaim(p, &now)
	}
	cloudCmd(p, cid(2), "click", "t1", map[string]any{"index": 1}, 30000)
	if a := ack(p, cid(2), deviceA); a.code != 200 {
		t.Fatal(a.raw)
	}
	p.cloud.wg.Wait()
	return p, svc, &now
}

func checkSiteStillOnPhone(t *testing.T, p *Plugin, svc *fakeService) {
	t.Helper()
	p.cloud.wg.Wait()
	if rt := routeOf(t, p, "example.com"); rt.State != routePhone || svc.count("/v1/committed") != 0 {
		t.Fatalf("unexpected cloud takeover: %+v", rt)
	}
}

func TestCloudLostClaimAcceptsPhoneResult(t *testing.T) {
	p, svc, now := claimBeforeDisconnect(t, nil)
	p.OnWebSocketDisconnect("phone", personID)
	*now = now.Add(cloudGoneGrace + time.Second)
	// HTTP can still deliver a result while the event socket is reconnecting.
	if code := result(p, cid(2), deviceA, `{"ok":true,"outcome":"clicked once"}`); code >= 300 {
		t.Errorf("the device's actual result was rejected: %d", code)
	}
	checkSiteStillOnPhone(t, p, svc)
}

func TestCloudLostClaimOnlyOneMoveToReturnToClaimant(t *testing.T) {
	p, svc, now := claimBeforeDisconnect(t, nil)
	p.OnWebSocketConnect("phone", personID) // repeated hook for the same connection
	p.OnWebSocketDisconnect("phone", personID)
	*now = now.Add(cloudGoneGrace)
	for range 3 {
		rec, err := p.settle(cid(2))
		if err != nil || rec == nil || rec.State != stateDone {
			t.Fatalf("claim did not settle: %+v %v", rec, err)
		}
	}
	p.cloud.wg.Wait()
	if rt := routeOf(t, p, "example.com"); rt.State != routeCommitted || rt.PhoneDevice != deviceA || svc.count("/v1/committed") != 1 {
		t.Fatalf("expected one move and a return to the claiming phone: %+v", rt)
	}
	if svc.count("/v1/commands") != 0 {
		t.Fatal("the already attempted click was replayed")
	}
}

func TestCloudLostClaimDoesNotPreemptCancel(t *testing.T) {
	p, svc, now := claimBeforeDisconnect(t, nil)
	p.OnWebSocketDisconnect("phone", personID)
	*now = now.Add(cloudGoneGrace + time.Second)
	outcome, rec := p.cancelCommand(cid(2), botID)
	if rec == nil || !rec.CancelRequested {
		t.Errorf("bot cancellation lost: %s", outcome)
	}
	checkSiteStillOnPhone(t, p, svc)
}

func TestCloudLostClaimNeedsCurrentDisconnect(t *testing.T) {
	for _, tc := range []struct {
		name   string
		before func(*Plugin, *time.Time)
		after  func(*Plugin, *time.Time)
	}{
		{"older than claim", func(p *Plugin, now *time.Time) {
			p.OnWebSocketDisconnect("phone", personID)
			*now = now.Add(time.Second)
		}, nil},
		{"duplicate disconnect", nil, func(p *Plugin, _ *time.Time) {
			p.OnWebSocketConnect("second", personID)
			p.OnWebSocketDisconnect("phone", personID)
			p.OnWebSocketDisconnect("phone", personID)
		}},
		{"untracked socket", nil, func(p *Plugin, _ *time.Time) {
			p.OnWebSocketDisconnect("untracked", personID)
		}},
		{"progress after disconnect", nil, func(p *Plugin, now *time.Time) {
			p.OnWebSocketDisconnect("phone", personID)
			*now = now.Add(time.Second)
			_, _, _ = p.updateCommand(cid(2), func(r *commandRecord) bool {
				r.Progress, r.ProgressAt = "running", now.UnixMilli()
				return true
			})
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, svc, now := claimBeforeDisconnect(t, tc.before)
			if tc.after != nil {
				tc.after(p, now)
			}
			*now = now.Add(cloudGoneGrace + time.Second)
			rec, err := p.settle(cid(2))
			if err != nil || rec == nil || rec.State != stateClaimed {
				t.Errorf("unexpected claim settlement: %+v %v", rec, err)
			}
			checkSiteStillOnPhone(t, p, svc)
		})
	}
}

func TestCloudLostClaimHonoursRouteAndDeadline(t *testing.T) {
	for _, reason := range []string{"refused", "full", "fallback", "expired", "hand-over"} {
		t.Run(reason, func(t *testing.T) {
			p, svc, now := claimBeforeDisconnect(t, nil)
			p.OnWebSocketDisconnect("phone", personID)
			_, _, _, err := p.updateRoute(personID, "example.com", func(rt *cloudRoute) bool {
				switch reason {
				case "refused":
					rt.RefusedAt = now.UnixMilli()
				case "full":
					rt.FullAt = now.UnixMilli()
				case "hand-over":
					rt.PendingTakeback = true
					rt.Tasks = []routeTask{{Bot: botID, Task: "t1", Handover: &routeHandover{}}}
				}
				return true
			})
			if err != nil {
				t.Fatal(err)
			}
			if reason == "fallback" {
				_, _, _ = p.updateCommand(cid(2), func(r *commandRecord) bool {
					r.Fallback = true
					return true
				})
			}
			want := stateClaimed
			if reason == "expired" {
				*now = now.Add(31 * time.Second)
				want = stateExpired
			} else {
				*now = now.Add(cloudGoneGrace + time.Second)
			}
			rec, err := p.settle(cid(2))
			if err != nil || rec == nil || rec.State != want {
				t.Errorf("wanted %s, got %+v %v", want, rec, err)
			}
			checkSiteStillOnPhone(t, p, svc)
		})
	}
}
