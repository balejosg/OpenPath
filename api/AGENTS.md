# API AGENTS.md

Express + tRPC API with PostgreSQL/Drizzle. Service-oriented architecture.

## Execution Boundary

```text
Routers / routes -> services -> storage helpers -> PostgreSQL
```

Source-of-truth files:

- `src/server.ts`: Express middleware and REST route mounting
- `src/routes/`: public REST surfaces
- `src/trpc/routers/index.ts`: current app router inventory
- `src/services/`: business logic and transaction boundaries
- `src/db/schema.ts`: schema shape

## Router And Procedure Guidance

The exact router list changes over time. Use `src/trpc/routers/index.ts` instead of relying on stale counts.

Current procedure types:

- `publicProcedure`: health, setup, and other unauthenticated flows
- `protectedProcedure`: authenticated user flows
- `adminProcedure`: admin-only flows
- `teacherProcedure`: teacher/admin classroom flows
- `sharedSecretProcedure`: machine-auth or shared-secret flows

## Conventions

- Keep routers thin; business logic belongs in services.
- Multi-write flows should use service-owned transaction boundaries.
- Use Zod validation from `@openpath/shared` at API boundaries.
- Use Winston-based logging, not `console.*`.
- Keep `.js` import extensions for NodeNext compatibility.

## Testing

Suite tiers:

- `npm test` (and `npm run test:unit`, which aliases it for Stryker compatibility) runs the fast 100% DB-free unit suite defined by `NAMED_TEST_SUITES.unit` in `scripts/test-suites.ts`. Root `test`/`test:local`/`test:api`, turbo caching, and the pre-push `verify:unit` lane all depend on its speed and zero-DB isolation.
- `npm run test:smoke:db` runs the PostgreSQL-backed HTTP/DB smoke suite (`NAMED_TEST_SUITES['smoke-db']`).
- `npm run test:all` runs every runnable `test:*` suite. Its command list is derived from `package.json` by `scripts/test-script-inventory.ts`, followed by a remainder lane for top-level test files no script references. New `test:*` scripts are picked up automatically; a script that must not run there needs an entry in `EXCLUDED_TEST_SCRIPTS` with a reason, otherwise `test:all` and the contract test fail loudly. `tests/test-script-coverage-contract.test.ts` fails, listing exact files, if any test file becomes unreachable. Per-command watchdog: `RUN_ALL_TIMEOUT_MS` (default 120000). Many suites expect the Docker test DB from the repo root `docker-compose.test.yml` (port 5433).
- `npm run test:coverage` is the CI coverage lane; it recursively discovers every `*.test.ts` file under `api/tests/` and provisions its own DB env.

Prefer existing scripts because they already provision an ephemeral loopback port and keep the Node test runner serial:

```bash
npm run test:auth --workspace=@openpath/api
npm run test:e2e --workspace=@openpath/api
npm run test:smoke:db --workspace=@openpath/api
npm run test:healthcheck --workspace=@openpath/api
npm run test:integration --workspace=@openpath/api
npm run test:api-tokens --workspace=@openpath/api
npm run test:machines --workspace=@openpath/api
npm run test:schedules --workspace=@openpath/api
npm run test:server --workspace=@openpath/api
npm run test:security --workspace=@openpath/api
npm run test:setup --workspace=@openpath/api
```

Single-file example:

```bash
cd api
npx tsx scripts/run-node-test-suite.ts tests/groups-auth.test.ts
```

To run one area, use the matching `test:*` script. The files each script covers are listed in `package.json` and `scripts/test-suites.ts`.

## Anti-Patterns

- direct DB queries in routers
- side effects inside transaction bodies
- missing Zod validation on request input/output boundaries
- `console.*` in production paths
