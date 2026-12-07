package dns

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestLocalRecordsAndForwarding(t *testing.T) {
	path := filepath.Join(t.TempDir(), "dns.json")
	writeFile(t, path, `{"version":1,"records":{"service":["192.0.2.20","192.0.2.21","192.0.2.20","2001:db8::20"],"peer-alias":["192.0.2.20"]}}`)
	received := make(chan forwarded, 4)
	upstream := startFixture(t, func(packet []byte, transport string) []byte {
		received <- forwarded{packet: packet, transport: transport}
		q, _ := parseQuestion(packet)
		if q.name == "peer.incus" {
			return localReply(packet, q, [][]byte{{192, 0, 2, 30}}, transport)
		}
		return responseHeader(packet, q, 3) // NXDOMAIN
	})
	gate := startResolver(t, path, netip.MustParseAddrPort(upstream))

	for _, transport := range []string{"udp", "tcp"} {
		t.Run(transport, func(t *testing.T) {
			packet := testQuery("SeRvIcE", recordA)
			data := answerData(t, packet, exchange(t, gate, transport, packet))
			assertRecords(t, data, []string{"192.0.2.20", "192.0.2.21"})

			packet = testQuery("service", recordAAAA)
			data = answerData(t, packet, exchange(t, gate, transport, packet))
			assertRecords(t, data, []string{"2001:db8::20"})

			packet = testQuery("20.2.0.192.in-addr.arpa", recordPTR)
			data = answerData(t, packet, exchange(t, gate, transport, packet))
			for i, encoded := range data {
				data[i] = decodeTestName(t, encoded)
			}
			assertRecords(t, data, []string{"peer-alias", "service"})

			packet = testQuery("peer-alias", recordAAAA)
			response := exchange(t, gate, transport, packet)
			if len(answerData(t, packet, response)) != 0 {
				t.Fatalf("unexpected AAAA answer for an IPv4-only local name")
			}

			// Exercise a matching upstream response with an opaque EDNS OPT
			// record in the query as well as a negative answer.
			packet = testQuery("peer.incus", recordA)
			binary.BigEndian.PutUint16(packet[10:12], 1)
			packet = append(packet, 0, 0, 41, 4, 208, 0, 0, 0, 0, 0, 0)
			data = answerData(t, packet, exchange(t, gate, transport, packet))
			assertRecords(t, data, []string{"192.0.2.30"})
			assertForwarded(t, received, transport, packet)

			packet = testQuery("isolated-alias", recordA)
			response = exchange(t, gate, transport, packet)
			if response[3]&15 != 3 {
				t.Fatalf("expected upstream NXDOMAIN for isolated alias, got %x", response)
			}
			assertForwarded(t, received, transport, packet)
		})
	}
}

func TestGoResolverAndAtomicReload(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dns.json")
	writeFile(t, path, `{"version":1,"records":{"service":["192.0.2.20","2001:db8::20"]}}`)
	gate := startResolver(t, path)

	resolve := func(transport string) *net.Resolver {
		return &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, transport, gate)
			},
		}
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	direct := resolve("udp")
	assertAddress := func(r *net.Resolver, family, want string) {
		t.Helper()
		result, err := r.LookupNetIP(ctx, family, "service.")
		if err != nil || !slices.Equal(result, []netip.Addr{netip.MustParseAddr(want)}) {
			t.Fatalf("LookupNetIP(%s) = %v, %v; want %s", family, result, err, want)
		}
	}

	assertAddress(direct, "ip4", "192.0.2.20")
	assertAddress(resolve("tcp"), "ip6", "2001:db8::20")
	if names, err := resolve("tcp").LookupAddr(ctx, "2001:db8::20"); err != nil ||
		!slices.Equal(names, []string{"service."}) {
		t.Fatalf("LookupAddr(IPv6) = %v, %v; want service.", names, err)
	}

	first, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	next := filepath.Join(dir, "new.json")
	writeFile(t, next, `{"version":1,"records":{"service":["192.0.2.21","2001:db8::21"]}}`)
	if err := os.Chtimes(next, first.ModTime(), first.ModTime()); err != nil {
		t.Fatal(err)
	}
	replaceFile := func() {
		t.Helper()
		if err := os.Rename(next, path); err != nil {
			t.Fatal(err)
		}
	}
	replaceFile()
	assertAddress(direct, "ip4", "192.0.2.21")
	assertAddress(resolve("tcp"), "ip6", "2001:db8::21")

	for _, invalid := range []string{"{", strings.Repeat(" ", maxFile+1)} {
		writeFile(t, next, invalid)
		replaceFile()
		assertAddress(direct, "ip4", "192.0.2.21")
	}
	writeFile(t, next, `{"version":1,"records":{"service":["192.0.2.22","2001:db8::22"]}}`)
	replaceFile()
	assertAddress(direct, "ip4", "192.0.2.22")
}

func TestScaledAliasesLoadAndReload(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dns.json")
	records := map[string][]string{"ipv4": {}, "dual": {}}
	for i := 1; i <= 33; i++ {
		records["ipv4"] = append(records["ipv4"], fmt.Sprintf("192.0.2.%d", i))
	}
	for i := 1; i <= 17; i++ {
		records["dual"] = append(records["dual"], fmt.Sprintf("198.51.100.%d", i), fmt.Sprintf("2001:db8::%x", i))
	}
	writeSnapshot := func(path string, names map[string][]string) {
		t.Helper()
		data, err := json.Marshal(map[string]any{"version": 1, "records": names})
		if err != nil {
			t.Fatal(err)
		}
		writeFile(t, path, string(data))
	}
	writeSnapshot(path, records)
	gate := startResolver(t, path)
	query := testQuery("ipv4", recordA)
	udp := exchange(t, gate, "udp", query)
	if udp[2]&2 == 0 {
		t.Fatal("scaled IPv4 alias did not offer TCP fallback")
	}
	assertRecords(t, answerData(t, query, exchange(t, gate, "tcp", query)), slices.Clone(records["ipv4"]))

	records["ipv4"] = append(records["ipv4"], "192.0.2.34")
	updated := filepath.Join(dir, "new.json")
	writeSnapshot(updated, records)
	if err := os.Rename(updated, path); err != nil {
		t.Fatal(err)
	}
	assertRecords(t, answerData(t, query, exchange(t, gate, "tcp", query)), slices.Clone(records["ipv4"]))
	for _, family := range []uint16{recordA, recordAAAA} {
		query := testQuery("dual", family)
		var expected []string
		for _, address := range records["dual"] {
			if netip.MustParseAddr(address).Is4() == (family == recordA) {
				expected = append(expected, address)
			}
		}
		assertRecords(t, answerData(t, query, exchange(t, gate, "tcp", query)), expected)
	}
}

func TestOversizedUpstreamUDPEnablesTCPRetry(t *testing.T) {
	path := filepath.Join(t.TempDir(), "dns.json")
	writeFile(t, path, `{"version":1,"records":{}}`)
	var data [][]byte
	for i := 1; i <= 200; i++ {
		data = append(data, netip.MustParseAddr(fmt.Sprintf("2001:db8::%x", i)).AsSlice())
	}
	received := make(chan forwarded, 2)
	upstream := startFixture(t, func(packet []byte, transport string) []byte {
		received <- forwarded{packet: packet, transport: transport}
		q, _ := parseQuestion(packet)
		return localReply(packet, q, slices.Clone(data), "tcp")
	})
	gate := startResolver(t, path, netip.MustParseAddrPort(upstream))
	packet := testQuery("large", recordAAAA)
	binary.BigEndian.PutUint16(packet[10:12], 1)
	// An EDNS OPT record advertising 8192 bytes.
	packet = append(packet, 0, 0, 41, 32, 0, 0, 0, 0, 0, 0, 0)
	response := exchange(t, gate, "udp", packet)
	q, _ := parseQuestion(packet)
	if len(response) != q.end || response[2]&2 == 0 || response[3]&15 != 0 ||
		binary.BigEndian.Uint16(response[6:8]) != 0 || !bytes.Equal(response[12:], packet[12:q.end]) {
		t.Fatalf("expected an intact TC response with no answer records, got %x", response)
	}
	assertForwarded(t, received, "udp", packet)
	response = exchange(t, gate, "tcp", packet)
	if len(response) <= maxUDPMessage || response[2]&2 != 0 || len(answerData(t, packet, response)) != len(data) {
		t.Fatalf("TCP did not return the complete upstream reply: length=%d", len(response))
	}
	assertForwarded(t, received, "tcp", packet)
}

func TestRejectedReplacementsReportOnceAndPreserveSnapshot(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dns.json")
	writeFile(t, path, `{"version":1,"records":{"service":["192.0.2.20"]}}`)
	var warnings []string
	file := &recordFile{path: path, report: func(err error) { warnings = append(warnings, err.Error()) }}
	initial, err := file.reload()
	if err != nil {
		t.Fatal(err)
	}
	replace := func(contents string) {
		t.Helper()
		next := filepath.Join(dir, "candidate.json")
		writeFile(t, next, contents)
		if err := os.Rename(next, path); err != nil {
			t.Fatal(err)
		}
	}
	remove := func() {
		t.Helper()
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
	}
	rejected := func(want int, snapshot *recordSet) {
		t.Helper()
		for range 3 {
			current, _ := file.reload()
			if current != snapshot {
				t.Fatal("invalid replacement displaced last valid snapshot")
			}
		}
		if len(warnings) != want {
			t.Fatalf("got %d warnings, want %d: %v", len(warnings), want, warnings)
		}
	}
	replace("{")
	rejected(1, initial)
	replace("{")
	rejected(2, initial)
	remove()
	rejected(3, initial)
	replace(strings.Repeat(" ", maxFile+1))
	rejected(4, initial)
	replace(`{"version":1,"records":{"service":["192.0.2.21"]}}`)
	current, err := file.reload()
	if err != nil || initial == current || len(warnings) != 4 {
		t.Fatalf("valid recovery failed: records=%v, warnings=%v, err=%v", current, warnings, err)
	}
	remove()
	rejected(5, current)
}

func TestInvalidQuestionsAndTruncatedUDP(t *testing.T) {
	clean := testQuery("service", recordAAAA)
	invalid := slices.Clone(clean)
	invalid[2] |= 0x80 // A response is not a query.
	compressed := slices.Clone(clean)
	compressed[dnsHeader] = 0xc0
	multiple := slices.Clone(clean)
	multiple[5] = 2
	for _, packet := range [][]byte{invalid, compressed, multiple, clean[:13], make([]byte, maxUDPMessage+1)} {
		if _, ok := parseQuestion(packet); ok {
			t.Fatalf("accepted malformed question of %d bytes", len(packet))
		}
	}

	q, _ := parseQuestion(clean)
	records := make([][]byte, 32)
	for i := range records {
		addr := netip.MustParseAddr(fmt.Sprintf("2001:db8::%x", i+1))
		records[i] = addr.AsSlice()
	}
	udp := localReply(clean, q, slices.Clone(records), "udp")
	if len(udp) > 512 || udp[2]&2 == 0 {
		t.Fatalf("UDP reply length %d, flags %x; want TC within 512 bytes", len(udp), udp[2:4])
	}
	tcp := localReply(clean, q, records, "tcp")
	if got := binary.BigEndian.Uint16(tcp[6:8]); tcp[2]&2 != 0 || got != 32 {
		t.Fatalf("TCP flags %x, answers %d; want all 32 without TC", tcp[2:4], got)
	}
	var frame [2]byte
	binary.BigEndian.PutUint16(frame[:], maxUDPMessage+1)
	if _, err := readTCP(bytes.NewReader(frame[:]), maxUDPMessage); err == nil {
		t.Fatal("accepted oversized TCP frame")
	}
}

func TestLargePTRRetriesOverTCP(t *testing.T) {
	path := filepath.Join(t.TempDir(), "dns.json")
	data, names := ptrAliases(t, 32)
	writeFile(t, path, string(data))
	gate := startResolver(t, path)
	packet := testQuery("20.2.0.192.in-addr.arpa", recordPTR)
	udp := exchange(t, gate, "udp", packet)
	if len(udp) > 512 || udp[2]&2 == 0 {
		t.Fatalf("UDP reply length %d, flags %x; want TC within 512 bytes", len(udp), udp[2:4])
	}
	tcp := exchange(t, gate, "tcp", packet)
	if len(tcp) <= maxUDPMessage || tcp[2]&2 != 0 {
		t.Fatalf("TCP reply length %d, flags %x; want full answer without TC", len(tcp), tcp[2:4])
	}
	answers := answerData(t, packet, tcp)
	for i, name := range answers {
		answers[i] = decodeTestName(t, name)
	}
	assertRecords(t, answers, names)
}

func TestRejectsPTRBeyondTCPMessageLimit(t *testing.T) {
	fitting, _ := ptrAliases(t, 251)
	if _, err := parseRecords(fitting); err != nil {
		t.Fatalf("rejected records that fit in one TCP message: %v", err)
	}
	oversized, _ := ptrAliases(t, 252)
	if _, err := parseRecords(oversized); err == nil {
		t.Fatal("accepted records that exceed the maximum PTR response size")
	}
}

func TestLocalOnlyAndOrderedUpstreamFallback(t *testing.T) {
	path := filepath.Join(t.TempDir(), "dns.json")
	writeFile(t, path, `{"version":1,"records":{"local":["192.0.2.20"]}}`)
	unknown := testQuery("elsewhere", recordA)
	local := startResolver(t, path)
	for _, transport := range []string{"udp", "tcp"} {
		response := exchange(t, local, transport, unknown)
		if response[3]&15 != rcodeFail {
			t.Fatalf("local-only %s gave RCODE %d, want SERVFAIL", transport, response[3]&15)
		}
		query := testQuery("local", recordA)
		assertRecords(t, answerData(t, query, exchange(t, local, transport, query)), []string{"192.0.2.20"})
	}

	refusal := startFixture(t, func(packet []byte, _ string) []byte {
		q, _ := parseQuestion(packet)
		return responseHeader(packet, q, rcodeRefused)
	})
	answers := startFixture(t, func(packet []byte, transport string) []byte {
		q, _ := parseQuestion(packet)
		return localReply(packet, q, [][]byte{{192, 0, 2, 30}}, transport)
	})
	gate := startResolver(t, path, netip.MustParseAddrPort(refusal), netip.MustParseAddrPort(answers))
	for _, transport := range []string{"udp", "tcp"} {
		assertRecords(t, answerData(t, unknown, exchange(t, gate, transport, unknown)), []string{"192.0.2.30"})
	}
}

func TestInitialRecordsAndPartialBindFailure(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "dns.json")
	address := netip.MustParseAddrPort("127.0.0.1:0")
	writeFile(t, path, "{")
	if server, err := Start(address, path, nil); err == nil {
		server.Close()
		t.Fatal("started with malformed records")
	}
	writeFile(t, path, `{"version":1,"records":{}}`)
	link := filepath.Join(dir, "untrusted-link")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if server, err := Start(address, link, nil); err == nil {
		server.Close()
		t.Fatal("followed a DNS record file symlink")
	}

	udp, err := net.ListenPacket("udp4", address.String())
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	address = netip.MustParseAddrPort(udp.LocalAddr().String())
	if server, err := Start(address, path, nil); err == nil {
		server.Close()
		t.Fatal("started with UDP port occupied")
	}
	tcp, err := net.Listen("tcp4", address.String())
	if err != nil {
		t.Fatalf("partial startup retained TCP listener: %v", err)
	}
	tcp.Close()
}

func TestCloseCancelsStalledClientsAndReleasesPorts(t *testing.T) {
	requests := make(chan string, 2)
	release := make(chan struct{})
	defer close(release)
	upstream := startFixture(t, func(_ []byte, transport string) []byte {
		requests <- transport
		<-release
		return nil
	})
	path := filepath.Join(t.TempDir(), "dns.json")
	writeFile(t, path, `{"version":1,"records":{}}`)
	server, err := Start(netip.MustParseAddrPort("127.0.0.1:0"), path,
		[]netip.AddrPort{netip.MustParseAddrPort(upstream)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(server.Close)
	address := netip.MustParseAddrPort(server.tcp.Addr().String())
	idle, err := net.DialTimeout("tcp4", address.String(), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer idle.Close()

	for _, transport := range []string{"udp", "tcp"} {
		go func() {
			_, _ = forward(t.Context(), testQuery("stall", recordA), address, transport)
		}()
		if got := waitRequest(t, requests); got != transport {
			t.Fatalf("upstream saw %q, want %q", got, transport)
		}
	}
	closed := make(chan struct{})
	go func() {
		server.Close()
		close(closed)
	}()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Fatal("DNS server waited for stalled clients or upstreams on close")
	}
	_ = idle.SetReadDeadline(time.Now().Add(time.Second))
	_, err = idle.Read(make([]byte, 1))
	if timeout, ok := err.(net.Error); err == nil || (ok && timeout.Timeout()) {
		t.Fatalf("idle TCP connection was not closed: %v", err)
	}
	rebuilt, err := Start(address, path, nil)
	if err != nil {
		t.Fatalf("DNS ports were not released: %v", err)
	}
	rebuilt.Close()
}

func waitRequest(t *testing.T, requests <-chan string) string {
	t.Helper()
	select {
	case request := <-requests:
		return request
	case <-time.After(time.Second):
		t.Fatal("query never reached the stalled upstream")
		return ""
	}
}

func ptrAliases(t *testing.T, count int) ([]byte, []string) {
	t.Helper()
	label := strings.Repeat("a", 60)
	tail := strings.Repeat("."+label, 3)
	names := make([]string, 0, count)
	records := make(map[string][]string, count)
	for i := range count {
		name := fmt.Sprintf("%s%03d%s", label, i, tail)
		names = append(names, name)
		records[name] = []string{"192.0.2.20"}
	}
	built, err := json.Marshal(map[string]any{"version": 1, "records": records})
	if err != nil {
		t.Fatal(err)
	}
	return built, names
}

type forwarded struct {
	packet    []byte
	transport string
}

func assertForwarded(t *testing.T, calls <-chan forwarded, transport string, packet []byte) {
	t.Helper()
	select {
	case call := <-calls:
		if call.transport != transport || !bytes.Equal(call.packet, packet) {
			t.Fatalf("forwarded %s %x; want unchanged %s %x", call.transport, call.packet, transport, packet)
		}
	case <-time.After(time.Second):
		t.Fatal("did not reach the explicit upstream")
	}
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

func startResolver(t *testing.T, path string, upstreams ...netip.AddrPort) string {
	t.Helper()
	server, err := Start(netip.MustParseAddrPort("127.0.0.1:0"), path, upstreams)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(server.Close)
	return server.tcp.Addr().String()
}

func startFixture(t *testing.T, answer func([]byte, string) []byte) string {
	t.Helper()
	tcp, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tcp.Close() })
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { udp.Close() })
	go func() {
		var packet [maxUDPMessage]byte
		for {
			size, addr, err := udp.ReadFrom(packet[:])
			if err != nil {
				return
			}
			if response := answer(slices.Clone(packet[:size]), "udp"); response != nil {
				_, _ = udp.WriteTo(response, addr)
			}
		}
	}()
	go func() {
		for {
			conn, err := tcp.Accept()
			if err != nil {
				return
			}
			_ = conn.SetDeadline(time.Now().Add(time.Second))
			if packet, err := readTCP(conn, maxUDPMessage); err == nil {
				if response := answer(packet, "tcp"); response != nil {
					_ = writeTCP(conn, response)
				}
			}
			conn.Close()
		}
	}()
	return tcp.Addr().String()
}

func exchange(t *testing.T, address, transport string, packet []byte) []byte {
	t.Helper()
	response, err := forward(t.Context(), packet, netip.MustParseAddrPort(address), transport)
	if err != nil {
		t.Fatal(err)
	}
	return response
}

func testQuery(name string, kind uint16) []byte {
	packet := make([]byte, dnsHeader)
	binary.BigEndian.PutUint16(packet, 0x1234)
	packet[2] = 1 // Recursion desired.
	packet[5] = 1
	for label := range strings.SplitSeq(name, ".") {
		packet = append(packet, byte(len(label)))
		packet = append(packet, label...)
	}
	packet = append(packet, 0)
	packet = binary.BigEndian.AppendUint16(packet, kind)
	return binary.BigEndian.AppendUint16(packet, classIN)
}

func answerData(t *testing.T, query, reply []byte) []string {
	t.Helper()
	q, ok := parseQuestion(query)
	if !ok || len(reply) < q.end {
		t.Fatalf("short response: %x", reply)
	}
	if !bytes.Equal(query[dnsHeader:q.end], reply[dnsHeader:q.end]) {
		t.Fatal("response changed the question")
	}
	if rcode := reply[3] & 15; rcode != 0 {
		t.Fatalf("expected successful answer, got rcode %d", rcode)
	}
	count := binary.BigEndian.Uint16(reply[6:8])
	data := make([]string, 0, count)
	offset := q.end
	for range count {
		if offset+12 > len(reply) {
			t.Fatal("short answer record")
		}
		record := reply[offset:]
		if record[0] != 0xc0 || record[1] != dnsHeader ||
			binary.BigEndian.Uint16(record[2:4]) != q.kind ||
			binary.BigEndian.Uint16(record[4:6]) != classIN ||
			binary.BigEndian.Uint32(record[6:10]) != 600 {
			t.Fatalf("unexpected answer header: %x", record[:12])
		}
		size := int(binary.BigEndian.Uint16(record[10:12]))
		offset += 12
		if offset+size > len(reply) {
			t.Fatal("short record data")
		}
		value := reply[offset : offset+size]
		offset += size
		if q.kind == recordPTR {
			data = append(data, string(value))
		} else {
			addr, valid := netip.AddrFromSlice(value)
			if !valid {
				t.Fatalf("invalid address: %x", value)
			}
			data = append(data, addr.String())
		}
	}
	if offset != len(reply) {
		t.Fatal("unexpected extra response data")
	}
	return data
}

func decodeTestName(t *testing.T, data string) string {
	t.Helper()
	var parts []string
	for len(data) > 1 {
		size := int(data[0])
		if size == 0 || size >= len(data) {
			t.Fatalf("invalid wire name: %x", data)
		}
		parts = append(parts, data[1:1+size])
		data = data[1+size:]
	}
	if data != "\x00" {
		t.Fatal("unterminated wire name")
	}
	return strings.Join(parts, ".")
}

func assertRecords(t *testing.T, got, want []string) {
	t.Helper()
	slices.Sort(got)
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("records %v ; want %v", got, want)
	}
}
