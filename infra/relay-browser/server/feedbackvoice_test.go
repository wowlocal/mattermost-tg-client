package main

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func audioBox(box string, data []byte) []byte {
	header := make([]byte, 8)
	binary.BigEndian.PutUint32(header, uint32(len(data)+8))
	copy(header[4:], box)
	return append(header, data...)
}

func testVoice(kind string, ms uint32, marker byte) string {
	header := make([]byte, 24)
	binary.BigEndian.PutUint32(header[12:], 1000)
	binary.BigEndian.PutUint32(header[16:], ms)
	sample := append([]byte{0, 0, 0, 0, 0, 0, 0, 1}, audioBox("mp4a", make([]byte, 28))...)
	handler := audioBox("hdlr", append(make([]byte, 8), kind...))
	table := audioBox("minf", audioBox("stbl", audioBox("stsd", sample)))
	mdia := audioBox("mdia", append(append(audioBox("mdhd", header), handler...), table...))
	out := append(audioBox("ftyp", []byte("M4A     ")), audioBox("mdat", []byte{marker, 1, 2})...)
	return base64.StdEncoding.EncodeToString(append(out, audioBox("moov", audioBox("trak", mdia))...))
}

func TestFeedbackVoicePrivateAtomicAndIdempotent(t *testing.T) {
	p, a := feedbackSetup()
	voice := testVoice("soun", 2030, 7)
	body := feedbackJSON(map[string]string{"voice_m4a": voice, "kind": "positive", "root_id": otherID})
	for _, code := range []int{201, 200} {
		result := do(p, personID, "POST", feedbackURL, body)
		if result.Code != code || strings.Contains(result.Body.String(), voice) {
			t.Fatal(result.Code)
		}
	}
	raw, err := p.kvGet(dialogFeedbackPrefix + channelID + ":test-report-0001")
	var stored dialogFeedback
	if err != nil || json.Unmarshal(raw, &stored) != nil || stored.Voice != voice || stored.VoiceMS != 2030 || stored.Comment != "" || stored.RootID != otherID {
		t.Fatal("wrong voice metadata")
	}
	changed := feedbackJSON(map[string]string{"voice_m4a": testVoice("soun", 2030, 8), "kind": "positive", "root_id": otherID})
	if do(p, personID, "POST", feedbackURL, changed).Code != 409 {
		t.Fatal("replaced existing recording")
	}
	if do(p, personID, "GET", feedbackURL, "").Code != 404 || len(a.posts) != 0 || len(a.infos) != 0 || len(a.events) != 0 {
		t.Fatal("recording leaked into messaging")
	}
}

func TestFeedbackVoiceRejectsInvalidTrack(t *testing.T) {
	p, a := feedbackSetup()
	for _, v := range []string{"", "voice.wav", "YWJjZA==", strings.Repeat("x", maxFeedbackVoice*2), testVoice("vide", 800, 1), testVoice("soun", 0, 1), testVoice("soun", 61001, 1), testVoice("soun", 500, 1) + "\n"} {
		if do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"voice_m4a": v})).Code != 400 {
			t.Fatal("invalid voice accepted")
		}
	}
	voice := testVoice("soun", 60100, 1)
	if do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"voice_m4a": voice, "comment": "both"})).Code != 400 || len(a.kv) != 0 {
		t.Fatal("mixed text and voice")
	}
	if do(p, personID, "POST", feedbackURL, feedbackJSON(map[string]string{"voice_m4a": voice})).Code != 201 {
		t.Fatal("AAC padding refused")
	}
}

func TestProfileMemoryShortResultLifetime(t *testing.T) {
	p, _ := feedbackSetup()
	r := &appCallRecord{Kind: kindAgentSettings, Name: "memory", Deadline: time.Now().Add(45 * time.Second).UnixMilli()}
	if ttl := p.callTTL(r); ttl < time.Minute || ttl > 2*time.Minute {
		t.Fatal(ttl)
	}
	r.Name = "get"
	if p.callTTL(r) < 10*time.Minute {
		t.Fatal("model call TTL changed")
	}
}
