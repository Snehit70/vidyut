import 'dart:convert';

enum PayloadType {
  image('image'),
  text('text'),

  /// A single URL. Behaves as text everywhere except that the laptop also opens
  /// it in a browser, so the address is both in the clipboard and on screen.
  /// The mime stays text/plain so pasting still yields plain text.
  link('link');

  const PayloadType(this.wireName);

  final String wireName;

  static PayloadType parse(String value) {
    return PayloadType.values.firstWhere(
      (type) => type.wireName == value,
      orElse: () => throw FormatException('Unsupported payload type: $value'),
    );
  }
}

class PayloadMetadata {
  const PayloadMetadata({
    required this.type,
    required this.mime,
    required this.origin,
    required this.ts,
  });

  final PayloadType type;
  final String mime;
  final String origin;
  final int ts;
}

class LaptopTelemetry {
  const LaptopTelemetry({
    required this.ts,
    this.batteryPercent,
    this.batteryState,
    this.memoryUsedBytes,
    this.memoryTotalBytes,
    this.storageUsedBytes,
    this.storageTotalBytes,
    this.cpuUsagePercent,
    this.cpuTemperatureCelsius,
  });

  final int ts;
  final double? batteryPercent;
  final String? batteryState;
  final int? memoryUsedBytes;
  final int? memoryTotalBytes;
  final int? storageUsedBytes;
  final int? storageTotalBytes;
  final double? cpuUsagePercent;
  final double? cpuTemperatureCelsius;

  Map<String, Object?> toJson() => {
    'ts': ts,
    'batteryPercent': batteryPercent,
    'batteryState': batteryState,
    'memoryUsedBytes': memoryUsedBytes,
    'memoryTotalBytes': memoryTotalBytes,
    'storageUsedBytes': storageUsedBytes,
    'storageTotalBytes': storageTotalBytes,
    'cpuUsagePercent': cpuUsagePercent,
    'cpuTemperatureCelsius': cpuTemperatureCelsius,
  };

  static LaptopTelemetry? fromJson(Object? value) {
    if (value is! Map) return null;
    final map = value.cast<Object?, Object?>();
    final ts = map['ts'];
    if (ts is! int) return null;
    double? number(Object? value) => value is num ? value.toDouble() : null;
    int? integer(Object? value) => value is int ? value : null;
    return LaptopTelemetry(
      ts: ts,
      batteryPercent: number(map['batteryPercent']),
      batteryState: map['batteryState'] is String
          ? map['batteryState'] as String
          : null,
      memoryUsedBytes: integer(map['memoryUsedBytes']),
      memoryTotalBytes: integer(map['memoryTotalBytes']),
      storageUsedBytes: integer(map['storageUsedBytes']),
      storageTotalBytes: integer(map['storageTotalBytes']),
      cpuUsagePercent: number(map['cpuUsagePercent']),
      cpuTemperatureCelsius: number(map['cpuTemperatureCelsius']),
    );
  }
}

class PayloadFrame {
  const PayloadFrame({
    required this.type,
    required this.mime,
    required this.origin,
    required this.ts,
    required this.nonce,
    required this.payload,
    this.v = 1,
    this.alt,
  });

  final int v;
  final PayloadType type;
  final String mime;
  final String origin;
  final int ts;
  final String nonce;
  final String payload;

  /// The same text with its formatting, sealed on its own (ADR 0024).
  final PayloadAlternative? alt;

  @override
  bool operator ==(Object other) {
    return other is PayloadFrame &&
        other.v == v &&
        other.type == type &&
        other.mime == mime &&
        other.origin == origin &&
        other.ts == ts &&
        other.nonce == nonce &&
        other.payload == payload &&
        other.alt == alt;
  }

  @override
  int get hashCode =>
      Object.hash(v, type, mime, origin, ts, nonce, payload, alt);

  Map<String, Object?> toJson() => {
    'v': v,
    'type': type.wireName,
    'mime': mime,
    'origin': origin,
    'ts': ts,
    'nonce': nonce,
    'payload': payload,
    if (alt case final alt?) 'alt': alt.toJson(),
  };

  Map<String, Object?> associatedDataJson() => {
    'v': v,
    'type': type.wireName,
    'mime': mime,
    'origin': origin,
    'ts': ts,
    'nonce': nonce,
  };

  String associatedData() => jsonEncode(associatedDataJson());

  PayloadFrame copyWith({
    int? v,
    PayloadType? type,
    String? mime,
    String? origin,
    int? ts,
    String? nonce,
    String? payload,
    PayloadAlternative? alt,
  }) {
    return PayloadFrame(
      v: v ?? this.v,
      type: type ?? this.type,
      mime: mime ?? this.mime,
      origin: origin ?? this.origin,
      ts: ts ?? this.ts,
      nonce: nonce ?? this.nonce,
      payload: payload ?? this.payload,
      alt: alt ?? this.alt,
    );
  }

  static PayloadFrame fromJson(Object? value) {
    if (value is! Map<String, Object?>) {
      throw const FormatException('Payload frame must be an object.');
    }
    return PayloadFrame(
      v: _intField(value, 'v'),
      type: PayloadType.parse(_stringField(value, 'type')),
      mime: _stringField(value, 'mime'),
      origin: _stringField(value, 'origin'),
      ts: _intField(value, 'ts'),
      nonce: _stringField(value, 'nonce'),
      payload: _stringField(value, 'payload'),
      alt: PayloadAlternative.tryParse(value['alt']),
    );
  }
}

/// A richer rendering of a text frame. Only `text/html` is defined.
class PayloadAlternative {
  const PayloadAlternative({
    required this.mime,
    required this.nonce,
    required this.payload,
  });

  static const htmlMime = 'text/html';

  final String mime;
  final String nonce;
  final String payload;

  @override
  bool operator ==(Object other) =>
      other is PayloadAlternative &&
      other.mime == mime &&
      other.nonce == nonce &&
      other.payload == payload;

  @override
  int get hashCode => Object.hash(mime, nonce, payload);

  Map<String, Object?> toJson() => {
    'mime': mime,
    'nonce': nonce,
    'payload': payload,
  };

  /// Null for anything this phone does not understand, so the frame still
  /// delivers its plain text.
  static PayloadAlternative? tryParse(Object? value) {
    if (value case {
      'mime': htmlMime,
      'nonce': final String nonce,
      'payload': final String payload,
    }) {
      return PayloadAlternative(mime: htmlMime, nonce: nonce, payload: payload);
    }
    return null;
  }
}

enum TransferDirection {
  laptopToPhone('laptop_to_phone'),
  phoneToLaptop('phone_to_laptop');

  const TransferDirection(this.wireName);

  final String wireName;

  static TransferDirection parse(String value) {
    return TransferDirection.values.firstWhere(
      (direction) => direction.wireName == value,
      orElse: () =>
          throw FormatException('Unsupported transfer direction: $value'),
    );
  }
}

class TransferFileOffer {
  const TransferFileOffer({
    required this.fileId,
    required this.filename,
    required this.mime,
    required this.size,
    required this.lastModifiedMs,
    this.lastModifiedKnown = true,
    required this.sha256,
    this.folder,
  });

  final String fileId;
  final String filename;
  final String mime;
  final int size;
  final int lastModifiedMs;
  final bool lastModifiedKnown;
  final String sha256;

  /// Subfolder the file lands in, relative and "/"-separated. Set when the
  /// phone pulled a whole laptop folder (ADR 0026).
  final String? folder;

  Map<String, Object?> toJson() => {
    'fileId': fileId,
    'filename': filename,
    'mime': mime,
    'size': size,
    'lastModifiedMs': lastModifiedMs,
    if (!lastModifiedKnown) 'lastModifiedKnown': false,
    'sha256': sha256,
    'folder': ?folder,
  };

  static TransferFileOffer fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Transfer file offer must be an object.');
    }
    final json = value.cast<Object?, Object?>();
    final fileId = _transferIdField(json, 'fileId');
    final filename = _stringField(json, 'filename');
    if (utf8.encode(filename).length > 255 ||
        filename.runes.any((rune) => rune <= 0x1f || rune == 0x7f) ||
        filename == '.' ||
        filename == '..' ||
        filename.contains('/') ||
        filename.contains(r'\')) {
      throw const FormatException('filename must be a safe basename.');
    }
    final size = _nonNegativeIntField(json, 'size');
    final lastModifiedMs = _nonNegativeIntField(json, 'lastModifiedMs');
    final sha256 = _stringField(json, 'sha256');
    if (!_sha256Pattern.hasMatch(sha256)) {
      throw const FormatException('sha256 must be lowercase hexadecimal.');
    }
    final folder = json['folder'];
    if (folder != null && !isRelativeFolder(folder)) {
      throw const FormatException('folder must be a relative path.');
    }
    return TransferFileOffer(
      fileId: fileId,
      filename: filename,
      mime: _stringField(json, 'mime'),
      size: size,
      lastModifiedMs: lastModifiedMs,
      lastModifiedKnown: json['lastModifiedKnown'] != false,
      sha256: sha256,
      folder: folder as String?,
    );
  }
}

/// A relative "/"-separated folder with no empty, "." or ".." segment.
bool isRelativeFolder(Object? value) {
  if (value is! String || value.isEmpty) return false;
  if (utf8.encode(value).length > 1024) return false;
  if (value.runes.any((rune) => rune <= 0x1f || rune == 0x7f) ||
      value.contains(r'\')) {
    return false;
  }
  return value
      .split('/')
      .every(
        (segment) => segment.isNotEmpty && segment != '.' && segment != '..',
      );
}

/// The laptop refuses an offer with more files than this.
const maxOfferFiles = 100;

class TransferOffer {
  const TransferOffer({
    required this.transferId,
    required this.batchId,
    required this.origin,
    required this.direction,
    required this.createdAtMs,
    required this.files,
  });

  final String transferId;
  final String batchId;
  final String origin;
  final TransferDirection direction;
  final int createdAtMs;
  final List<TransferFileOffer> files;

  Map<String, Object?> toJson() => {
    'transferId': transferId,
    'batchId': batchId,
    'origin': origin,
    'direction': direction.wireName,
    'createdAtMs': createdAtMs,
    'files': files.map((file) => file.toJson()).toList(),
  };

  static TransferOffer fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Transfer offer must be an object.');
    }
    final json = value.cast<Object?, Object?>();
    final rawFiles = json['files'];
    if (rawFiles is! List ||
        rawFiles.isEmpty ||
        rawFiles.length > maxOfferFiles) {
      throw const FormatException(
        'files must contain between 1 and $maxOfferFiles items.',
      );
    }
    final files = rawFiles.map(TransferFileOffer.fromJson).toList();
    if (files.map((file) => file.fileId).toSet().length != files.length) {
      throw const FormatException('fileId must be unique within a transfer.');
    }
    return TransferOffer(
      transferId: _transferIdField(json, 'transferId'),
      batchId: _transferIdField(json, 'batchId'),
      origin: _stringField(json, 'origin'),
      direction: TransferDirection.parse(_stringField(json, 'direction')),
      createdAtMs: _nonNegativeIntField(json, 'createdAtMs'),
      files: files,
    );
  }
}

final _transferIdPattern = RegExp(r'^[A-Za-z0-9_-]{16,128}$');
final _sha256Pattern = RegExp(r'^[a-f0-9]{64}$');

String _transferIdField(Map<Object?, Object?> json, String field) {
  final value = _stringField(json, field);
  if (!_transferIdPattern.hasMatch(value)) {
    throw FormatException('$field must be a valid transfer identifier.');
  }
  return value;
}

int _nonNegativeIntField(Map<Object?, Object?> json, String field) {
  final value = json[field];
  if (value is! int || value < 0) {
    throw FormatException('$field must be a non-negative integer.');
  }
  return value;
}

int _intField(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value is! int) throw FormatException('$field must be an integer.');
  return value;
}

String _stringField(Map<Object?, Object?> json, String field) {
  final value = json[field];
  if (value is! String || value.isEmpty) {
    throw FormatException('$field must be a string.');
  }
  return value;
}
