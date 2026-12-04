# Contributing to Charge
Thanks for taking the time to help. Bug reports, fixes and small improvements are all welcome.

## Reporting a bug
Open an issue with the **Bug report** template. Include your Mac model, your macOS version and output of `Charge.app/Contents/MacOS/Charge status`. For security problems, follow [SECURITY.md](SECURITY.md) instead of opening a public issue.

## Making a change
1. Fork the repository and create a branch from `main` (`fix/short-description` or `feat/short-description`).
2. Build and run it locally with `./build.sh`, and check the behaviour you changed by hand.
3. Keep pull requests small and focused on one thing. Match the existing style (Swift, C and Objective-C; see `.editorconfig`).
4. Update the README if you change behaviour, settings or commands, and add a line under **Unreleased** in [CHANGELOG.md](CHANGELOG.md).
5. Write commit messages in the imperative mood ("Add heat protection", not "Added").

## Code of conduct
Be respectful and constructive. Harassment or personal attacks are not tolerated, and maintainers may remove comments or contributors that break this rule.
