# Contributing to Devolve

Start with an issue for changes to the protocol or public APIs. For security concerns, use [private reporting](SECURITY.md).

Fork the repository, create a branch from `master`, and open a pull request with the change, the reason for it and the tests you ran. Include regression tests for bug fixes. Keep credentials, deployment configuration and personal data out of code, fixtures and logs.

Install Dart and Git. The multiplayer host also needs Rust and Cargo. The TypeScript generator uses Node.js and npm. From the repository root, run the dependency check and the tests for each package you changed. For example, to work on the publisher CLI, run

```sh
dart tool/check_dependencies.dart
cd apps/publisher_cli
dart pub get
dart analyze
dart test
```

The [README](README.md#developing--testing) lists other test commands. CI selects affected packages and their consumers. Signing credentials are unnecessary for development.

Contribute only code and assets you have permission to share under the [project license](LICENSE). Preserve third-party attribution and license files.
