# Tasks

## 1. Library support

- [x] 1.1 Add target-aware standalone placement and independent proxy authorization. Reuse the existing native create and start path, and verify that passive and Compose targets preserve their behavior.
- [x] 1.2 Add host-invoked publication inventory from the qualified project's active owned proxy devices. Verify fixed and allocated ports, lifecycle removal, and refused drift with normal library fixtures.
- [x] 1.3 Document the embedding contract and run the canonical fixture and strict OpenSpec checks.
  - The canonical check passed with four simultaneous ExUnit cases. It ran
    529 Elixir tests with zero failures and two skips, validated all seven
    OpenSpec changes, and passed the bridge, init, DNS and 13 Node fixtures.

## 2. Macus acceptance

- [ ] 2.1 After host forwarding integration, use a disposable exOS instance to prove that a real standalone published PostgreSQL container remains an Incus OCI workload and resolves a query through macOS localhost. Verify listener removal and scoped cleanup.
