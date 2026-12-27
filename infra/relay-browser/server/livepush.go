package main

// The Live Activity pushes leave through org.relaychat.calls (docs/relay-live-activity.md, decision 15): that plugin
// holds the team's APNs key (its APNsKeyPath / APNsKeyID / APNsTeamID) and its HTTP/2 sender, and answers
// /apns/status and /apns/send only to other Relay plugins (PluginHTTP). This plugin never reads the key.

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"sync"
	"time"
)

const (
	callsPluginID = "org.relaychat.calls"
	// liveStatusTTL: how long the calls plugin's "configured" answer is trusted (/v2/config asks often).
	liveStatusTTL = time.Minute
)

type livePush struct {
	Environment string
	Token       string
	Topic       string
	Priority    int
	Expiration  int64
	Payload     []byte
	// PushType: apns-push-type, "" for liveactivity; widgets for the Home Screen widgets' pushes (homepush.go,
	// relay-calls 0.4.0). CollapseID: apns-collapse-id ("" for none).
	PushType   string
	CollapseID string
}

// livePusher sends one Live Activity push and answers whether pushes can go at all.
type livePusher interface {
	configured() bool
	push(livePush) (status int, reason string, err error)
}

func (p *Plugin) livePusher() livePusher {
	p.live.mu.Lock()
	defer p.live.mu.Unlock()
	if p.live.pusher == nil {
		p.live.pusher = &callsPusher{p: p}
	}
	return p.live.pusher
}

func (p *Plugin) livePushConfigured() bool { return p.livePusher().configured() }

// withLiveFeatures: /v2/config's features plus live_activities (the registration routes) and, while the calls
// plugin can send, live_activity_push.
func (p *Plugin) withLiveFeatures(features []string) []string {
	out := append(append([]string(nil), features...), "live_activities")
	if p.livePushConfigured() {
		out = append(out, "live_activity_push")
	}
	return out
}

// liveStop: the pending pushes are dropped (the plugin stops); goroutines in flight finish.
func (p *Plugin) liveStop() {
	p.live.mu.Lock()
	p.live.stopped = true
	for key, t := range p.live.timers {
		if t.Stop() {
			p.live.wg.Done()
		}
		delete(p.live.timers, key)
	}
	p.live.mu.Unlock()
	p.live.wg.Wait()
}

// callsPusher: the calls plugin's sender, plugin to plugin.
type callsPusher struct {
	p *Plugin

	mu        sync.Mutex
	known     bool
	ok        bool
	checkedAt time.Time
	// types: the push types the calls plugin lets this plugin send (its /apns/status push_types) while configured.
	types []string
}

func (s *callsPusher) request(method, path string, body []byte) (*http.Response, error) {
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, "/"+callsPluginID+path, reader)
	if err != nil {
		return nil, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp := s.p.API.PluginHTTP(req)
	if resp == nil {
		return nil, errors.New("the calls plugin did not answer")
	}
	return resp, nil
}

func (s *callsPusher) configured() bool {
	s.mu.Lock()
	if s.known && time.Since(s.checkedAt) < liveStatusTTL {
		ok := s.ok
		s.mu.Unlock()
		return ok
	}
	s.mu.Unlock()
	ok := false
	var types []string
	if resp, err := s.request(http.MethodGet, "/apns/status", nil); err == nil {
		var status struct {
			Configured bool     `json:"configured"`
			PushTypes  []string `json:"push_types"`
		}
		if resp.StatusCode == http.StatusOK && json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&status) == nil {
			for _, t := range status.PushTypes {
				ok = ok || (status.Configured && t == "liveactivity")
			}
			if status.Configured {
				types = status.PushTypes
			}
		}
		resp.Body.Close()
	}
	s.mu.Lock()
	s.known, s.ok, s.checkedAt, s.types = true, ok, time.Now(), types
	s.mu.Unlock()
	return ok
}

// supports: the calls plugin is configured and lets this plugin send pushes of this type (relay-calls 0.3.0 has
// liveactivity only; 0.4.0 adds widgets).
func (s *callsPusher) supports(pushType string) bool {
	s.configured()
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, t := range s.types {
		if t == pushType {
			return true
		}
	}
	return false
}

func (s *callsPusher) push(push livePush) (int, string, error) {
	// Not json.Marshal: it would escape <, > and & inside the payload again (6 bytes each) past APNs' 4 KB.
	pushType := push.PushType
	if pushType == "" {
		pushType = "liveactivity"
	}
	fields := map[string]any{
		"environment": push.Environment, "token": push.Token, "topic": push.Topic, "push_type": pushType,
		"priority": push.Priority, "expiration": push.Expiration, "payload": json.RawMessage(push.Payload),
	}
	if push.CollapseID != "" {
		fields["collapse_id"] = push.CollapseID
	}
	body := marshalPlain(fields)
	resp, err := s.request(http.MethodPost, "/apns/send", body)
	if err != nil {
		return 0, "", err
	}
	defer resp.Body.Close()
	var answer struct {
		Status  int    `json:"status"`
		Reason  string `json:"reason"`
		Message string `json:"message"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&answer)
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusServiceUnavailable || resp.StatusCode == http.StatusNotFound {
			s.mu.Lock()
			s.known, s.ok = false, false // ask again next time
			s.mu.Unlock()
		}
		return 0, "calls plugin HTTP " + strconv.Itoa(resp.StatusCode) + ": " + answer.Message, errors.New("the calls plugin refused the push")
	}
	return answer.Status, answer.Reason, nil
}
