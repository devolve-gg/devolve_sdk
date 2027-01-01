import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// macOS Security.framework generic password items. Keep all pointers alive for
// the synchronous SecItem call and release each owned CF object exactly once.
typedef _Ref = Pointer<Void>;
final _security = DynamicLibrary.open(
  '/System/Library/Frameworks/Security.framework/Security',
);
final _cf = DynamicLibrary.open(
  '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
);
final _release = _cf.lookupFunction<Void Function(_Ref), void Function(_Ref)>(
  'CFRelease',
);
final _string = _cf
    .lookupFunction<
      _Ref Function(_Ref, Pointer<Utf8>, Uint32),
      _Ref Function(_Ref, Pointer<Utf8>, int)
    >('CFStringCreateWithCString');
final _data = _cf
    .lookupFunction<
      _Ref Function(_Ref, Pointer<Uint8>, IntPtr),
      _Ref Function(_Ref, Pointer<Uint8>, int)
    >('CFDataCreate');
final _length = _cf.lookupFunction<IntPtr Function(_Ref), int Function(_Ref)>(
  'CFDataGetLength',
);
final _bytes = _cf
    .lookupFunction<
      Pointer<Uint8> Function(_Ref),
      Pointer<Uint8> Function(_Ref)
    >('CFDataGetBytePtr');
final _dictionary = _cf
    .lookupFunction<
      _Ref Function(_Ref, IntPtr, _Ref, _Ref),
      _Ref Function(_Ref, int, _Ref, _Ref)
    >('CFDictionaryCreateMutable');
final _put = _cf
    .lookupFunction<
      Void Function(_Ref, _Ref, _Ref),
      void Function(_Ref, _Ref, _Ref)
    >('CFDictionarySetValue');

List<int>? macKeychain(String app, String id, List<int>? key) => using((arena) {
  _Ref own(_Ref ref) {
    if (ref == nullptr) throw StateError('Missing Keychain value.');
    arena.onReleaseAll(() => _release(ref));
    return ref;
  }

  _Ref string(String value) =>
      own(_string(nullptr, value.toNativeUtf8(allocator: arena), 0x08000100));
  _Ref constant(String name) => _security.lookup<_Ref>(name).value;
  final query = own(_dictionary(nullptr, 0, nullptr, nullptr));
  _put(query, constant('kSecClass'), constant('kSecClassGenericPassword'));
  _put(query, constant('kSecAttrService'), string(app));
  _put(query, constant('kSecAttrAccount'), string(id));
  if (key != null) {
    final buffer = arena<Uint8>(key.length);
    buffer.asTypedList(key.length).setAll(0, key);
    _put(
      query,
      constant('kSecValueData'),
      own(_data(nullptr, buffer, key.length)),
    );
    final add = _security
        .lookupFunction<
          Int32 Function(_Ref, Pointer<_Ref>),
          int Function(_Ref, Pointer<_Ref>)
        >('SecItemAdd');
    if (add(query, nullptr) != 0) throw StateError('Keychain write failed.');
    return null;
  }
  _put(
    query,
    constant('kSecReturnData'),
    _cf.lookup<_Ref>('kCFBooleanTrue').value,
  );
  final read = _security
      .lookupFunction<
        Int32 Function(_Ref, Pointer<_Ref>),
        int Function(_Ref, Pointer<_Ref>)
      >('SecItemCopyMatching');
  final out = arena<_Ref>();
  if (read(query, out) != 0) throw StateError('Keychain read failed.');
  final data = own(out.value);
  if (_length(data) != 32) throw const FormatException();
  return Uint8List.fromList(_bytes(data).asTypedList(32));
});
