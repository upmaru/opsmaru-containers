package dns

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"
)

const (
	maxFile  = 256 << 10
	maxNames = 512
)

type recordFile struct {
	path   string
	report func(error)

	mutex   sync.Mutex
	stamp   os.FileInfo
	current *recordSet
	failed  rejectedRecords
}

type rejectedRecords struct {
	stamp     os.FileInfo
	message   string
	unchanged bool
}

type recordSet struct {
	names   map[string][]netip.Addr
	reverse map[string][][]byte
}

// Reuse the current immutable record set until the file changes. A bad
// replacement cannot erase the last valid set. Comparing file identity
// detects a same-size atomic replacement even if timestamps are equal.
func (f *recordFile) reload() (*recordSet, error) {
	f.mutex.Lock()
	defer f.mutex.Unlock()

	info, err := os.Lstat(f.path)
	if err != nil {
		return f.reject(nil, err, false)
	}
	if sameVersion(info, f.stamp) {
		f.failed = rejectedRecords{}
		return f.current, nil
	}
	if f.failed.unchanged && sameVersion(info, f.failed.stamp) {
		return f.current, nil
	}

	file, err := os.OpenFile(f.path, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return f.reject(info, err, false)
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil {
		return f.reject(info, err, false)
	}
	if !opened.Mode().IsRegular() || opened.Size() > maxFile {
		return f.reject(opened, fmt.Errorf("DNS records must be a regular file no larger than %d bytes", maxFile), true)
	}
	data, err := io.ReadAll(io.LimitReader(file, maxFile+1))
	if err != nil {
		return f.reject(opened, err, false)
	}
	if len(data) > maxFile {
		return f.reject(opened, fmt.Errorf("DNS records exceed %d bytes", maxFile), true)
	}
	loaded, err := parseRecords(data)
	if err != nil {
		return f.reject(opened, err, true)
	}
	f.current, f.stamp = loaded, opened
	f.failed = rejectedRecords{}
	return loaded, nil
}

func (f *recordFile) reject(stamp os.FileInfo, err error, unchanged bool) (*recordSet, error) {
	message := err.Error()
	if f.current != nil && f.report != nil &&
		(message != f.failed.message || !sameVersion(stamp, f.failed.stamp)) {
		f.report(err)
	}
	f.failed = rejectedRecords{stamp: stamp, message: message, unchanged: unchanged}
	return f.current, err
}

func sameVersion(a, b os.FileInfo) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return os.SameFile(a, b) && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
}

func parseRecords(data []byte) (*recordSet, error) {
	var file struct {
		Version int                 `json:"version"`
		Records map[string][]string `json:"records"`
	}
	if err := json.Unmarshal(data, &file); err != nil {
		return nil, err
	}
	if file.Version != 1 || file.Records == nil || len(file.Records) > maxNames {
		return nil, fmt.Errorf("expected version 1 and a records object with at most %d names", maxNames)
	}
	loaded := &recordSet{names: make(map[string][]netip.Addr), reverse: make(map[string][][]byte)}
	for spelling, addresses := range file.Records {
		name := strings.ToLower(strings.TrimSuffix(spelling, "."))
		wire, err := encodeName(name)
		if err != nil {
			return nil, fmt.Errorf("record %q: %w", spelling, err)
		}
		if _, duplicate := loaded.names[name]; duplicate || len(addresses) == 0 {
			return nil, fmt.Errorf("record %q: duplicate name or invalid address count", spelling)
		}
		seen := make(map[netip.Addr]bool)
		replyA := dnsHeader + len(wire) + 4
		replyAAAA := replyA
		for _, address := range addresses {
			addr, err := netip.ParseAddr(address)
			if err != nil || addr.Zone() != "" {
				return nil, fmt.Errorf("record %q: invalid IP address", spelling)
			}
			addr = addr.Unmap()
			if !seen[addr] {
				seen[addr] = true
				if addr.Is4() {
					replyA += recordHeader + 4
				} else {
					replyAAAA += recordHeader + 16
				}
				if replyA > maxTCPMessage || replyAAAA > maxTCPMessage {
					return nil, fmt.Errorf("address response for %s exceeds the DNS TCP message limit", name)
				}
				loaded.names[name] = append(loaded.names[name], addr)
				reverse := reverseName(addr)
				loaded.reverse[reverse] = append(loaded.reverse[reverse], wire)
			}
		}
	}
	for reverse, names := range loaded.reverse {
		// The reverse question has a wire name and two 16-bit fields.
		size := dnsHeader + len(reverse) + 2 + 4
		for _, name := range names {
			size += recordHeader + len(name)
		}
		if size > maxTCPMessage {
			return nil, fmt.Errorf("PTR response for %s exceeds the DNS TCP message limit", reverse)
		}
	}
	return loaded, nil
}

func encodeName(name string) ([]byte, error) {
	if len(name) == 0 || len(name) > 253 {
		return nil, fmt.Errorf("invalid DNS name length")
	}
	var wire []byte
	for label := range strings.SplitSeq(name, ".") {
		if len(label) == 0 || len(label) > 63 {
			return nil, fmt.Errorf("invalid DNS label length")
		}
		for i := range len(label) {
			c := label[i]
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
				return nil, fmt.Errorf("invalid DNS label character")
			}
		}
		wire = append(wire, byte(len(label)))
		wire = append(wire, label...)
	}
	return append(wire, 0), nil
}

func reverseName(addr netip.Addr) string {
	if addr.Is4() {
		bytes := addr.As4()
		return fmt.Sprintf("%d.%d.%d.%d.in-addr.arpa", bytes[3], bytes[2], bytes[1], bytes[0])
	}
	bytes := addr.As16()
	encoded := hex.EncodeToString(bytes[:])
	var name strings.Builder
	for i := len(encoded) - 1; i >= 0; i-- {
		name.WriteByte(encoded[i])
		name.WriteByte('.')
	}
	name.WriteString("ip6.arpa")
	return name.String()
}

func (r *recordSet) lookup(q question) ([][]byte, bool) {
	if r == nil || q.class != classIN {
		return nil, false
	}
	switch q.kind {
	case recordPTR:
		names, found := r.reverse[q.name]
		// Only the answer order is shuffled. The record data stays immutable.
		return append([][]byte(nil), names...), found
	case recordA, recordAAAA:
		addresses, found := r.names[q.name]
		var data [][]byte
		for _, address := range addresses {
			if address.Is4() == (q.kind == recordA) {
				data = append(data, address.AsSlice())
			}
		}
		return data, found
	default:
		return nil, false
	}
}
