//go:build linux

package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"
)

func activateNetwork(request controlRequest) error {
	prefix, err := activationCIDR(request)
	if err != nil {
		return err
	}
	iface, err := net.InterfaceByName(request.Interface)
	if err != nil {
		return fmt.Errorf("resolve secondary interface %s: %w", request.Interface, err)
	}
	addressed, err := checkActivationAddresses(iface.Index, prefix)
	if err != nil {
		return err
	}
	return applyNetworkActivation(iface, prefix, addressed, networkChange)
}

func applyNetworkActivation(
	iface *net.Interface,
	prefix netip.Prefix,
	addressed bool,
	change func(kind, flags uint16, payload []byte) error,
) error {
	up := iface.Flags&net.FlagUp != 0
	if up && addressed {
		return nil
	}

	if !addressed {
		err := change(syscall.RTM_NEWADDR, syscall.NLM_F_CREATE|syscall.NLM_F_EXCL, ipv4AddressPayload(iface.Index, prefix))
		if err != nil {
			return fmt.Errorf("assign IPv4 address to %s: %w", iface.Name, err)
		}
	}
	if !up {
		link := make([]byte, syscall.SizeofIfInfomsg)
		binary.NativeEndian.PutUint32(link[4:], uint32(iface.Index))
		binary.NativeEndian.PutUint32(link[8:], syscall.IFF_UP)
		binary.NativeEndian.PutUint32(link[12:], syscall.IFF_UP)
		if err := change(syscall.RTM_NEWLINK, 0, link); err != nil {
			if !addressed {
				// Roll back only the address this request inserted.
				err = errors.Join(err, change(syscall.RTM_DELADDR, 0, ipv4AddressPayload(iface.Index, prefix)))
			}
			return fmt.Errorf("bring up secondary interface %s: %w", iface.Name, err)
		}
	}
	return nil
}

type interfaceAddress struct {
	index  int
	name   string
	prefix netip.Prefix
}

func checkActivationAddresses(index int, requested netip.Prefix) (bool, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return false, err
	}
	var observed []interfaceAddress
	for _, iface := range interfaces {
		addresses, err := iface.Addrs()
		if err != nil {
			return false, err
		}
		for _, address := range addresses {
			prefix, err := netip.ParsePrefix(address.String())
			if err != nil {
				return false, fmt.Errorf("read address of %s: %w", iface.Name, err)
			}
			observed = append(observed, interfaceAddress{iface.Index, iface.Name, prefix})
		}
	}
	return activationAddressState(index, requested, observed)
}

func activationAddressState(index int, requested netip.Prefix, observed []interfaceAddress) (bool, error) {
	addressed := false
	for _, address := range observed {
		if !address.prefix.Addr().Is4() {
			continue
		}
		if address.index == index {
			if address.prefix != requested {
				return false, fmt.Errorf("conflicting IPv4 address %s on %s", address.prefix, address.name)
			}
			addressed = true
		} else if address.prefix.Overlaps(requested) {
			return false, fmt.Errorf("IPv4 address prefix overlaps %s on %s", address.prefix, address.name)
		}
	}
	return addressed, nil
}

func ipv4AddressPayload(index int, prefix netip.Prefix) []byte {
	const attributeSize = syscall.SizeofRtAttr + 4
	payload := make([]byte, syscall.SizeofIfAddrmsg+2*attributeSize)
	payload[0] = syscall.AF_INET
	payload[1] = byte(prefix.Bits())
	binary.NativeEndian.PutUint32(payload[4:], uint32(index))
	address := prefix.Addr().As4()
	for offset, attribute := range []uint16{syscall.IFA_LOCAL, syscall.IFA_ADDRESS} {
		start := syscall.SizeofIfAddrmsg + offset*attributeSize
		binary.NativeEndian.PutUint16(payload[start:], attributeSize)
		binary.NativeEndian.PutUint16(payload[start+2:], attribute)
		copy(payload[start+syscall.SizeofRtAttr:], address[:])
	}
	return payload
}

// networkChange sends one rtnetlink mutation and requires its kernel ACK.
// The socket is private to the request and subscribes to no multicast groups.
func networkChange(kind, flags uint16, payload []byte) error {
	fd, err := syscall.Socket(syscall.AF_NETLINK, syscall.SOCK_RAW|syscall.SOCK_CLOEXEC, syscall.NETLINK_ROUTE)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)
	timeout := syscall.Timeval{Sec: 1}
	for _, option := range []int{syscall.SO_SNDTIMEO, syscall.SO_RCVTIMEO} {
		if err := syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, option, &timeout); err != nil {
			return err
		}
	}

	const sequence = 1
	wire := make([]byte, syscall.NLMSG_HDRLEN+len(payload))
	binary.NativeEndian.PutUint32(wire, uint32(len(wire)))
	binary.NativeEndian.PutUint16(wire[4:], kind)
	binary.NativeEndian.PutUint16(wire[6:], flags|syscall.NLM_F_REQUEST|syscall.NLM_F_ACK)
	binary.NativeEndian.PutUint32(wire[8:], sequence)
	copy(wire[syscall.NLMSG_HDRLEN:], payload)
	if err := syscall.Sendto(fd, wire, 0, &syscall.SockaddrNetlink{Family: syscall.AF_NETLINK}); err != nil {
		return err
	}

	response := make([]byte, 4096)
	n, _, receivedFlags, sender, err := syscall.Recvmsg(fd, response, nil, 0)
	if err != nil {
		return err
	}
	kernel, ok := sender.(*syscall.SockaddrNetlink)
	if !ok || kernel.Pid != 0 || receivedFlags&syscall.MSG_TRUNC != 0 {
		return errors.New("invalid rtnetlink response")
	}
	messages, err := syscall.ParseNetlinkMessage(response[:n])
	if err != nil {
		return err
	}
	if len(messages) != 1 || messages[0].Header.Seq != sequence ||
		messages[0].Header.Type != syscall.NLMSG_ERROR || len(messages[0].Data) < 4 {
		return errors.New("missing rtnetlink acknowledgment")
	}
	if code := int32(binary.NativeEndian.Uint32(messages[0].Data)); code != 0 {
		return syscall.Errno(-code)
	}
	return nil
}
