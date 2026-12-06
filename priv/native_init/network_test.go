package main

import (
	"net"
	"net/netip"
	"strings"
	"testing"
)

func TestNetworkActivationRequiresUnixPeer(t *testing.T) {
	peer, client := net.Pipe()
	defer peer.Close()
	defer client.Close()
	calls := make(chan controlCall, 1)
	response := dispatchControl(peer, calls, controlRequest{
		Op: "network-activate", Interface: "eth1", CIDR: "192.0.2.17/24",
	})
	if response.OK || response.Error == "" || len(calls) != 0 {
		t.Fatalf("unauthorized request reached init: %+v", response)
	}
}

func TestActivationCIDR(t *testing.T) {
	prefix, err := activationCIDR(controlRequest{Interface: "eth10", CIDR: "192.0.2.17/24"})
	if err != nil || prefix != netip.MustParsePrefix("192.0.2.17/24") {
		t.Fatalf("activationCIDR returned %v, %v", prefix, err)
	}

	cases := []struct {
		name, iface, cidr, errorText string
	}{
		{"primary", "eth0", "192.0.2.17/24", "secondary interface"},
		{"loopback interface", "lo", "192.0.2.17/24", "secondary interface"},
		{"noncanonical interface", "eth01", "192.0.2.17/24", "secondary interface"},
		{"alphabetic suffix", "eth1a", "192.0.2.17/24", "secondary interface"},
		{"overlong interface", "eth1234567890001", "192.0.2.17/24", "secondary interface"},
		{"no prefix", "eth1", "192.0.2.17", "IPv4"},
		{"default route", "eth1", "192.0.2.17/0", "IPv4"},
		{"loopback address", "eth1", "127.0.0.2/24", "IPv4"},
		{"IPv6", "eth1", "2001:db8::2/64", "IPv4"},
		{"multicast", "eth1", "239.1.1.1/24", "IPv4"},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			// Validate through the foreground shim's handler, even for a
			// caller that bypasses the CLI's argument checks.
			response := control(&child{}, Spec{}, controlRequest{
				Op: "network-activate", Interface: test.iface, CIDR: test.cidr,
			}, nil)
			if response.OK || !strings.Contains(response.Error, test.errorText) {
				t.Fatalf("unexpected response: %+v", response)
			}
		})
	}
}
