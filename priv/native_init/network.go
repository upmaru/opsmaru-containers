package main

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"strings"
)

func activationCIDR(request controlRequest) (netip.Prefix, error) {
	if request.Signal != "" || request.Timeout != nil {
		return netip.Prefix{}, errors.New("network activation accepts only an interface and an IPv4 prefix")
	}
	index, found := strings.CutPrefix(request.Interface, "eth")
	if !found || index == "" || index[0] == '0' || len(request.Interface) > 15 {
		return netip.Prefix{}, errors.New("network activation requires a secondary interface named eth1 or higher")
	}
	for _, digit := range index {
		if digit < '0' || digit > '9' {
			return netip.Prefix{}, errors.New("network activation requires a secondary interface named eth1 or higher")
		}
	}
	prefix, err := netip.ParsePrefix(request.CIDR)
	if err != nil || !prefix.Addr().Is4() || !prefix.Addr().IsGlobalUnicast() || prefix.Bits() == 0 {
		return netip.Prefix{}, errors.New("network activation requires a unicast IPv4 address with a non-default prefix")
	}
	return prefix, nil
}

func runNetworkActivate(paths Paths, args []string) int {
	if len(args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: init network-activate INTERFACE IPv4/PREFIX")
		return 2
	}
	request := controlRequest{Op: "network-activate", Interface: args[0], CIDR: args[1]}
	if _, err := activationCIDR(request); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if err := callControl(paths.Control, request); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}
