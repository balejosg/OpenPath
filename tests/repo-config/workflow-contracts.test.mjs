// Compatibility barrel for workflow contract tests.
// Structured YAML assertions live in the thematic suites below, backed by
// tests/repo-config/helpers/workflow-yaml.mjs (see docs/contract-tests.md).
import './workflow-yaml-helper.test.mjs';
import './workflow-actions-security-contracts.test.mjs';
import './workflow-ci-contracts.test.mjs';
import './workflow-e2e-contracts.test.mjs';
import './workflow-firefox-deb-contracts.test.mjs';
import './workflow-release-promotion-contracts.test.mjs';
import './workflow-wedu-contracts.test.mjs';
