import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A single debug event: connection state, auth result, payload event, error.
@immutable
class DebugLogEntry {
  const DebugLogEntry({
    required this.timestamp,
    required this.category,
    required this.message,
    this.isError = false,
  });

  final DateTime timestamp;
  final String category;
  final String message;
  final bool isError;
}

/// In-memory ring buffer of debug events for the in-app debug view.
///
/// Lives in the UI isolate: service-isolate events arrive over the task data
/// channel and are appended here by the UI. Nothing is persisted — the log
/// exists to debug the live session.
class DebugLog extends ChangeNotifier {
  DebugLog({this.capacity = 200, DateTime Function()? clock})
    : clock = clock ?? DateTime.now;

  final int capacity;
  final DateTime Function() clock;
  final _entries = ListQueue<DebugLogEntry>();

  /// [_entries] as stored, kept alongside so a write does not encode the whole
  /// log again for one new event.
  final _rows = ListQueue<String>();
  bool _writing = false;
  bool _writeAgain = false;
  bool _loaded = false;
  bool _loading = false;
  static const _storageKey = 'vidyut.debug.log.v1';

  /// Entries oldest-first.
  List<DebugLogEntry> get entries => List.unmodifiable(_entries);

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    _loading = true;
    try {
      await _readStored();
    } finally {
      _loading = false;
      if (_writeAgain) _persist();
    }
  }

  Future<void> _readStored() async {
    final preferences = await SharedPreferences.getInstance();
    final rows = preferences.getStringList(_storageKey) ?? const [];
    final stored = <DebugLogEntry>[];
    for (final row in rows) {
      try {
        final json = jsonDecode(row);
        if (json is! Map) continue;
        final rawTimestamp = json['timestamp'];
        if (rawTimestamp is! String) continue;
        final timestamp = DateTime.tryParse(rawTimestamp);
        final category = json['category'];
        final message = json['message'];
        if (timestamp == null || category is! String || message is! String) {
          continue;
        }
        stored.add(
          DebugLogEntry(
            timestamp: timestamp,
            category: category,
            message: message,
            isError: json['isError'] == true,
          ),
        );
      } on FormatException {
        // Ignore a damaged row and retain the rest of the support trail.
      }
    }
    // Events logged while this was reading are newer than all of it.
    for (final entry in stored.reversed) {
      _entries.addFirst(entry);
      _rows.addFirst(_encode(entry));
    }
    _trim();
    notifyListeners();
  }

  void add(String category, String message, {bool isError = false}) {
    final entry = DebugLogEntry(
      timestamp: clock(),
      category: category,
      message: message,
      isError: isError,
    );
    _entries.addLast(entry);
    _rows.addLast(_encode(entry));
    _trim();
    notifyListeners();
    _persist();
  }

  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    _rows.clear();
    notifyListeners();
    _persist();
  }

  String exportText() {
    final buffer = StringBuffer('Vidyut diagnostics\n');
    for (final entry in _entries) {
      buffer.writeln(
        '${entry.timestamp.toIso8601String()} '
        '[${entry.category}]${entry.isError ? ' ERROR' : ''} ${entry.message}',
      );
    }
    return buffer.toString();
  }

  void _trim() {
    while (_entries.length > capacity) {
      _entries.removeFirst();
      _rows.removeFirst();
    }
  }

  static String _encode(DebugLogEntry entry) => jsonEncode({
    'timestamp': entry.timestamp.toIso8601String(),
    'category': entry.category,
    'message': entry.message,
    'isError': entry.isError,
  });

  /// Saves the log. A burst of events shares writes: whatever arrives while
  /// one is under way goes out together in the next. Nothing is written while
  /// the stored log is being read, because that would replace it.
  void _persist() {
    if (_writing || _loading) {
      _writeAgain = true;
      return;
    }
    _writing = true;
    unawaited(_write());
  }

  Future<void> _write() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      do {
        _writeAgain = false;
        await preferences.setStringList(_storageKey, _rows.toList());
      } while (_writeAgain);
    } finally {
      _writing = false;
    }
  }
}

/// App-wide log shared by every screen; injectable copies are for tests.
final sharedDebugLog = DebugLog();
