//go:build !linux

package main

import "errors"

func activateNetwork(request controlRequest) error {
	if _, err := activationCIDR(request); err != nil {
		return err
	}
	return errors.New("network activation requires Linux")
}
