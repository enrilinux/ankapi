import 'dart:convert';
import 'dart:typed_data';

import 'package:ankapi/gokapi_e2e.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decodes the Base64 E2E key used by Gokapi', () {
    final key = List<int>.generate(32, (index) => index);
    final encodedKey = base64Encode(key);
    expect(decodeGokapiE2eKey(encodedKey), key);
    expect(
      decodeGokapiE2eKey(encodedKey.replaceAll('=', '')),
      key,
    );
    expect(
      decodeGokapiE2eKey(
        encodedKey
            .replaceAll('+', '-')
            .replaceAll('/', '_')
            .replaceAll('=', ''),
      ),
      key,
    );
    expect(
      () => decodeGokapiE2eKey(base64Encode([1, 2, 3])),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => decodeGokapiE2eKey('not a Base64 key'),
      throwsA(isA<FormatException>()),
    );
  });

  test('recognizes Gokapi versions without E2E mutex routes', () {
    expect(
      isGokapiE2eMutexUnsupported(
        400,
        '{"Result":"error","ErrorMessage":"Invalid request"}',
      ),
      isTrue,
    );
    expect(
      isGokapiE2eMutexUnsupported(
        400,
        '{"Result":"error","ErrorMessage":"Invalid API key"}',
      ),
      isFalse,
    );
    expect(
      isGokapiE2eMutexUnsupported(403, 'Invalid request'),
      isFalse,
    );
  });

  test('decrypts Gokapi E2E metadata and reads its Gob file index', () async {
    final key = Uint8List.fromList(List<int>.generate(32, (index) => index));
    final nonce = Uint8List.fromList(
      List<int>.generate(12, (index) => index + 10),
    );
    final gob = base64Decode(
      'Df+BAgEC/4IAAf+AAAA8fwMBAQdFMkVGaWxlAf+AAAEEAQRVdWlkAQwAAQJJZAEMAAEIRmlsZW5hbWUBDAABBkNpcGhlcgEKAAAATf+CAAEBC3VwbG9hZC11dWlkAQtmaWxlLWlkLTEyMwEKcmVwb3J0LnR4dAEgAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEA',
    );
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
    expect(files.single.cipher, List<int>.filled(32, 1));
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

  test('decrypts a file encrypted by Gokapi SIO in Go', () async {
    final key =
        Uint8List.fromList(List<int>.generate(32, (index) => index + 1));
    final encrypted = base64Decode(
      'NBH7ubZ0eTijuEnr5155MQdDlN3ofEMm/eQp8WskvYq+Gy9e9wGDJatR4Ppqe4M=',
    );

    final decrypted = await decryptGokapiE2eFile(
      encrypted,
      key,
    );

    expect(decrypted, 'Gokapi SIO compatibility vector'.codeUnits);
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
