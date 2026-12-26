# Contributing

Thanks for your interest in improving AsbruX Connection Manager!

This repository is an independent fork maintained by Artem Naumov
([@Simper007](https://github.com/Simper007)). Bug reports and pull requests
specific to this fork are welcome in the
[issue tracker](https://github.com/Simper007/asbrux-cm/issues) — the issue
templates will help you start. For general feature requests that belong to the
original project, please consider contributing to
[Ásbrú Connection Manager](https://github.com/asbru-cm/asbru-cm) instead; see
the [Original project and fork](README.md#original-project-and-fork) section
of the README.

Please read and follow the [Code of Conduct](CODE_OF_CONDUCT.md) in all your
interactions with the project.

## Ways to contribute

- Report bugs and request features via
  [GitHub issues](https://github.com/Simper007/asbrux-cm/issues).
- Fix bugs or implement features via pull requests.
- Improve documentation and translations (`po/*.po`).
- Test releases on your distribution — Alt Linux, Debian/Ubuntu, Fedora and
  other targets are especially valuable.

## Contributor agreement (DCO)

This project uses the [Developer Certificate of Origin](https://developercertificate.org/)
(DCO) instead of a Contributor License Agreement. Every commit you submit must
carry a `Signed-off-by` line certifying the origin of your change:

```text
Signed-off-by: Random J Developer <random@developer.example.org>
```

The easiest way to add it is `git commit -s`. By signing off, you assert that
you have the right to submit the code under the project's
[GPLv3 license](LICENSE) — either as its original author or because it was
released to you under a compatible license — and that you are not aware of any
third-party claims (copyright, patent, trademark, or otherwise) on it.

## Setting up a development environment

- Install the runtime dependencies listed in the README for your distribution
  (Perl 5, GTK 3, VTE 2.91, and the connection-method packages you need).
- Run the app straight from a checkout: `./asbrux-cm`. The entry point adds
  `lib/` to `@INC` via `FindBin`, so no installation step is required.
- Use a separate configuration directory while testing:
  `ASBRU_CFG=$PWD/.cfg ./asbrux-cm`.

## Before you open a pull request

1. Test your change and the build process.
2. Run the library test suite: `prove -Ilib t/lib/*.pl`.
3. Syntax-check the entry point:
   `perl -Ilib -Ilib/ex -Ilib/edit -Ilib/method -c asbrux-cm`.
4. For GUI changes, run the shell tests under `t/gui/` against a real X
   display (a WSL Ubuntu instance with `DISPLAY=:0` works well). Tests must
   never launch real user-facing programs (browsers, editors, terminals) or
   attach to your real session bus — stub them instead.
5. Update `README.md` or `doc/` if you change interfaces, options, or
   user-visible behaviour.
6. Follow the [Coding Standard](CODING_STANDARD.md).

## Pull request process

1. Fork the repository on GitHub and create a focused topic branch.
2. Keep each pull request to one logical change.
3. Use a descriptive title, e.g. `Fix: RDP session drops on reconnect` or
   `Docs: clarify config directory migration`.
4. Explain what the change does and why in the description; link related
   issues.
5. Target the `master` branch on GitHub. The GitVerse repository
   (https://gitverse.ru/simper/asbrux-cm) is a mirror; GitHub is the source of
   truth, so please open pull requests there.
6. A maintainer will review your contribution, possibly ask for changes, and
   merge it once it is in good shape.

We follow [Semantic Versioning](https://semver.org/).

Found a security issue? Please do not use public issues — follow
[SECURITY.md](SECURITY.md) instead.
