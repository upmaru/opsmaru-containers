//go:build linux

package main

import (
	"bytes"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"syscall"
	"testing"
)

func TestActivationAddressState(t *testing.T) {
	request := netip.MustParsePrefix("192.0.2.7/24")
	cases := []struct {
		name, existing, errorText string
		index                     int
		addressed                 bool
	}{
		{name: "different network", existing: "192.168.0.7/24", index: 2},
		{name: "link-local IPv6", existing: "fe80::7/64", index: 1},
		{name: "exact repeat", existing: request.String(), index: 1, addressed: true},
		{name: "conflicting address", existing: "192.0.2.8/24", index: 1, errorText: "conflicting"},
		{name: "conflicting prefix", existing: "192.0.2.7/25", index: 1, errorText: "conflicting"},
		{name: "overlapping network", existing: "192.0.2.8/25", index: 2, errorText: "overlaps"},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			addressed, err := activationAddressState(1, request, []interfaceAddress{
				{index: test.index, name: "existing", prefix: netip.MustParsePrefix(test.existing)},
			})
			if addressed != test.addressed || (err == nil) != (test.errorText == "") ||
				(err != nil && !strings.Contains(err.Error(), test.errorText)) {
				t.Fatalf("addressed = %t, error = %v", addressed, err)
			}
		})
	}
}

func TestApplyNetworkActivation(t *testing.T) {
	request := netip.MustParsePrefix("192.0.2.7/24")
	rejected := errors.New("kernel rejected the step")
	cases := []struct {
		name          string
		up, addressed bool
		fail          uint16
		operations    []uint16
	}{
		{name: "new interface", operations: []uint16{syscall.RTM_NEWADDR, syscall.RTM_NEWLINK}},
		{name: "exact repeat", up: true, addressed: true},
		{name: "assignment refused", fail: syscall.RTM_NEWADDR, operations: []uint16{syscall.RTM_NEWADDR}},
		{name: "link refused after assignment", fail: syscall.RTM_NEWLINK, operations: []uint16{syscall.RTM_NEWADDR, syscall.RTM_NEWLINK, syscall.RTM_DELADDR}},
		{name: "link refused with existing address", addressed: true, fail: syscall.RTM_NEWLINK, operations: []uint16{syscall.RTM_NEWLINK}},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			iface := &net.Interface{Index: 12, Name: "eth1"}
			if test.up {
				iface.Flags = net.FlagUp
			}
			var observed []uint16
			var inserted []byte
			err := applyNetworkActivation(iface, request, test.addressed, func(kind, flags uint16, payload []byte) error {
				observed = append(observed, kind)
				switch kind {
				case syscall.RTM_NEWADDR:
					if flags != syscall.NLM_F_CREATE|syscall.NLM_F_EXCL {
						t.Fatalf("assignment flags = %d", flags)
					}
					inserted = payload
				case syscall.RTM_DELADDR:
					if inserted == nil || !bytes.Equal(inserted, payload) {
						t.Fatalf("rollback did not target exactly the inserted address")
					}
				}
				if kind == test.fail {
					return rejected
				}
				return nil
			})
			if !slices.Equal(observed, test.operations) || (test.fail != 0 && !errors.Is(err, rejected)) ||
				(test.fail == 0 && err != nil) {
				t.Fatalf("operations = %v, error = %v", observed, err)
			}
		})
	}
}
