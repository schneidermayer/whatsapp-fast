# wahtsapp-lite

Use Hannes Schneidermayer for user-controlled authorship.

## Testing

Run the offline Swift and Go tests with `make test` during development.

Only run end-to-end (E2E) tests and native macOS UI tests in these cases:

1. Hannes explicitly asks for them.
2. You are preparing a release.
3. You select individual tests that cover features changed in the current work.

For case 3, run only the relevant named cases. Do not run entire suites for routine changes. Keep both suites out of default test targets and routine CI. The test selectors and requirements are in README.md.

Use synthetic conversations and isolated temporary device storage. Do not pair a personal account or send real messages or calls as part of the automated suites.

## Completion and versioning

Always commit and push when you finish a task.

If you changed code, build the app from the new commit.
Quit any running instance, replace the app in `~/Applications`,
and launch it from there.

Use Git to set the version at build time.
Format it as `<latest release tag>-<commits since that tag>`.
For example, 25 commits after 1.0 gives 1.0-25.

Change `Quit <app name>` to `Quit <app name> <version>`.
For example, `Quit BestApp 1.0-25`.
