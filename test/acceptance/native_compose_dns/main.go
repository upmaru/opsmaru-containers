// Command compose-dns-gate is an acceptance fixture for Native Compose task 2.1.
// Its UDP/TCP listener and question parsing are adapted from the Alpine probe.
package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"net/netip"
	"slices"
	"strings"
	"time"
)

const (
	dnsHeader     = 12
	recordHeader  = 12
	maxUDPMessage = 4096
	maxTCPMessage = 65535
	clientLimit   = 4 * time.Second
	upstreamWait  = 2 * time.Second
	maxActive     = 32

	recordA    = 1
	recordPTR  = 12
	recordAAAA = 28
	classIN    = 1
	cacheTTL   = 600
)

func main() {
	listen := flag.String("listen", "127.0.0.11:53", "IPv4 loopback address for UDP and TCP")
	upstream := flag.String("upstream", "", "explicit bridge DNS IP address and port")
	records := flag.String("records", "/.opsmaru/state/dns.json", "replaceable version 1 record file")
	flag.Parse()

	local, err := netip.ParseAddrPort(*listen)
	if err != nil || !local.Addr().Is4() || !local.Addr().IsLoopback() {
		log.Fatal("listen must be an IPv4 loopback address and port")
	}
	server, err := netip.ParseAddrPort(*upstream)
	if err != nil || server.Port() == 0 || server.Addr().IsUnspecified() || server.Addr().IsMulticast() {
		log.Fatal("upstream must be an explicit bridge DNS IP address and port")
	}
	if local == server {
		log.Fatal("upstream must differ from the listener")
	}

	file := &recordFile{path: *records}
	if _, err := file.reload(); err != nil {
		log.Fatalf("initial DNS records: %v", err)
	}

	listener, packets, err := listenDNS(local.String())
	if err != nil {
		log.Fatal(err)
	}
	defer listener.Close()
	defer packets.Close()

	resolver := responder{file: file, upstream: server.String()}
	log.Printf("native Compose DNS gate ready at %s", listener.Addr())
	go serveUDP(packets, resolver.answer)
	serveTCP(listener, resolver.answer)
}

func listenDNS(address string) (net.Listener, net.PacketConn, error) {
	tcp, err := net.Listen("tcp4", address)
	if err != nil {
		return nil, nil, err
	}
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		tcp.Close()
		return nil, nil, err
	}
	return tcp, udp, nil
}

func serveUDP(socket net.PacketConn, answer func([]byte, string) []byte) {
	active := make(chan struct{}, maxActive)
	var buffer [maxUDPMessage + 1]byte
	for {
		size, address, err := socket.ReadFrom(buffer[:])
		if err != nil {
			return
		}
		if size > maxUDPMessage {
			continue
		}
		select {
		case active <- struct{}{}:
			packet := slices.Clone(buffer[:size])
			go func() {
				defer func() { <-active }()
				if response := answer(packet, "udp"); response != nil {
					_, _ = socket.WriteTo(response, address)
				}
			}()
		default:
			// Leave excess clients to their normal DNS retry.
		}
	}
}

func serveTCP(listener net.Listener, answer func([]byte, string) []byte) {
	active := make(chan struct{}, maxActive)
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		select {
		case active <- struct{}{}:
			go func() {
				defer func() { <-active }()
				defer conn.Close()
				for range maxActive {
					if err := conn.SetDeadline(time.Now().Add(clientLimit)); err != nil {
						return
					}
					packet, err := readTCP(conn, maxUDPMessage)
					if err != nil {
						return
					}
					if response := answer(packet, "tcp"); response == nil || writeTCP(conn, response) != nil {
						return
					}
				}
			}()
		default:
			conn.Close()
		}
	}
}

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

type responder struct {
	file     *recordFile
	upstream string
}

func (r responder) answer(packet []byte, transport string) []byte {
	q, ok := parseQuestion(packet)
	if !ok {
		return nil
	}
	current, _ := r.file.reload()
	if data, owned := current.lookup(q); owned {
		return localReply(packet, q, data, transport)
	}
	response, err := forward(packet, r.upstream, transport)
	if err != nil {
		return responseHeader(packet, q, 2) // SERVFAIL
	}
	return response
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

func forward(packet []byte, address, transport string) ([]byte, error) {
	deadline := time.Now().Add(upstreamWait)
	conn, err := net.DialTimeout(transport, address, upstreamWait)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if err := conn.SetDeadline(deadline); err != nil {
		return nil, err
	}
	var response []byte
	limit := maxUDPMessage
	if transport == "tcp" {
		limit = maxTCPMessage
		if err := writeTCP(conn, packet); err != nil {
			return nil, err
		}
		response, err = readTCP(conn, limit)
	} else {
		if _, err := conn.Write(packet); err != nil {
			return nil, err
		}
		buffer := make([]byte, limit+1)
		var size int
		size, err = conn.Read(buffer)
		response = buffer[:size]
	}
	if err != nil {
		return nil, err
	}
	if len(response) < dnsHeader || len(response) > limit ||
		response[0] != packet[0] || response[1] != packet[1] || response[2]&0x80 == 0 {
		return nil, errors.New("invalid upstream reply")
	}
	return response, nil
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
	_, err := w.Write(frame)
	return err
}
