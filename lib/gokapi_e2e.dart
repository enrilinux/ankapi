import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

class GokapiE2eFile {
  final String id;
  final String filename;
  final Uint8List cipher;

  const GokapiE2eFile({
    required this.id,
    required this.filename,
    required this.cipher,
  });
}

Future<List<GokapiE2eFile>> decryptGokapiE2eInfo({
  required List<int> key,
  required List<int> nonce,
  required List<int> ciphertext,
}) async {
  if (key.length != 32) {
    throw const FormatException('The E2E key must contain 32 bytes.');
  }
  if (nonce.length != 12) {
    throw const FormatException('Invalid E2E metadata nonce.');
  }

  final cleartext = await _decryptAesGcm(
    ciphertext,
    key,
    nonce,
    const <int>[],
  );
  return _decodeE2eFileGob(cleartext);
}

Uint8List decodeGokapiE2eKey(String value) {
  final key = base64.decode(base64.normalize(value.trim()));
  if (key.length != 32) {
    throw const FormatException('The Gokapi E2E key must contain 32 bytes.');
  }
  return Uint8List.fromList(key);
}

bool isGokapiE2eMutexUnsupported(int statusCode, String responseBody) =>
    statusCode == 400 && responseBody.toLowerCase().contains('invalid request');

Future<Uint8List> decryptGokapiE2eFile(
  List<int> ciphertext,
  List<int> cipher,
) async {
  const blockSize = 1 << 14;
  const authenticationTagSize = 16;
  const encryptedBlockSize = blockSize + authenticationTagSize;

  if (cipher.length != 32) {
    throw const FormatException('Invalid per-file E2E cipher.');
  }
  if (ciphertext.length < authenticationTagSize) {
    throw const FormatException('The encrypted file is truncated.');
  }

  final algorithm = AesGcm.with256bits();
  final secretKey = SecretKey(cipher);
  final baseNonce = Uint8List(algorithm.nonceLength);
  final initialBox = await algorithm.encrypt(
    const <int>[],
    secretKey: secretKey,
    nonce: baseNonce,
  );
  final initialTag = initialBox.mac.bytes;
  final cleartext = BytesBuilder(copy: false);

  var offset = 0;
  var sequence = 1;
  while (offset < ciphertext.length) {
    final chunkLength =
        (ciphertext.length - offset).clamp(0, encryptedBlockSize).toInt();
    if (chunkLength < authenticationTagSize) {
      throw const FormatException('The encrypted file has an invalid block.');
    }

    final isFinalBlock = offset + chunkLength == ciphertext.length;
    if (!isFinalBlock && chunkLength != encryptedBlockSize) {
      throw const FormatException('The encrypted file has an invalid block.');
    }
    final nonce = Uint8List.fromList(baseNonce);
    ByteData.sublistView(nonce).setUint32(8, sequence, Endian.little);

    final additionalData = Uint8List(1 + initialTag.length)
      ..[0] = isFinalBlock ? 0x80 : 0x00
      ..setRange(1, 1 + initialTag.length, initialTag);
    final chunk = ciphertext.sublist(offset, offset + chunkLength);
    final clearChunk = await _decryptAesGcm(
      chunk,
      cipher,
      nonce,
      additionalData,
    );

    cleartext.add(clearChunk);
    offset += chunkLength;
    sequence++;
  }

  return cleartext.takeBytes();
}

Future<Uint8List> _decryptAesGcm(
  List<int> ciphertext,
  List<int> key,
  List<int> nonce,
  List<int> additionalData,
) async {
  const authenticationTagSize = 16;
  if (ciphertext.length < authenticationTagSize) {
    throw const FormatException('Encrypted data is truncated.');
  }

  final algorithm = AesGcm.with256bits();
  final secretBox = SecretBox(
    ciphertext.sublist(0, ciphertext.length - authenticationTagSize),
    nonce: nonce,
    mac: Mac(ciphertext.sublist(ciphertext.length - authenticationTagSize)),
  );
  final cleartext = await algorithm.decrypt(
    secretBox,
    secretKey: SecretKey(key),
    aad: additionalData,
  );
  return Uint8List.fromList(cleartext);
}

List<GokapiE2eFile> _decodeE2eFileGob(List<int> data) {
  final stream = _GobReader(data);
  while (!stream.isAtEnd) {
    final messageLength = stream.readUnsigned();
    if (messageLength > stream.remaining) {
      throw const FormatException('Invalid E2E metadata message length.');
    }

    final message = _GobReader(stream.readBytes(messageLength));
    final typeId = message.readSigned();
    if (typeId < 0) continue;
    if (typeId == 0) {
      throw const FormatException('Invalid E2E metadata type.');
    }

    if (message.readUnsigned() != 0) {
      throw const FormatException('Invalid E2E metadata slice.');
    }
    final fileCount = message.readUnsigned();
    if (fileCount > 100000) {
      throw const FormatException('Too many files in E2E metadata.');
    }

    final files = <GokapiE2eFile>[];
    for (var index = 0; index < fileCount; index++) {
      files.add(_readE2eFile(message));
    }
    if (!message.isAtEnd) {
      throw const FormatException('Unexpected data in E2E metadata.');
    }
    return files;
  }

  throw const FormatException('E2E file metadata is missing.');
}

GokapiE2eFile _readE2eFile(_GobReader reader) {
  var fieldNumber = -1;
  var id = '';
  var filename = '';
  var cipher = Uint8List(0);

  while (true) {
    final delta = reader.readUnsigned();
    if (delta == 0) break;
    fieldNumber += delta;

    switch (fieldNumber) {
      case 0:
        reader.readBytes(reader.readUnsigned());
      case 1:
        id = reader.readString();
      case 2:
        filename = reader.readString();
      case 3:
        cipher = reader.readBytes(reader.readUnsigned());
      default:
        throw const FormatException('Unsupported E2E file metadata field.');
    }
  }

  if (id.isEmpty || filename.isEmpty || cipher.length != 32) {
    throw const FormatException('Incomplete E2E file metadata.');
  }
  return GokapiE2eFile(id: id, filename: filename, cipher: cipher);
}

class _GobReader {
  final List<int> _bytes;
  var _offset = 0;

  _GobReader(this._bytes);

  bool get isAtEnd => _offset == _bytes.length;
  int get remaining => _bytes.length - _offset;

  int readUnsigned() {
    if (isAtEnd) throw const FormatException('Unexpected end of Gob data.');
    final first = _bytes[_offset++];
    if (first <= 0x7f) return first;

    final byteCount = 256 - first;
    if (byteCount < 1 || byteCount > 8 || remaining < byteCount) {
      throw const FormatException('Invalid Gob integer.');
    }

    var value = 0;
    for (var index = 0; index < byteCount; index++) {
      value = (value << 8) | _bytes[_offset++];
    }
    if (value < 0) throw const FormatException('Gob integer is too large.');
    return value;
  }

  int readSigned() {
    final value = readUnsigned();
    return (value & 1) == 0 ? value >> 1 : ~(value >> 1);
  }

  Uint8List readBytes(int length) {
    if (length < 0 || length > remaining) {
      throw const FormatException('Invalid Gob byte sequence length.');
    }
    final result =
        Uint8List.fromList(_bytes.sublist(_offset, _offset + length));
    _offset += length;
    return result;
  }

  String readString() => utf8.decode(readBytes(readUnsigned()));
}
