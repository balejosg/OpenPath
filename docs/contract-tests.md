# Source-Text Contract Tests

> Status: maintained
> Applies to: OpenPath repository
> Last verified: 2026-12-18
> Source of truth: `docs/contract-tests.md`
> This is a short guide, not a per-file inventory. Search the tests directly
> with `rg -n '<file-or-symbol>' tests/ windows/tests/` before renaming files,
> functions, workflow jobs, steps, or export lists.

## What is a source-text contract test?

A source-text contract test opens a file with `readFileSync`, `Get-Content -Raw`,
or a bats `grep`, and then asserts that specific strings are present or absent in
that file. It does not execute the guarded code. It enforces structural
invariants such as function names, workflow job/step names, literal script
paths, ordered calls, or forbidden patterns.

Prefer structured parsing over raw text whenever the guarded file is YAML, JSON,
or PowerShell:

- YAML: `tests/repo-config/helpers/workflow-yaml.mjs` (`readWorkflow`,
  `readAction`, `readYamlFile`).
- JSON: `readJson` in `tests/repo-config/support.mjs`.
- PowerShell: `windows/tests/AstContractHelpers.psm1` for AST-based checks.

## Before renaming or editing a guarded file

1. Run `rg -n '<file-or-symbol>' tests/ windows/tests/` to find literal needles.
2. Run the focused test suite (or `npm run test:repo-config` for repo-config
   suites) before committing.
3. If a rename affects a deliberate raw-text pin listed below, update the pin
   and the source in the same change.

## The comment trap

A comment or help text that contains a function name literally can satisfy or
break a raw-text needle assertion just as well as the real implementation. If
you add `# calls Foo-Bar internally` to a file, a needle checking for `Foo-Bar`
passes even if the real function was renamed. Prefer AST or structured checks,
which ignore comments and string literals.

## Deliberate raw-text contracts

These contracts intentionally pin raw bytes or documentation text and must not
be weakened or replaced without explicit approval:

| Guarded source                              | Test location                                                                                        | Reason                                                                                |
| ------------------------------------------- | ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------- |
| `windows/scripts/OpenPath-NativeHost.ps1`   | `windows/tests/Windows.Browser.NativeHost.Tests.ps1` and `tests/windows-e2e.bats`                    | `deliberate(native-host-byte-pin)`: staged native-host support library byte stability |
| `windows/scripts/Recover-CaptivePortal.ps1` | `tests/wedu-captive-portal-harness-contract.test.mjs` and `windows/tests/Windows.Watchdog.Tests.ps1` | `deliberate(wedu-patch-anchor)`: WEDU text-patch anchors                              |
| `windows/lib/internal/Common.Integrity.ps1` | `windows/tests/*.Tests.ps1`                                                                          | `deliberate(integrity-baseline)`: hand-maintained SYSTEM integrity list               |
| Extension id sites                          | `tests/repo-config/extension-id-contracts.test.mjs`                                                  | `deliberate(security-boundary)`: stable Firefox extension id inventory                |
| OSS source directories                      | `tests/repo-config/oss-boundary-contracts.test.mjs`                                                  | `deliberate(security-boundary)`: OpenPath independence from wrappers                  |
| Windows ASCII-safe files                    | `tests/windows-e2e.bats`                                                                             | `deliberate(ascii-only-guard)`: ASCII-only Windows script guard                       |
| `windows/scripts/*.ps1` culture parsing     | `scripts/check-ps-datetime-culture.mjs`                                                              | `deliberate(security-boundary)`: ISO-8601 culture trap                                |
| UI attribute and manifest pins              | `no-hardcoded-ui-attrs.test.ts`, `manifest-policy.test.ts`                                           | `deliberate(security-boundary)`: extension policy invariants                          |
| YAML comment documentation assertions       | `tests/repo-config/workflow-ci-contracts.test.mjs`                                                   | `deliberate(yaml-comment-doc)`: if retained, pins documentation comments              |

## Marking a new deliberate raw-text contract

Annotate a comment immediately above the raw read or test block:

```text
# @source-text-contract: deliberate(<reason>)
```

Use a non-empty reason (for example `native-host-byte-pin` or
`wedu-patch-anchor`). The repository ratchet rejects new unmarked raw
source-text reads and prevents increasing existing per-file baselines.
