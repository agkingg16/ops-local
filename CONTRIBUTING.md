# Contributing to Ops Local

Start with an Apple silicon Mac running macOS 14 or newer and a current Xcode macOS SDK.

1. Run `./scripts/preflight.sh` from the project root.
2. Reproduce the issue with synthetic inputs or a disposable profile.
3. Add a regression test and run `./scripts/test.sh`.
4. For packaging changes, run `python3 -B Tests/PreviewVerifierChecks.py`. From a clean Git commit, run `./scripts/source.sh` and `./scripts/verify-clean.sh --source-zip` to test the extracted ZIP in a disposable home.

## Review checklist

- Keep hardware monitoring offline and AI integrations optional.
- Test missing sensors and stale readings separately from zero values.
- Keep history, settings and tool selections scoped to the active profile.
- Use fake tools for provider tests. Never include personal chats or account files.
- Check keyboard navigation, small window widths, accessibility labels and both appearances.

In a pull request, describe what changed, how you checked it and which hardware or provider behavior remains unverified. Use synthetic readings for screenshots.

See [Privacy](PRIVACY.md), [Security](SECURITY.md) and the [MIT license](LICENSE).
