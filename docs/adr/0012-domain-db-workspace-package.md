# ADR 0012: Domain Database Workspace Package (`@openpath/domain-db`)

**Status:** Accepted
**Date:** 2026-12-14
**Decision Makers:** OpenPath maintainers

## Context

The canonical Drizzle schema and database-oriented domain operations live in
`api/src/db/` and `api/src/lib/`. Other consumers that need the same persistence
logic cannot import `@openpath/api` because that package also pulls Express, tRPC,
the pool singleton, configuration, logging, password hashing, and HTTP surfaces.
Copying the schema or query logic into another codebase creates drift over time:
column definitions, unique-index conflict handling, and canonical ordering can
silently diverge.

`@openpath/shared` is not an appropriate home for database code. It is imported
by the browser SPA and browser extension, and adding `drizzle-orm` or database
helpers there would contaminate their bundles and make shared contracts depend on
server persistence details.

OpenPath needs a small, dependency-light package that owns the canonical Drizzle
schema and injectable persistence primitives without taking ownership of process
configuration, connection pools, transport, or event delivery.

## Decision

Create the internal workspace package `@openpath/domain-db` in `domain-db/` with
the following boundaries:

1. **Pure and injectable package.** Its runtime dependencies are `drizzle-orm`
   (same version range as the API workspace) and the pure
   `@openpath/shared/rules-validation` subpath (no imports; domain primitives must
   own rule value cleaning and validation so callers cannot forget it). Default
   IDs use `node:crypto` (`randomUUID`). It must not depend on the
   `@openpath/shared` barrel, `pg`, Express, tRPC, `winston`, `bcrypt`,
   `config.ts`, a pool or database singleton, or HTTP concerns.
2. **Canonical schema.** `domain-db/src/schema.ts` owns the Drizzle table
   definitions and inferred types. `@openpath/api` re-exports it through its
   existing schema module and points Drizzle Kit at the canonical source. The
   schema remains import-free of other workspace packages.
3. **Injected executor.** `domain-db/src/executor.ts` defines `DbExecutor` as
   the structural subset of a PostgreSQL Drizzle database containing `select`,
   `insert`, `update`, `delete`, and `execute`. Callers pass their own database
   instance or transaction handle; the package never imports a concrete client.
4. **Pure schedule-clock math.** `domain-db/src/schedule-clock.ts` owns
   timezone-aware wall-clock resolution and accepts an optional IANA timezone
   parameter. The API wrapper injects its configured timezone and preserves the
   existing exported function signatures.
5. **Domain persistence primitives.** `domain-db/src/machine-exemptions.ts`
   exports the first consolidated domain: pure constants, error and input types,
   time parsing and schedule-expiry helpers, upsert/query/delete primitives, and
   validated schedule and operational exemption commands. The primitives own the
   canonical conflict-reuse behavior (including `group_id` updates on reused
   rows) and the `desc(source), expires_at` ordering for active classroom lists.
   `domain-db/src/whitelist-rules.ts` exports the second consolidated domain
   (`whitelist_rules` and `whitelist_groups` timestamp touching): normalized and
   validated rule mutations, conflict-safe inserts, queries, bulk enabled/delete
   helpers returning affected groups, and group timestamp updates. Event
   publication remains with the caller and is not part of this package.
6. **Thin API wrappers.** Existing `@openpath/api` modules keep their exported
   signatures, bind the package primitives to the API `db` instance, and inject
   `config.scheduleTimeZone` where needed. The SPA and extension bundles do not
   import this package.

## Alternatives Considered

- **Keep schema and operations inside `@openpath/api`.** Rejected because
  importing the API package from another service drags in HTTP, tRPC,
  configuration, logging, and singleton connection state. Copying the code
  instead causes schema and behavior drift.
- **Place database helpers in `@openpath/shared`.** Rejected because the shared
  package crosses into browser bundles; pulling `drizzle-orm` or server
  persistence into the SPA or extension would increase bundle size and couple
  client contracts to PostgreSQL details.
- **Ship a package that owns its own pool and configuration.** Rejected because
  it duplicates connection lifecycle, makes tests require environment variables,
  and prevents callers from sharing transactions through their existing
  `DbExecutor`.

## Consequences

### Positive

- One canonical schema and one implementation of machine-exemption persistence
  are reused across processes through their own executor and event publisher.
- The package is trivial to test without a live database or process
  configuration because all persistence functions accept `DbExecutor`.
- Browser-facing bundles remain free of database dependencies.
- Docker manifests, workspace tooling, test-file enforcement, and coverage
  routing include the package explicitly, so adding future domains follows the
  same mechanical path.

### Negative

- Workspace tooling, Dockerfiles, manifests, and CI coverage configuration must
  list the package and keep its build order before `@openpath/api`.
- API wrappers remain as a compatibility layer until callers migrate to the
  package directly.

### Neutral

- Consolidating additional domain modules is incremental follow-up work; this
  decision establishes the boundary and proves it with `machine-exemptions`.
- Pure schedule math and schema ownership move together into `domain-db`
  because both must remain usable by any PostgreSQL-backed OpenPath process
  without importing the API application.
