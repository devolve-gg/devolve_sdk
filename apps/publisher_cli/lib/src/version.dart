import 'dart:ffi';
import 'dart:io';

// The packaging tool and tests check this against pubspec.yaml.
const cliVersion = '0.1.2';
const updateKey = String.fromEnvironment('DEVOLVE_UPDATE_ROOT_KEY');
const cliRevision = String.fromEnvironment(
  'DEVOLVE_REVISION',
  defaultValue: 'unknown',
);

const targets = [
  'darwin-arm64',
  'darwin-amd64',
  'linux-arm64',
  'linux-amd64',
  'windows-arm64',
  'windows-amd64',
];

String get cliTarget => switch (Abi.current()) {
  Abi.macosArm64 => 'darwin-arm64',
  Abi.macosX64 => 'darwin-amd64',
  Abi.linuxArm64 => 'linux-arm64',
  Abi.linuxX64 => 'linux-amd64',
  Abi.windowsArm64 => 'windows-arm64',
  Abi.windowsX64 => 'windows-amd64',
  final abi => abi.toString(),
};

Map<String, String> get versionInfo => {
  'version': cliVersion,
  'revision': cliRevision,
  'target': cliTarget,
  if (updateKey.isNotEmpty) 'updateKey': updateKey,
  'dart': Platform.version.split(' ').first,
};
