import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:devolve_realtime/client.dart'
    show
        BodyControlKind,
        BodyMotion,
        BodyShapeKind,
        ColliderShapeKind,
        CollisionKind,
        KinematicCurve,
        KinematicMotionKind,
        PhysicsSceneSourceKind,
        WorldHosting,
        WorldStatus,
        WorldValue;

import '../../../tool/compile_js.dart';

const _worldEnums = <String, List<WorldValue>>{
  'WorldHosting': WorldHosting.values,
  'WorldStatus': WorldStatus.values,
  'BodyMotion': BodyMotion.values,
  'BodyControlKind': BodyControlKind.values,
  'BodyShapeKind': BodyShapeKind.values,
  'ColliderShapeKind': ColliderShapeKind.values,
  'CollisionKind': CollisionKind.values,
  'KinematicMotionKind': KinematicMotionKind.values,
  'KinematicCurve': KinematicCurve.values,
  'PhysicsSceneSourceKind': PhysicsSceneSourceKind.values,
};

/// Generate the npm entry points and declarations from the Dart interop
/// signatures. Unsupported signatures fail the build.
Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  final lib = Directory('${root.path}/lib');
  final units = [
    for (final file
        in lib
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      parseString(content: file.readAsStringSync(), path: file.path).unit,
  ];
  final declarations = StringBuffer('// Generated from lib/*.dart.\n\n');
  final exports = StringBuffer('const api = runtime.__devolveModule;\n');
  // String enums have both a runtime value for JS and a distinct TS type.
  for (final entry in _worldEnums.entries) {
    final name = entry.key;
    declarations.writeln('export enum $name {');
    exports.writeln('export const $name = Object.freeze({');
    for (final value in entry.value) {
      final member = value.name[0].toUpperCase() + value.name.substring(1);
      final wire = jsonEncode(value.wireValue);
      declarations.writeln('  $member = $wire,');
      exports.writeln('  $member: $wire,');
    }
    declarations.writeln('}\n');
    exports.writeln('});');
  }
  declarations.writeln('export type Vec3 = readonly [number, number, number];');
  declarations.writeln(
    'export type Quat = readonly [number, number, number, number];\n',
  );
  for (final declaration in units.expand((unit) => unit.declarations)) {
    switch (declaration) {
      case ClassDeclaration declaration
          when declaration.metadata.any((a) => a.name.name == 'JSExport'):
        final name = declaration.namePart.typeName.lexeme;
        final methods = _methods(declaration.body);
        if (name == '_Module') {
          for (final method in methods) {
            _export(method, declarations, exports);
          }
        } else if (!name.startsWith('_')) {
          _interface(
            declarations,
            name,
            methods,
            parents: [
              if (declaration.extendsClause case final parent?)
                parent.superclass.name.lexeme,
            ],
          );
        }
      case ExtensionTypeDeclaration declaration
          when !declaration.primaryConstructor.typeName.lexeme.startsWith('_'):
        _extension(declarations, declaration);
    }
  }

  await compileJsModule(
    root,
    'lib/api.dart',
    'index.js',
    exports: exports.toString(),
  );
  final build = Directory('${root.path}/build');
  await File(
    '${root.parent.parent.path}/LICENSE',
  ).copy('${build.path}/LICENSE');
  await File('${build.path}/index.d.ts').writeAsString(declarations.toString());
  final animation = '${lib.path}/animation';
  await compileJsModule(
    root,
    'lib/animation/entry.dart',
    'animation.js',
    exports: await File('$animation/exports.js').readAsString(),
  );
  await File('$animation/animation.d.ts').copy('${build.path}/animation.d.ts');
  final spec = Directory(
    '${root.parent.path}/devolve_animation/lib/src/spec',
  );
  final output = await Directory('${build.path}/spec').create(recursive: true);
  await for (final file in spec.list().where((e) => e is File)) {
    await (file as File).copy('${output.path}/${file.uri.pathSegments.last}');
  }
  if (args.contains('--with-source')) await _stageSource(root, build);
  for (final stale in const ['admin.js', 'admin.d.ts']) {
    final file = File('${build.path}/$stale');
    if (file.existsSync()) await file.delete();
  }
}

Future<void> _stageSource(Directory root, Directory build) async {
  final repository = root.parent.parent;
  final output = Directory('${build.path}/source');
  if (await output.exists()) await output.delete(recursive: true);

  Future<void> copy(String path) async {
    final input = File('${repository.path}/$path');
    final target = File('${output.path}/$path');
    await target.parent.create(recursive: true);
    await input.copy(target.path);
  }

  for (final package in [
    'devolve_atproto',
    'devolve_worlds',
    'devolve_realtime',
    'devolve_core',
    'devolve_animation',
    'devolve_typescript_sdk_generator',
  ]) {
    final relative = 'packages/$package';
    await copy('$relative/pubspec.yaml');
    if (package == 'devolve_core') {
      // The AppView used by checkout integration tests is not in this archive.
      final spec = File('${output.path}/$relative/pubspec.yaml');
      final text = await spec.readAsString();
      await spec.writeAsString(
        text.replaceFirst(
          RegExp(
            r'^  devolve_node:\r?\n    path: \.\./\.\./apps/appview\r?\n',
            multiLine: true,
          ),
          '',
        ),
      );
    }
    final lib = Directory('${repository.path}/$relative/lib');
    await for (final entry in lib.list(recursive: true, followLinks: false)) {
      if (entry is File &&
          (entry.path.endsWith('.dart') ||
              entry.path.contains('/lib/src/spec/') ||
              entry.path.contains('/lib/animation/'))) {
        await copy(entry.path.substring(repository.path.length + 1));
      }
    }
  }
  await copy('LICENSE');
  await copy('tool/compile_js.dart');
  await copy('packages/devolve_typescript_sdk_generator/tool/build.dart');
  await copy('packages/devolve_typescript_sdk_generator/pubspec.lock');
}

Iterable<ClassMember> _members(ClassBody body) =>
    body is BlockClassBody ? body.members : const [];

Iterable<MethodDeclaration> _methods(ClassBody body) => _members(body)
    .whereType<MethodDeclaration>()
    .where((method) => !method.name.lexeme.startsWith('_') && !method.isStatic);

void _extension(StringBuffer out, ExtensionTypeDeclaration declaration) {
  final name = declaration.primaryConstructor.typeName.lexeme;
  if (_worldEnums.containsKey(name) ||
      name == 'DesignToolsMap' ||
      name == 'PhysicsBodiesMap' ||
      name == 'PhysicsPrefabsMap' ||
      name == 'Vec3' ||
      name == 'Quat') {
    return;
  }
  final methods = _methods(declaration.body).toList();
  final parents =
      declaration.implementsClause?.interfaces ?? const <NamedType>[];
  final union = declaration.metadata
      .where((annotation) => annotation.name.name == '_Union')
      .singleOrNull;
  final discriminant = declaration.metadata
      .where((annotation) => annotation.name.name == '_Discriminant')
      .singleOrNull;
  (String, String)? discProp;
  if (discriminant != null) {
    final args = discriminant.arguments!.arguments;
    discProp = (
      (args[0] as StringLiteral).stringValue!,
      (args[1] as StringLiteral).stringValue!,
    );
  }
  final constants = _members(
    declaration.body,
  ).whereType<FieldDeclaration>().expand((field) => field.fields.variables);
  if (union != null) {
    final variants = union.arguments!.arguments.single as ListLiteral;
    out.writeln('export type $name = ${variants.elements.join(' | ')};\n');
  } else if (parents.any((type) => type.name.lexeme == 'JSFunction')) {
    final call = methods.single;
    out.writeln(
      'export type $name = (${_parameters(call, skip: 1)}) => '
      '${_type(call.returnType)};\n',
    );
  } else if (parents.any((type) => type.name.lexeme == 'JSString')) {
    final literals = constants
        .map((variable) => variable.initializer!.toSource())
        .join(' | ');
    out.writeln('export type $name = $literals;\n');
  } else if (methods.isNotEmpty || !name.endsWith('Ref')) {
    final inherited = parents
        .map((type) => type.name.lexeme)
        .where((name) => name != 'JSObject' && name != 'JSAny');
    _interface(
      out,
      _ref(name),
      methods,
      optionalProperties: true,
      parents: inherited,
      jsonObject: name == 'GameState',
      constants: constants,
      discriminant: discProp,
      stringUnion: name == 'SessionId',
    );
  }
}

void _interface(
  StringBuffer out,
  String name,
  Iterable<MethodDeclaration> methods, {
  bool optionalProperties = false,
  Iterable<String> parents = const [],
  bool jsonObject = false,
  Iterable<VariableDeclaration> constants = const [],
  (String, String)? discriminant,
  bool stringUnion = false,
}) {
  final inherited = parents.isEmpty ? '' : ' extends ${parents.join(', ')}';
  final isPublicRecordReader = name == 'PublicRecordReader';
  if (stringUnion) {
    out.writeln('export type $name = string | {');
  } else {
    out.writeln('export interface $name$inherited {');
  }
  if (jsonObject) out.writeln('  [key: string]: unknown;');
  if (discriminant != null) {
    out.writeln('  ${discriminant.$1}: ${discriminant.$2};');
  }
  for (final field in constants) {
    out.writeln('  ${field.name.lexeme}: ${field.initializer!.toSource()};');
  }
  for (final method in methods) {
    final name = method.name.lexeme;
    final type = method.returnType;
    _doc(out, method.documentationComment, indent: '  ');
    if (method.isGetter) {
      final optional = optionalProperties && type?.question != null;
      out.writeln(
        '  ${optionalProperties ? '' : 'readonly '}$name'
        '${optional ? '?' : ''}: ${_type(type, optional: optional)};',
      );
    } else if (isPublicRecordReader && name == 'watch') {
      out.writeln('  watch(key: string): ReadableStream<PlayerRecord | null>;');
      out.writeln(
        '  watch(key: string, onChange: RecordListener, '
        'onError?: RecordErrorListener, intervalMs?: number): Unsubscribe;',
      );
    } else {
      out.writeln('  $name(${_parameters(method)}): ${_type(type)};');
    }
  }
  out.writeln('${stringUnion ? '};' : '}'}\n');
}

void _export(
  MethodDeclaration method,
  StringBuffer declarations,
  StringBuffer exports,
) {
  final name = method.name.lexeme;
  final type = _type(method.returnType);
  _doc(declarations, method.documentationComment);
  if (name == 'Devolve') {
    // Emitted as a combined constructor + static API below (paired with newDevolve).
    return;
  }
  if (name == 'newDevolve') {
    declarations.writeln(
      'export const Devolve: DevolveApi & { new (options: DevolveOptions): DevolveClient };',
    );
    exports.writeln('''
export class Devolve {
  constructor(options) {
    return api.newDevolve(options);
  }
}
for (const key of Object.getOwnPropertyNames(api.Devolve)) {
  const desc = Object.getOwnPropertyDescriptor(api.Devolve, key);
  if (desc && typeof desc.value === 'function') {
    Devolve[key] = desc.value.bind(api.Devolve);
  } else if (desc) {
    Object.defineProperty(Devolve, key, desc);
  }
}''');
  } else if (name == 'newSnapshotDecoder') {
    declarations.writeln('export const SnapshotDecoder: { new (): $type };');
    exports.writeln('''
export class SnapshotDecoder {
  constructor() {
    return Object.setPrototypeOf(api.newSnapshotDecoder(), new.target.prototype);
  }
}''');
  } else if (method.isGetter) {
    declarations.writeln('export const $name: $type;');
    exports.writeln('export const $name = api.$name;');
  } else {
    declarations.writeln(
      'export function $name(${_parameters(method)}): $type;',
    );
    exports.writeln('export const $name = api.$name.bind(api);');
  }
}

String _parameters(MethodDeclaration method, {int skip = 0}) => method
    .parameters!
    .parameters
    .skip(skip)
    .map((parameter) {
      final value = parameter is DefaultFormalParameter
          ? parameter.parameter
          : parameter;
      if (value is! SimpleFormalParameter || parameter.isNamed) {
        throw UnsupportedError('Unsupported JavaScript parameter: $parameter');
      }
      return '${value.name!.lexeme}${parameter.isOptional ? '?' : ''}: '
          '${_type(value.type, optional: parameter.isOptional)}';
    })
    .join(', ');

String _ref(String name) =>
    name.endsWith('Ref') ? name.substring(0, name.length - 3) : name;

String _type(TypeAnnotation? type, {bool optional = false}) {
  if (type is! NamedType)
    throw UnsupportedError('Unsupported JavaScript type: $type');
  final arguments = type.typeArguments?.arguments;
  final name = type.name.lexeme;
  final core = switch (name) {
    'String' || 'JSString' => 'string',
    'int' || 'double' || 'JSNumber' => 'number',
    'bool' || 'JSBoolean' => 'boolean',
    'JSUint8Array' => 'Uint8Array',
    'JSFloat32Array' => 'Float32Array',
    'JSUint32Array' => 'Uint32Array',
    'Vec3' => 'Vec3',
    'Quat' => 'Quat',
    'JSAny' || '_JsValue' => 'unknown',
    '_JsError' => 'Error',
    '_NullableString' => 'string | null',
    'DesignToolsMap' => 'Record<string, DesignToolDef>',
    'PhysicsBodiesMap' => 'Record<string, PhysicsBodyPose>',
    'PhysicsPrefabsMap' => 'Record<string, PhysicsPrefab>',
    'JSObject' => 'Record<string, unknown>',
    'JSArray' => 'Array<${_type(arguments!.single)}>',
    'JSPromise' =>
      'Promise<${arguments!.single.toSource() == 'JSAny?' ? 'void' : _type(arguments.single)}>',
    'JsonWebKey' ||
    'WebSocket' ||
    'AbortSignal' ||
    'RequestInit' ||
    'Response' ||
    'HTMLCanvasElement' ||
    'void' => name,
    _ when type.importPrefix == null => _ref(name),
    _ => throw UnsupportedError('Unsupported interop type: $type'),
  };
  return !optional && type.question != null ? '$core | null' : core;
}

void _doc(StringBuffer out, Comment? doc, {String indent = ''}) {
  if (doc == null) return;
  out.writeln('$indent/**');
  for (final token in doc.tokens) {
    out.writeln('$indent *${token.lexeme.substring(3)}');
  }
  out.writeln('$indent */');
}
