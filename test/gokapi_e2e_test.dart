import 'dart:typed_data';

import 'package:ankapi/gokapi_e2e.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decrypts Gokapi E2E metadata and reads its Gob file index', () async {
    final key = Uint8List.fromList(List<int>.generate(32, (index) => index));
    final nonce = Uint8List.fromList(
      List<int>.generate(12, (index) => index + 10),
    );
    final gob = _gobFileIndex();
    final encrypted = await AesGcm.with256bits().encrypt(
      gob,
      secretKey: SecretKey(key),
      nonce: nonce,
    );

    final files = await decryptGokapiE2eInfo(
      key: key,
      nonce: nonce,
      ciphertext: [...encrypted.cipherText, ...encrypted.mac.bytes],
    );

    expect(files, hasLength(1));
    expect(files.single.id, 'file-id-123');
    expect(files.single.filename, 'report.txt');
    expect(files.single.cipher, List<int>.generate(32, (index) => 255 - index));
  });

  test('decrypts Gokapi SIO AES-GCM blocks', () async {
    final key =
        Uint8List.fromList(List<int>.generate(32, (index) => index + 1));
    final plaintext = Uint8List.fromList(
      List<int>.generate((1 << 14) + 37, (index) => index % 251),
    );
    final encrypted = await _encryptSio(plaintext, key);

    final decrypted = await decryptGokapiE2eFile(encrypted, key);

    expect(decrypted, plaintext);
  });

  test('rejects a truncated or malformed E2E file block', () async {
    final key =
        Uint8List.fromList(List<int>.generate(32, (index) => index + 1));

    expect(
      () => decryptGokapiE2eFile(Uint8List.fromList([1, 2, 3]), key),
      throwsA(isA<FormatException>()),
    );
  });
}

Uint8List _gobFileIndex() {
  final file = <int>[];
  _writeStringField(file, 'upload-uuid');
  _writeStringField(file, 'file-id-123');
  _writeStringField(file, 'report.txt');
  file.add(1);
  final cipher = List<int>.generate(32, (index) => 255 - index);
  file.addAll(_gobUnsigned(cipher.length));
  file.addAll(cipher);
  file.add(0);

  final value = <int>[
    ..._gobSigned(65),
    0,
    1,
    ...file,
  ];
  final typeDefinition = <int>[..._gobSigned(-65), 0];
  return Uint8List.fromList([
    ..._gobUnsigned(typeDefinition.length),
    ...typeDefinition,
    ..._gobUnsigned(value.length),
    ...value,
  ]);
}

void _writeStringField(List<int> output, String value) {
  final bytes = value.codeUnits;
  output.add(1);
  output.addAll(_gobUnsigned(bytes.length));
  output.addAll(bytes);
}

List<int> _gobUnsigned(int value) {
  if (value <= 0x7f) return [value];
  final bytes = <int>[];
  var remaining = value;
  while (remaining > 0) {
    bytes.insert(0, remaining & 0xff);
    remaining >>= 8;
  }
  return [256 - bytes.length, ...bytes];
}

List<int> _gobSigned(int value) {
  final encoded = value >= 0 ? value << 1 : ((~value) << 1) | 1;
  return _gobUnsigned(encoded);
}

Future<Uint8List> _encryptSio(List<int> plaintext, List<int> key) async {
  const blockSize = 1 << 14;
  final algorithm = AesGcm.with256bits();
  final secretKey = SecretKey(key);
  final baseNonce = Uint8List(algorithm.nonceLength);
  final initialBox = await algorithm.encrypt(
    const <int>[],
    secretKey: secretKey,
    nonce: baseNonce,
  );
  final encrypted = BytesBuilder(copy: false);

  var offset = 0;
  var sequence = 1;
  while (offset < plaintext.length) {
    final end = (offset + blockSize).clamp(0, plaintext.length).toInt();
    final nonce = Uint8List.fromList(baseNonce);
    ByteData.sublistView(nonce).setUint32(8, sequence, Endian.little);
    final additionalData = Uint8List(1 + initialBox.mac.bytes.length)
      ..[0] = end == plaintext.length ? 0x80 : 0x00
      ..setRange(1, 1 + initialBox.mac.bytes.length, initialBox.mac.bytes);
    final box = await algorithm.encrypt(
      plaintext.sublist(offset, end),
      secretKey: secretKey,
      nonce: nonce,
      aad: additionalData,
    );
    encrypted.add(box.cipherText);
    encrypted.add(box.mac.bytes);
    offset = end;
    sequence++;
  }
  return encrypted.takeBytes();
}
