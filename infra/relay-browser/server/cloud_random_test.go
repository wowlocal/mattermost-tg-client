package main

import (
	"math/rand"
	"os"
	"strconv"
	"sync"
	"testing"
	"time"
)

// Never claimed twice, never lost (finding 20): four workers drive create / ack / result / commit (with interrupted
// and released commands) / unfence / takeover / the service running forwarded commands / give-back (some failed) /
// bring back / cancel / Stop / service failures in random orders against a fake service. At the end every site is
// given back and every open command finished; then every command must have ended exactly once (one resolved
// event), no command may have been claimed by two holders (except one a phone released before running it), and no
// command may have two accepted results. RELAY_CLOUD_SEED=<n> replays a run.
func TestCloudRandomized(t *testing.T) {
	seed := time.Now().UnixNano()
	if s := os.Getenv("RELAY_CLOUD_SEED"); s != "" {
		seed, _ = strconv.ParseInt(s, 10, 64)
	}
	t.Logf("seed %d", seed)
	api, p, svc := cloudSetup(t)
	p.ackWait = 1500 * time.Millisecond
	p.cloud.retryBase = 5 * time.Millisecond
	taskSite := map[string]string{"t1": "alpha.example", "t2": "beta.example", "t3": "alpha.example"}
	siteTasks := map[string][]string{"alpha.example": {"t1", "t3"}, "beta.example": {"t2"}}
	tasks := []string{"t1", "t2", "t3"}
	sites := []string{"alpha.example", "beta.example"}

	var mu sync.Mutex
	var ids []string
	navigated := map[string]bool{}
	claims := map[string]map[string]bool{}
	answers := map[string]map[string]bool{}
	released := map[string]bool{}
	var cloudClaimed []string
	next := 0
	note := func(m map[string]map[string]bool, id, holder string) {
		mu.Lock()
		defer mu.Unlock()
		if m[id] == nil {
			m[id] = map[string]bool{}
		}
		m[id][holder] = true
	}
	pick := func(r *rand.Rand) string {
		mu.Lock()
		defer mu.Unlock()
		if len(ids) == 0 {
			return ""
		}
		return ids[r.Intn(len(ids))]
	}
	phoneDevices := []string{deviceA, deviceB}

	type op struct {
		weight int
		run    func(r *rand.Rand)
	}
	ops := []op{
		{8, func(r *rand.Rand) { // create
			task := tasks[r.Intn(len(tasks))]
			mu.Lock()
			n := next
			next++
			first := !navigated[task]
			navigated[task] = true
			mu.Unlock()
			action, args := "snapshot", map[string]any(nil)
			switch {
			case first || r.Intn(6) == 0:
				action, args = "navigate", nav(taskSite[task])
			case r.Intn(2) == 0:
				action, args = "click", map[string]any{"index": r.Intn(9)}
			}
			v := cloudCmd(p, cid(n), action, task, args, 60000)
			if v.code == 200 || v.code == 202 {
				mu.Lock()
				ids = append(ids, cid(n))
				mu.Unlock()
			} else {
				t.Errorf("create %s: %d %s", action, v.code, v.raw)
			}
		}},
		{6, func(r *rand.Rand) { // a phone acks
			if id := pick(r); id != "" {
				device := phoneDevices[r.Intn(2)]
				if a := ack(p, id, device); a.code == 200 {
					note(claims, id, device)
					// Only a command published to the devices may be claimed by one (a release clears the claim).
					if rec, _, _ := p.readCommand(id); rec != nil && rec.Device == device && rec.Target != "" {
						t.Errorf("%s: claimed by %s while routed to %s", id, device, rec.Target)
					}
				}
			}
		}},
		{5, func(r *rand.Rand) { // a phone answers what it claimed
			if id := pick(r); id != "" {
				if rec, _, _ := p.readCommand(id); rec != nil && rec.State == stateClaimed && (rec.Device == deviceA || rec.Device == deviceB) {
					if result(p, id, rec.Device, `{"ok":true,"by":"`+rec.Device+`"}`) == 204 {
						note(answers, id, rec.Device)
					}
				}
			}
		}},
		{3, func(r *rand.Rand) { // device A hides
			site := sites[r.Intn(len(sites))]
			var interrupted []map[string]any
			var rel []string
			mu.Lock()
			candidates := append([]string(nil), ids...)
			mu.Unlock()
			for _, id := range candidates {
				if rec, _, _ := p.readCommand(id); rec != nil && rec.State == stateClaimed && rec.Device == deviceA && r.Intn(2) == 0 {
					if r.Intn(2) == 0 {
						interrupted = append(interrupted, map[string]any{"id": id, "phase": "executing"})
					} else {
						rel = append(rel, id)
						mu.Lock()
						released[id] = true
						mu.Unlock()
					}
				}
			}
			if v := commit(p, deviceA, site, siteTasks[site], interrupted, rel); v.code != 200 {
				t.Errorf("commit: %d %s", v.code, v.raw)
			}
		}},
		{2, func(r *rand.Rand) { // device A is back before a takeover
			site := sites[r.Intn(len(sites))]
			decode(do(p, personID, "POST", "/v2/cloud/unfence", `{"device_id":"`+deviceA+`","sites":["`+site+`"]}`))
		}},
		{4, func(r *rand.Rand) { // the service takes a site over, one step
			site := sites[r.Intn(len(sites))]
			rt, _, _ := p.readRoute(personID, site)
			switch rt.State {
			case routeCommitted:
				svcRoute(p, site, rt.Epoch, routeMoving, "cloud:standard", tierStandard, "")
			case routeMoving:
				svcRoute(p, site, rt.Epoch, routeCloud, "cloud:standard", tierStandard, "")
			}
		}},
		{6, func(r *rand.Rand) { // the service acks a forwarded command (and often answers it)
			c, ok := svc.take(r.Intn)
			if !ok {
				return
			}
			if a := svcAck(p, c.id, "cloud:standard", c.epoch); a.code == 200 {
				note(claims, c.id, "cloud")
				if rec, _, _ := p.readCommand(c.id); rec != nil && rec.Device == "cloud:standard" && (rec.Target != rec.Device || rec.RouteEpoch != c.epoch) {
					t.Errorf("%s: claimed by the cloud at %d while routed to %q at %d", c.id, c.epoch, rec.Target, rec.RouteEpoch)
				}
				if r.Intn(3) > 0 {
					if svcResult(p, c.id, `{"ok":true,"by":"cloud"}`).code == 204 {
						note(answers, c.id, "cloud")
					}
				} else {
					mu.Lock()
					cloudClaimed = append(cloudClaimed, c.id)
					mu.Unlock()
				}
			}
		}},
		{2, func(r *rand.Rand) { // the service answers a command it claimed earlier
			mu.Lock()
			if len(cloudClaimed) == 0 {
				mu.Unlock()
				return
			}
			i := r.Intn(len(cloudClaimed))
			id := cloudClaimed[i]
			cloudClaimed = append(cloudClaimed[:i], cloudClaimed[i+1:]...)
			mu.Unlock()
			if svcResult(p, id, `{"ok":true,"by":"cloud"}`).code == 204 {
				note(answers, id, "cloud")
			}
		}},
		{2, func(r *rand.Rand) { // the service gives a site back (or restarts)
			site := sites[r.Intn(len(sites))]
			rt, _, _ := p.readRoute(personID, site)
			if rt.State == routePhone {
				return
			}
			failed := ""
			if r.Intn(4) == 0 {
				failed = "cloud_restarted"
			}
			svcRoute(p, site, rt.Epoch, routePhone, deviceA, tierStandard, failed)
		}},
		{1, func(r *rand.Rand) { // Bring back
			site := sites[r.Intn(len(sites))]
			decode(do(p, personID, "POST", "/v2/cloud/bringback", `{"device_id":"`+deviceA+`","site":"`+site+`"}`))
		}},
		{3, func(r *rand.Rand) { // the bot cancels
			if id := pick(r); id != "" {
				decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", ""))
			}
		}},
		{1, func(r *rand.Rand) { // Stop
			decode(do(p, personID, "POST", "/v2/cloud/stop", `{"bot":"`+botID+`","task":"`+tasks[r.Intn(len(tasks))]+`"}`))
		}},
		{1, func(r *rand.Rand) { // the service fails, or comes back
			svc.setFail(r.Intn(3) == 0)
		}},
	}
	total := 0
	for _, o := range ops {
		total += o.weight
	}
	var wg sync.WaitGroup
	for w := range 4 {
		wg.Add(1)
		r := rand.New(rand.NewSource(seed + int64(w)))
		go func() {
			defer wg.Done()
			for range 200 {
				n := r.Intn(total)
				for _, o := range ops {
					if n < o.weight {
						o.run(r)
						break
					}
					n -= o.weight
				}
			}
		}()
	}
	wg.Wait()

	// The end: the service works, every site comes back, every open command finishes.
	svc.setFail(false)
	p.cloud.wg.Wait()
	for _, site := range sites {
		for range 20 {
			rt, _, _ := p.readRoute(personID, site)
			if rt.State == routePhone {
				break
			}
			svcRoute(p, site, rt.Epoch, routePhone, deviceA, tierStandard, "")
		}
	}
	p.cloud.wg.Wait()
	for _, id := range ids {
		rec, _, _ := p.readCommand(id)
		switch {
		case rec == nil:
			t.Errorf("%s: no record", id)
		case rec.terminal():
		case rec.State == stateSent || rec.State == stateHeld:
			decode(do(p, botID, "POST", "/v2/commands/"+id+"/cancel", ""))
		case rec.State == stateClaimed && (rec.Device == deviceA || rec.Device == deviceB):
			if result(p, id, rec.Device, `{"ok":true,"by":"`+rec.Device+`"}`) == 204 {
				note(answers, id, rec.Device)
			}
		case rec.State == stateClaimed && isCloudDevice(rec.Device):
			t.Errorf("%s: still claimed by the cloud after every site came back", id)
		}
	}
	p.cloud.wg.Wait()
	ended := map[string]int{}
	for _, id := range ids {
		v := get(p, botID, id, "0")
		if v.code != 200 {
			t.Errorf("%s did not end: %d %s", id, v.code, v.raw)
		}
		ended[v.str("state")]++
		if n := api.resolvedCount(id); n != 1 {
			t.Errorf("%s ended %d times", id, n)
		}
		if holders := claims[id]; len(holders) > 1 && !released[id] {
			t.Errorf("%s claimed by %v", id, holders)
		}
		if holders := answers[id]; len(holders) > 1 {
			t.Errorf("%s answered by %v", id, holders)
		}
	}
	t.Logf("%d commands: %v; %d released; forwards %d", len(ids), ended, len(released), svc.count("/v1/commands"))
}
