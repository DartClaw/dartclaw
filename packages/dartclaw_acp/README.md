# dartclaw_acp

Agent Client Protocol (ACP) support for the DartClaw agent runtime — the
`AcpHarness` and its stdio JSON-RPC client, the protocol adapter, the
reverse-call handlers, the `harness.acp.*` config section,
and the `HarnessRegistrar` that composes all of it into a runtime.

ACP agents are third-party binaries that run unguarded on the host. DartClaw
drives them over stdio JSON-RPC, checks the reverse calls they choose to send
with the guard chain, and presents them only
the API key their own registration names — never a DartClaw-managed provider
credential.

> **Status: Pre-1.0**. The ACP contract is experimental and may change.

## Installation

```yaml
dependencies:
  dartclaw_acp:
    path: ../dartclaw_acp
```

## Composing it

The runtime never names this package. A host that wants ACP passes the
registrar when it builds the runtime, and primes the config section on every
production load:

```dart
final config = loadCliConfig(configPath: path);
acpConfigFor(config);
config.harness.assertSectionsHandled(const {'acp'});

final runtime = await DartclawRuntime.build(config, harnessRegistrars: [AcpHarnessRegistrar()]);
```

A host that composes no registrar parses no `harness.acp` section and registers
no ACP provider; `assertSectionsHandled` refuses a config carrying one rather
than dropping it silently.

## Deliberate postures

- **Host-only, acknowledged.** No ACP container combination has
  provider-credential or host-capability mediation, and guards see only the
  reverse calls an agent sends. `AcpHarnessRegistrar` therefore refuses startup
  unless each registration sets `runs_unguarded_on_host: true`.
- **Credential isolation.** `harness.acp.agents.<id>.credential` names a
  `credentials.<name>` API-key entry and is the only credential an ACP agent is
  presented. No subscription credential is ever forwarded.

## License

MIT
