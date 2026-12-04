# Security policy

## Supported versions
Only the latest release on `main` receives security fixes.

## Reporting a vulnerability
Please **do not** open a public issue. Report it privately through [GitHub's private vulnerability reporting](https://github.com/udayarora902/charge/security/advisories/new).

Include what you found, how to reproduce it and the impact you expect. You'll get an acknowledgement within 72 hours, and a fix or a mitigation plan as soon as the issue is confirmed. Reporters are credited in the release notes unless they prefer otherwise.

## Scope
The privileged helper (`helper.c`, `install-helper.sh`) runs as root, so issues that let another user or process control it, write arbitrary SMC keys or escalate privileges are in scope.
