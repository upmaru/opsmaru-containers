// The wire handling is based on the exOS Native Compose DNS qualification probe.
package dns

import (
	"encoding/binary"
	"fmt"
	"io"
	"math/rand/v2"
	"slices"
	"strings"
)

const (
	dnsHeader     = 12
	recordHeader  = 12
	maxUDPMessage = 4096
	maxTCPMessage = 65535

	recordA    = 1
	recordPTR  = 12
	recordAAAA = 28
	classIN    = 1
	cacheTTL   = 600
)

type question struct {
	name  string
	kind  uint16
	class uint16
	end   int
}

func parseQuestion(packet []byte) (question, bool) {
	if len(packet) < dnsHeader+5 || len(packet) > maxUDPMessage ||
		binary.BigEndian.Uint16(packet[2:4])&0xf800 != 0 ||
		binary.BigEndian.Uint16(packet[4:6]) != 1 ||
		binary.BigEndian.Uint32(packet[6:10]) != 0 {
		return question{}, false
	}

	var labels []string
	offset := dnsHeader
	for {
		if offset >= len(packet) || offset-dnsHeader >= 255 {
			return question{}, false
		}
		length := int(packet[offset])
		offset++
		if length == 0 {
			break
		}
		if length > 63 || offset+length > len(packet) {
			return question{}, false
		}
		label := string(packet[offset : offset+length])
		if strings.Contains(label, ".") {
			return question{}, false
		}
		labels = append(labels, strings.ToLower(label))
		offset += length
	}
	if offset+4 > len(packet) {
		return question{}, false
	}
	return question{
		name:  strings.Join(labels, "."),
		kind:  binary.BigEndian.Uint16(packet[offset:]),
		class: binary.BigEndian.Uint16(packet[offset+2:]),
		end:   offset + 4,
	}, true
}

func responseHeader(packet []byte, q question, code uint16) []byte {
	response := slices.Clone(packet[:q.end])
	flags := uint16(0x8080) | binary.BigEndian.Uint16(packet[2:4])&0x0100 | code
	binary.BigEndian.PutUint16(response[2:4], flags)
	clear(response[6:12])
	return response
}

func localReply(packet []byte, q question, data [][]byte, transport string) []byte {
	response := responseHeader(packet, q, 0)
	rand.Shuffle(len(data), func(i, j int) { data[i], data[j] = data[j], data[i] })

	limit := maxTCPMessage
	if transport == "udp" {
		limit = 512
	}
	count := uint16(0)
	for _, record := range data {
		if len(response)+recordHeader+len(record) > limit {
			response[2] |= 2 // TC: retry on TCP for the full answer.
			break
		}
		response = append(response, 0xc0, 0x0c) // The question name.
		response = binary.BigEndian.AppendUint16(response, q.kind)
		response = binary.BigEndian.AppendUint16(response, classIN)
		response = binary.BigEndian.AppendUint32(response, cacheTTL)
		response = binary.BigEndian.AppendUint16(response, uint16(len(record)))
		response = append(response, record...)
		count++
	}
	binary.BigEndian.PutUint16(response[6:8], count)
	return response
}

func readTCP(r io.Reader, limit int) ([]byte, error) {
	var prefix [2]byte
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return nil, err
	}
	size := int(binary.BigEndian.Uint16(prefix[:]))
	if size < dnsHeader || size > limit {
		return nil, fmt.Errorf("DNS TCP message length %d is out of bounds", size)
	}
	packet := make([]byte, size)
	_, err := io.ReadFull(r, packet)
	return packet, err
}

func writeTCP(w io.Writer, packet []byte) error {
	if len(packet) < dnsHeader || len(packet) > maxTCPMessage {
		return fmt.Errorf("DNS TCP message length %d is out of bounds", len(packet))
	}
	frame := binary.BigEndian.AppendUint16(make([]byte, 0, len(packet)+2), uint16(len(packet)))
	frame = append(frame, packet...)
	n, err := w.Write(frame)
	if err == nil && n != len(frame) {
		return io.ErrShortWrite
	}
	return err
}
