// Package dns serves the version 1 Compose service records inside the shim.
package dns

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"slices"
	"sync"
	"time"
)

const (
	clientLimit  = 4 * time.Second
	upstreamWait = 2 * time.Second
	maxActive    = 32
	rcodeFail    = 2
	rcodeRefused = 5
)

// Server owns both listeners and all workers for one shim lifetime.
type Server struct {
	tcp       net.Listener
	udp       net.PacketConn
	ctx       context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
	workers   sync.WaitGroup
	file      *recordFile
	upstreams []netip.AddrPort
}

// Start loads the initial snapshot and binds both transports on one address.
func Start(address netip.AddrPort, path string, upstreams []netip.AddrPort) (*Server, error) {
	if !address.Addr().Is4() || !address.Addr().IsLoopback() {
		return nil, errors.New("DNS listen address must be IPv4 loopback")
	}
	file := &recordFile{path: path, report: func(err error) {
		fmt.Fprintf(os.Stderr, "opsmaru-init: rejected DNS records, keeping last valid snapshot: %v\n", err)
	}}
	if _, err := file.reload(); err != nil {
		return nil, fmt.Errorf("load DNS records: %w", err)
	}
	tcp, err := net.Listen("tcp4", address.String())
	if err != nil {
		return nil, fmt.Errorf("listen for TCP DNS: %w", err)
	}
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		tcp.Close()
		return nil, fmt.Errorf("listen for UDP DNS: %w", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	server := &Server{tcp: tcp, udp: udp, ctx: ctx, cancel: cancel, file: file,
		upstreams: slices.Clone(upstreams)}
	server.workers.Go(server.serveUDP)
	server.workers.Go(server.serveTCP)
	return server, nil
}

// Close stops both transports, cancels in-flight work, and joins all workers.
func (s *Server) Close() {
	s.stopListeners()
	s.workers.Wait()
}

func (s *Server) stopListeners() {
	s.closeOnce.Do(func() {
		s.cancel()
		s.tcp.Close()
		s.udp.Close()
	})
}

func (s *Server) serveUDP() {
	defer s.stopListeners()
	active := make(chan struct{}, maxActive)
	var buffer [maxUDPMessage + 1]byte
	for {
		size, address, err := s.udp.ReadFrom(buffer[:])
		if err != nil {
			return
		}
		if size > maxUDPMessage {
			continue
		}
		select {
		case active <- struct{}{}:
			packet := slices.Clone(buffer[:size])
			s.workers.Go(func() {
				defer func() { <-active }()
				if response := s.answer(packet, "udp"); response != nil {
					_, _ = s.udp.WriteTo(response, address)
				}
			})
		default:
			// Excess clients can use their normal DNS retry.
		}
	}
}

func (s *Server) serveTCP() {
	defer s.stopListeners()
	active := make(chan struct{}, maxActive)
	for {
		conn, err := s.tcp.Accept()
		if err != nil {
			return
		}
		select {
		case active <- struct{}{}:
			s.workers.Go(func() {
				defer func() { <-active }()
				s.serveConnection(conn)
			})
		default:
			conn.Close()
		}
	}
}

func (s *Server) serveConnection(conn net.Conn) {
	defer conn.Close()
	stop := context.AfterFunc(s.ctx, func() { conn.Close() })
	defer stop()
	for range maxActive {
		if err := conn.SetReadDeadline(time.Now().Add(clientLimit)); err != nil {
			return
		}
		packet, err := readTCP(conn, maxUDPMessage)
		if err != nil {
			return
		}
		response := s.answer(packet, "tcp")
		if response == nil || conn.SetWriteDeadline(time.Now().Add(clientLimit)) != nil ||
			writeTCP(conn, response) != nil {
			return
		}
	}
}

func (s *Server) answer(packet []byte, transport string) []byte {
	q, ok := parseQuestion(packet)
	if !ok || s.ctx.Err() != nil {
		return nil
	}
	current, _ := s.file.reload()
	if data, owned := current.lookup(q); owned {
		return localReply(packet, q, data, transport)
	}
	for _, address := range s.upstreams {
		response, err := forward(s.ctx, packet, address, transport)
		if err == nil && response[3]&15 != rcodeFail && response[3]&15 != rcodeRefused {
			return response
		}
	}
	// An empty upstream list deliberately serves only local records.
	return responseHeader(packet, q, rcodeFail)
}

func forward(ctx context.Context, packet []byte, address netip.AddrPort, transport string) ([]byte, error) {
	deadline := time.Now().Add(upstreamWait)
	conn, err := (&net.Dialer{Deadline: deadline}).DialContext(ctx, transport, address.String())
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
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
	if len(response) < dnsHeader ||
		response[0] != packet[0] || response[1] != packet[1] || response[2]&0x80 == 0 {
		return nil, errors.New("invalid upstream DNS reply")
	}
	if len(response) > limit {
		// The UDP read may contain only part of a record. Return an intact
		// question with TC so the client retries the unchanged query over TCP.
		q, ok := parseQuestion(packet)
		if !ok {
			return nil, errors.New("invalid DNS question for truncated upstream reply")
		}
		response = responseHeader(packet, q, 0)
		response[2] |= 2
	}
	return response, nil
}
