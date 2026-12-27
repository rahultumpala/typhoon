# Roadmap

Typhoon is a functional load-test framework today: a scenario/step/session/replay
engine with a Mix entry point, multi-phase load profiles, and per-step/scenario
metrics. This roadmap tracks features worth implementing immediately and also lists some nice-to-have items.

---

## Items

- **[core] Run-time config overrides.** Add `--vus`/`--duration`/`--ramp`/target
  flags to `mix typhoon.run`; config is compile-time only today.
- **[core] Supervision tree.** Put users and the orchestrator under a supervisor
  so a crash doesn't silently take the run down.
- **[core] End-to-end test of the public API.** Assertion-backed test of the full
  `use Typhoon` macro path, not just internals.
- **[nice] Distributed generation.** Multi-node BEAM load generation for scale
  beyond a single machine.
- **[nice] Connection pooling.** Add a default way of running HTTP load tests with
  support for connection pooling.

## Revisit later

Other `[nice]` items (metrics streaming/thresholds, response checks, scenario composition, dry-run, docs) are
parked — worth reconsidering once the core items above are implemented.

## Not planned — by design

- **[by design] No built-in client layer.** A step is just a function, so users
  drive any protocol with their own client; connection pooling is user-owned too.
