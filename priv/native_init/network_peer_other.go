//go:build !linux || (!amd64 && !arm64)

package main

import (
	"errors"
	"net"
)

func authorizeNetworkPeer(net.Conn) error {
	return errors.New("network peer authorization requires Linux on amd64 or arm64")
}
