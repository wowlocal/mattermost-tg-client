package main

import (
	"encoding/base64"
	"encoding/binary"
	"strings"
)

// Mobile clients record mono AAC in a self-contained MP4 file. Do not invoke
// a media decoder on the server. Walk bounded box headers at fixed depths.
const maxFeedbackVoice = 512 << 10

// onlyBox returns a single occurrence and rejects malformed or duplicate boxes.
func onlyBox(data []byte, kind string) []byte {
	var found []byte
	for len(data) != 0 {
		if len(data) < 8 {
			return nil
		}
		size := uint64(binary.BigEndian.Uint32(data))
		header := uint64(8)
		if size == 1 {
			if len(data) < 16 {
				return nil
			}
			header = 16
			size = binary.BigEndian.Uint64(data[8:])
		}
		if size < header || size > uint64(len(data)) {
			return nil
		}
		if string(data[4:8]) == kind {
			if found != nil {
				return nil
			}
			found = data[header:size]
		}
		data = data[size:]
	}
	return found
}

// Duration comes from the audio track, never a client-provided label. Allow
// one second of AAC priming/padding beyond the 60 second recording limit.
func feedbackVoiceDuration(encoded string) int64 {
	if len(encoded) == 0 || len(encoded) > base64.StdEncoding.EncodedLen(maxFeedbackVoice) || strings.ContainsAny(encoded, "\r\n") {
		return 0
	}
	data, err := base64.StdEncoding.Strict().DecodeString(encoded)
	if err != nil || len(data) > maxFeedbackVoice || len(onlyBox(data, "ftyp")) < 8 || len(onlyBox(data, "mdat")) == 0 {
		return 0
	}
	track := onlyBox(onlyBox(data, "moov"), "trak")
	media := onlyBox(track, "mdia")
	handler := onlyBox(media, "hdlr")
	if len(handler) < 12 || string(handler[8:12]) != "soun" {
		return 0
	}
	description := onlyBox(onlyBox(onlyBox(media, "minf"), "stbl"), "stsd")
	if len(description) < 8 || binary.BigEndian.Uint32(description[4:8]) != 1 ||
		len(onlyBox(description[8:], "mp4a")) < 28 {
		return 0
	}
	header := onlyBox(media, "mdhd")
	if len(header) < 20 {
		return 0
	}
	var timescale, duration uint64
	switch header[0] {
	case 0:
		timescale = uint64(binary.BigEndian.Uint32(header[12:]))
		duration = uint64(binary.BigEndian.Uint32(header[16:]))
	case 1:
		if len(header) < 32 {
			return 0
		}
		timescale = uint64(binary.BigEndian.Uint32(header[20:]))
		duration = binary.BigEndian.Uint64(header[24:])
	default:
		return 0
	}
	if timescale == 0 || duration > 61*timescale {
		return 0
	}
	return int64(1000 * duration / timescale)
}
