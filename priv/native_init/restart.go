package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

const (
	restartInitialDelay = 100 * time.Millisecond
	restartMaximumDelay = time.Minute
	restartResetAfter   = 10 * time.Second
)

type restartSpec struct {
	Name              json.RawMessage `json:"name"`
	MaximumRetryCount json.RawMessage `json:"maximum_retry_count"`
}

type restartPolicy struct {
	name string
	max  uint32
}

func parseRestart(data []byte) (restartPolicy, error) {
	var wire restartSpec
	if bytes.Equal(bytes.TrimSpace(data), []byte("null")) {
		return restartPolicy{}, errors.New("restart must be an object")
	}
	if err := decodeStrict(data, &wire); err != nil {
		return restartPolicy{}, err
	}

	var name string
	if wire.Name != nil {
		if bytes.Equal(wire.Name, []byte("null")) {
			return restartPolicy{}, errors.New("name cannot be null")
		}
		if err := json.Unmarshal(wire.Name, &name); err != nil {
			return restartPolicy{}, fmt.Errorf("name: %w", err)
		}
	}
	var max uint32
	if wire.MaximumRetryCount != nil {
		if bytes.Equal(wire.MaximumRetryCount, []byte("null")) {
			return restartPolicy{}, errors.New("maximum_retry_count cannot be null")
		}
		if err := json.Unmarshal(wire.MaximumRetryCount, &max); err != nil {
			return restartPolicy{}, fmt.Errorf("maximum_retry_count: %w", err)
		}
	}
	switch name {
	case "", "no", "always", "unless-stopped":
		if max != 0 {
			return restartPolicy{}, errors.New("maximum_retry_count requires on-failure")
		}
	case "on-failure":
	default:
		return restartPolicy{}, fmt.Errorf("unsupported restart policy %q", name)
	}
	return restartPolicy{name: name, max: max}, nil
}

type restartManager struct {
	policy restartPolicy
	count  uint32
	delay  time.Duration
}

func (policy restartPolicy) enabled() bool {
	return policy.name != "" && policy.name != "no"
}

func (manager *restartManager) next(code int, duration time.Duration, cancelled, manuallyStopped bool) time.Duration {
	if cancelled || !manager.policy.enabled() || manager.count == ^uint32(0) {
		return 0
	}
	switch manager.policy.name {
	case "unless-stopped":
		if manuallyStopped {
			return 0
		}
	case "on-failure":
		if code == 0 || (manager.policy.max > 0 && manager.count >= manager.policy.max) {
			return 0
		}
	}
	if manager.delay == 0 || duration >= restartResetAfter {
		manager.delay = restartInitialDelay
	} else {
		manager.delay = min(2*manager.delay, restartMaximumDelay)
	}
	manager.count++
	return manager.delay
}
