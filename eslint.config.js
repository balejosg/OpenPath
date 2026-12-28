import eslint from '@eslint/js';
import tseslint from 'typescript-eslint';
import noOnlyTests from 'eslint-plugin-no-only-tests';
import importX from 'eslint-plugin-import-x';
import globals from 'globals';

export default tseslint.config(
  {
    ignores: [
      '**/node_modules/**',
      '**/dist/**',
      '**/build/**',
      '**/coverage/**',
      '.worktrees/**',
      'api/tests/load/**',
      'eslint.config.js',
      '**/*.config.js',
      '**/*.config.ts',
      '**/*.config.mjs',
      '**/shared/tests/**',
      'react-spa/e2e/**',
      'tests/e2e/artifacts/**',
      'firefox-extension/blocked/**',
      'firefox-extension/xpi-signature-evidence.mjs',
      'tests/repo-config.test.mjs',
      'tests/generate-docker-manifests.test.mjs',
      'tests/selenium/**',
      'scripts/**',
    ],
  },
  eslint.configs.recommended,
  ...tseslint.configs.strictTypeChecked,
  ...tseslint.configs.stylisticTypeChecked,
  {
    languageOptions: {
      parserOptions: {
        projectService: true,
        tsconfigRootDir: import.meta.dirname,
      },
    },
    rules: {
      '@typescript-eslint/no-explicit-any': 'error',
      '@typescript-eslint/no-unused-vars': ['error', { argsIgnorePattern: '^_' }],
      '@typescript-eslint/no-non-null-assertion': 'error',
      '@typescript-eslint/no-confusing-void-expression': ['error', { ignoreArrowShorthand: true }],
      '@typescript-eslint/restrict-template-expressions': ['error', { allowNumber: true }],
      'no-console': 'off',
      semi: ['error', 'always'],
      quotes: ['error', 'single', { avoidEscape: true }],
    },
  },
  // Enforce centralized error reporting in SPA app code.
  {
    files: ['react-spa/src/**/*.{ts,tsx}'],
    rules: {
      'no-console': 'error',
    },
  },
  {
    files: ['react-spa/src/lib/reportError.ts'],
    rules: {
      'no-console': ['error', { allow: ['error'] }],
    },
  },
  // Guard against importing a runtime VALUE from the @openpath/shared barrel: it previously
  // pulled the whole shared package into the SPA bundle and regressed the e2e memory test
  // (react-spa/e2e/performance.spec.ts, "no memory leaks on navigation @performance @memory")
  // from ~21MB to ~50MB growth. The '@openpath/shared/schemas' subpath is just as heavy (zod plus
  // every shared schema; a single DEFAULT_APPROVAL_SCOPE value import regressed it ~17MB -> ~46MB).
  // `import type` and light subpath imports (e.g. '@openpath/shared/rules-validation') are
  // unaffected; tests may import the real values to assert local mirrors stay in sync.
  {
    files: ['react-spa/src/**/*.{ts,tsx}'],
    ignores: ['react-spa/src/**/__tests__/**', 'react-spa/src/**/*.test.{ts,tsx}'],
    rules: {
      '@typescript-eslint/no-restricted-imports': [
        'error',
        {
          paths: [
            {
              name: '@openpath/shared',
              allowTypeImports: true,
              message:
                "Importing a runtime value from the '@openpath/shared' barrel pulls the whole shared package into the SPA bundle. Use a subpath import instead (e.g. '@openpath/shared/rules-validation') or 'import type' if you only need types.",
            },
            {
              name: '@openpath/shared/schemas',
              allowTypeImports: true,
              message:
                "Importing a runtime value from '@openpath/shared/schemas' pulls zod and every shared schema into the SPA bundle. Use 'import type', or mirror the constant locally with a sync test (see react-spa/src/lib/approval-scope.ts).",
            },
          ],
        },
      ],
    },
  },
  // Import-cycle guard: error on runtime import cycles in SPA and extension.
  // Type-only imports (import type …) are automatically skipped by the rule.
  // Tolerated runtime cycles carry inline disable comments referencing AGENTS.md.
  {
    files: ['react-spa/src/**/*.{ts,tsx}', 'firefox-extension/src/**/*.{ts,tsx}'],
    plugins: {
      'import-x': importX,
    },
    settings: {
      'import-x/extensions': ['.ts', '.tsx', '.js', '.jsx'],
      'import-x/parsers': {
        '@typescript-eslint/parser': ['.ts', '.tsx'],
      },
      'import-x/resolver': {
        node: {
          extensions: ['.ts', '.tsx', '.js', '.jsx'],
        },
      },
    },
    rules: {
      'import-x/no-cycle': ['error', { maxDepth: 6 }],
    },
  },
  {
    files: ['tests/**/*.mjs', 'tests/**/*.d.mts'],
    ...tseslint.configs.disableTypeChecked,
  },
  // Node test scripts run on the Node runtime: declare its globals (URL, process, etc.) so
  // no-undef does not flag them. Kept as a separate block so it merges with (rather than
  // overwrites) the languageOptions that disableTypeChecked sets above.
  {
    files: ['tests/**/*.mjs'],
    languageOptions: {
      globals: {
        ...globals.node,
      },
    },
  },
  // Test anti-pattern rules for all test files
  {
    files: ['**/*.test.ts', '**/*.test.tsx', '**/*.spec.ts', '**/*.spec.tsx'],
    plugins: {
      'no-only-tests': noOnlyTests,
    },
    rules: {
      // Prevent .only() which would skip other tests
      'no-only-tests/no-only-tests': 'error',
      'no-console': 'off',
    },
  }
);
