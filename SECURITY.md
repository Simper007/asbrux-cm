# Security Policy

## Supported Versions

| Version | Supported          |
| ------- | ------------------ |
| 1.0.x   | :white_check_mark: |
| < 1.0   | :x:                |

Only the latest 1.0 release line receives security fixes. Please upgrade to
the newest release (the [releases page](https://github.com/Simper007/asbrux-cm/releases))
before reporting an issue; older packages are not patched.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Use GitHub's private vulnerability reporting:
<https://github.com/Simper007/asbrux-cm/security/advisories/new>

The GitVerse mirror (https://gitverse.ru/simper/asbrux-cm) does not provide
private security reporting — please report on GitHub even if you found the
issue while using a package from the mirror.

Include, if possible:

- the type of issue (e.g. credential exposure, command injection, configuration
  handling);
- the affected versions (package version, distribution);
- steps to reproduce or a proof of concept;
- the potential impact;
- any suggested fix (optional).

## What to Expect

- This is a small volunteer-maintained project: acknowledgment is best effort,
  typically within a week.
- We will confirm the issue, assess its impact, and work on a fix — in a
  private branch or fork where possible.
- Fixes are published in a new release. The security advisory may credit you
  unless you prefer to stay anonymous.
- We ask for coordinated disclosure: please give us a reasonable window (90
  days is a common default) before publishing details.

## Scope

In scope:

- the AsbruX Connection Manager application and its libraries;
- the official packages (DEB, RPM, ALT Linux RPM, AppImage) built from this
  repository;
- configuration handling and local credential storage.

Out of scope:

- vulnerabilities in the original Ásbrú Connection Manager — please report
  those to the [upstream project](https://github.com/asbru-cm/asbru-cm);
- vulnerabilities in third-party services, protocols, or the remote hosts you
  connect to;
- issues that require a compromised local account or physical access to an
  unlocked session.
