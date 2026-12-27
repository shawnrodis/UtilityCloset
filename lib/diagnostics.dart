// Diagnostics log for Utility Closet.
//
// One rotating plain-text log in %APPDATA%\UtilityCloset, capped
// at ~1 MB: when a write would push it past the cap, the oldest
// lines are dropped and roughly the newest half is kept. It
// mirrors the in-app Log page (which has Copy Log) so a crash or
// a tray-resident failure can be diagnosed after the fact; it
// is always on. Lines are redacted before they land here, so
// drive/printer paths in the in-app log do not persist their
// host or profile parts to disk.
//
// What gets logged: startup (version, OS, display, elevation),
// lifecycle/tray/display changes, every tool action with its
// result and duration, registry toggle before/after, update
// check/install lifecycle, and errors with context. Never
// credentials. Every
// line is passed through redactSensitive first, so a stray full
// path in an error message cannot leak a username or profile
// folder into a log the user pastes somewhere.
//
// Crashes: uncaught Dart/Flutter errors and Rust panics write a
// timestamped <App>-crash-<timestamp>.log into the real
// Downloads folder (Windows Known Folder, so a redirected
// D:\Downloads is honoured; ~/Downloads on Mac) with version,
// error, stack/backtrace when available, and the recent log
// tail. Crash files are never overwritten and are throttled
// (see CrashThrottle) so a repeating error cannot fill
// Downloads.
//
// Logging must never break a tool action (or anything else): every
// operation here swallows its own errors, lines are buffered in
// memory and appended in batches (no per-file disk flush), and a
// failed log write is simply dropped.

import 'dart:convert';
import 'dart:io';

/// Hard cap for the log file (~1 MB).
const int diagnosticsMaxBytes = 1024 * 1024;

/// Keep only the newest whole lines of [content] that fit in
/// [maxBytes] (UTF-8). A single line longer than the cap is
/// truncated from the front. Pure, so rotation is unit-testable.
String trimLogToCap(String content, int maxBytes) {
  if (utf8.encode(content).length <= maxBytes) return content;
  final lines = content.split('\n');
  final kept = <String>[];
  var used = 0;
  for (var i = lines.length - 1; i >= 0; i--) {
    final lineBytes = utf8.encode(lines[i]).length + 1; // + newline
    if (used + lineBytes > maxBytes) break;
    kept.add(lines[i]);
    used += lineBytes;
  }
  if (kept.isEmpty) {
    // One enormous line: keep its tail.
    var tail = content;
    while (utf8.encode(tail).length > maxBytes && tail.isNotEmpty) {
      tail = tail.substring(tail.length ~/ 4 + 1);
    }
    return tail;
  }
  return kept.reversed.join('\n');
}

// Compiled once: log lines arrive per renamed file / per tool
// action, and recompiling these patterns (and rebuilding the
// environment replacement table) for every line was pure waste.
// The process environment does not change while the app runs, so
// its replacement table is cached too; an injected [env] (tests)
// always builds fresh.
final RegExp _flatNewlines = RegExp(r'\s*\n\s*');
final RegExp _winProfile =
    RegExp(r'([A-Za-z]:\\Users\\)[^\\/\s]+', caseSensitive: false);
final RegExp _macProfile = RegExp(r'(/Users/)[^/\s]+');
final RegExp _linuxProfile = RegExp(r'(/home/)[^/\s]+');
final RegExp _uncHost = RegExp(r'\\\\[^\\/\s]+\\');
List<(String, String)>? _envReplacementsCache;

List<(String, String)> _replacementsFor(Map<String, String> e) {
  // Longest first so APPDATA wins over USERPROFILE inside it.
  // Assignments, not a literal: TEMP and TMP often hold the
  // same path, and APPDATA sits inside USERPROFILE.
  final replacements = <String, String>{};
  void add(String varName, String label) {
    final v = e[varName] ?? '';
    if (v.isNotEmpty) replacements[v] = label;
  }

  add('USERPROFILE', '~');
  add('HOME', '~');
  add('TEMP', r'%TEMP%');
  add('TMP', r'%TEMP%');
  add('APPDATA', r'%APPDATA%');
  add('LOCALAPPDATA', r'%LOCALAPPDATA%');
  final keys = replacements.keys.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  return [
    for (final k in keys) ...[
      (k, replacements[k]!),
      if (k.contains(r'\')) (k.replaceAll(r'\', '/'), replacements[k]!),
    ],
  ];
}

/// One log line: timestamp + message, flattened to a single line
/// so a stray newline in an error message cannot forge entries.
String formatLogLine(DateTime when, String message) {
  final flat = message.replaceAll(_flatNewlines, ' ').trim();
  return '${when.toIso8601String()} $flat';
}


/// Strip personal identifiers from a log/crash line: profile and
/// home folder paths, usernames in path position, and UNC host
/// names. App paths and file basenames stay — they are the
/// diagnostic value. [env] is injectable for tests.
String redactSensitive(String text, {Map<String, String>? env}) {
  var out = text;
  final pairs = env != null
      ? _replacementsFor(env)
      : (_envReplacementsCache ??=
          _replacementsFor(Platform.environment));
  for (final (from, to) in pairs) {
    out = out.replaceAll(from, to);
  }
  // Generic profile shapes, for paths from another machine/user.
  out = out.replaceAllMapped(_winProfile, (m) => '${m.group(1)}<user>');
  out = out.replaceAllMapped(_macProfile, (m) => '${m.group(1)}<user>');
  out = out.replaceAllMapped(_linuxProfile, (m) => '${m.group(1)}<user>');
  // UNC host names identify a machine.
  out = out.replaceAllMapped(_uncHost, (m) => '\\\\<host>\\');
  return out;
}

/// The real Downloads folder. Windows: the Known Folder recorded
/// under User Shell Folders (often redirected, e.g. D:\Downloads
/// or OneDrive — USERPROFILE\Downloads can be the wrong place).
/// Mac/Linux: ~/Downloads. Falls back to the temp folder only
/// when no home is known. Never throws.
Directory resolveDownloadsDir() {
  try {
    if (Platform.isWindows) {
      try {
        final r = Process.runSync('reg', [
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders',
          '/v',
          '{374DE290-123F-4565-9164-39C4925E467B}',
        ]);
        if (r.exitCode == 0) {
          final m = RegExp(r'REG_(?:EXPAND_)?SZ\s+(.+)$', multiLine: true)
              .firstMatch(r.stdout.toString());
          var path = m?.group(1)?.trim() ?? '';
          path = path.replaceAllMapped(RegExp(r'%([^%]+)%'), (mm) {
            return Platform.environment[mm.group(1)] ?? mm.group(0)!;
          });
          if (path.isNotEmpty) return Directory(path);
        }
      } catch (_) {}
    }
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home != null && home.isNotEmpty) {
      return Directory(
          '$home${Platform.pathSeparator}Downloads');
    }
  } catch (_) {}
  return Directory.systemTemp;
}

/// Throttle for crash files: at most [maxPerSession] per run,
/// and the same error signature at most once per [dedupeWindow].
/// A build error can fire every frame; Downloads must not fill.
class CrashThrottle {
  CrashThrottle(
      {this.maxPerSession = 5,
      this.dedupeWindow = const Duration(seconds: 60)});
  final int maxPerSession;
  final Duration dedupeWindow;
  int _written = 0;
  final Map<String, DateTime> _seen = {};

  bool allow(String signature, DateTime now) {
    if (_written >= maxPerSession) return false;
    final last = _seen[signature];
    if (last != null && now.difference(last) < dedupeWindow) {
      return false;
    }
    _seen[signature] = now;
    _written++;
    return true;
  }
}

String _crashStamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}-'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}';
}

/// Write one crash report into [dir] as
/// <appName>-crash-<timestamp>.log, never overwriting an
/// existing file (a -2, -3, ... suffix is added instead).
/// Returns the file, or null when it could not be written.
/// Content is redacted and the log tail is capped. Never throws.
File? writeCrashReport({
  required Directory dir,
  required String appName,
  required String version,
  required String kind,
  required Object error,
  StackTrace? stack,
  String logTail = '',
  DateTime? now,
}) {
  try {
    final when = now ?? DateTime.now();
    dir.createSync(recursive: true);
    final base = '$appName-crash-${_crashStamp(when)}';
    File? file;
    for (var i = 1; i <= 99; i++) {
      final name = i == 1 ? '$base.log' : '$base-$i.log';
      final candidate =
          File('${dir.path}${Platform.pathSeparator}$name');
      try {
        candidate.createSync(exclusive: true);
        file = candidate;
        break;
      } on FileSystemException {
        continue; // exists (or unwritable): try the next name
      }
    }
    if (file == null) return null;
    final tail = logTail.length > 32768
        ? logTail.substring(logTail.length - 32768)
        : logTail;
    final body = StringBuffer()
      ..writeln('$appName crash report')
      ..writeln('time: ${when.toIso8601String()}')
      ..writeln('version: $version')
      ..writeln('os: ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}')
      ..writeln('kind: $kind')
      ..writeln('error: $error')
      ..writeln()
      ..writeln('stack:')
      ..writeln(stack?.toString().trim().isNotEmpty == true
          ? stack.toString().trim()
          : '(not available)')
      ..writeln()
      ..writeln('recent log tail:')
      ..writeln(tail.trim().isEmpty ? '(empty)' : tail.trim());
    file.writeAsStringSync(redactSensitive(body.toString()));
    return file;
  } catch (_) {
    return null;
  }
}

class DiagnosticsLog {
  bool enabled = true;
  File? _file;
  final List<String> _buffer = [];
  int _bufferedBytes = 0;

  // Flush once the buffer is worth a disk write; callers also
  // flush explicitly at batch ends and before quitting for an
  // update install.
  static const int _flushLineThreshold = 32;
  static const int _flushByteThreshold = 16 * 1024;

  String get path => _file?.path ?? '';

  /// Point the log at [file] and set the on/off state. Safe to
  /// call again (e.g. quick rename resolves the same file the
  /// window would). Never throws.
  void init(File file, {required bool loggingEnabled}) {
    try {
      _file = file;
      enabled = loggingEnabled;
      if (!enabled) {
        _buffer.clear();
        _bufferedBytes = 0;
      }
    } catch (_) {}
  }

  void setEnabled(bool value) {
    try {
      if (!value && enabled) {
        // Leave a marker so a copied log explains the gap, then stop.
        log('diagnostics logging turned off');
        flush();
      }
      enabled = value;
      if (!enabled) {
        _buffer.clear();
        _bufferedBytes = 0;
      } else {
        log('diagnostics logging turned on');
        flush();
      }
    } catch (_) {}
  }

  /// Buffer one line. Never throws, never touches disk unless the
  /// buffer crosses the batch threshold.
  void log(String message) {
    try {
      if (!enabled || _file == null) return;
      final line = formatLogLine(DateTime.now(), redactSensitive(message));
      _buffer.add(line);
      _bufferedBytes += line.length + 1;
      if (_buffer.length >= _flushLineThreshold ||
          _bufferedBytes >= _flushByteThreshold) {
        flush();
      }
    } catch (_) {}
  }

  /// Append buffered lines to the file, rotating first if the
  /// write would pass the cap. Synchronous on purpose: callers
  /// flush right before exit(0) for a silent update install, where
  /// an async write might never land. Never throws.
  void flush() {
    try {
      final file = _file;
      if (file == null || _buffer.isEmpty) return;
      final chunk = '${_buffer.join('\n')}\n';
      _buffer.clear();
      _bufferedBytes = 0;
      file.parent.createSync(recursive: true);
      var existing = '';
      if (file.existsSync()) {
        final size = file.lengthSync();
        if (size + utf8.encode(chunk).length > diagnosticsMaxBytes) {
          // Rotate: keep roughly the newest half, then append.
          existing = trimLogToCap(
              file.readAsStringSync(), diagnosticsMaxBytes ~/ 2);
          if (existing.isNotEmpty && !existing.endsWith('\n')) {
            existing = '$existing\n';
          }
          file.writeAsStringSync(
              trimLogToCap('$existing$chunk', diagnosticsMaxBytes));
          return;
        }
      }
      file.writeAsStringSync(chunk, mode: FileMode.append);
    } catch (_) {
      // A log that cannot be written must never break the app.
      _buffer.clear();
      _bufferedBytes = 0;
    }
  }

  /// Newest [maxLines] lines (buffer flushed first), for the
  /// tail section of a crash report. Never throws.
  String tail({int maxLines = 200}) {
    try {
      final all = readAll();
      if (all.isEmpty) return '';
      final lines = all.trimRight().split('\n');
      return lines.length <= maxLines
          ? lines.join('\n')
          : lines.sublist(lines.length - maxLines).join('\n');
    } catch (_) {
      return '';
    }
  }

  /// Whole current log (buffer flushed first), for Copy log.
  /// Returns '' when there is nothing yet. Never throws.
  String readAll() {
    try {
      flush();
      final file = _file;
      if (file == null || !file.existsSync()) return '';
      return file.readAsStringSync();
    } catch (_) {
      return '';
    }
  }
}

// "Send log" (Log page): a prefilled GitHub issue draft opened
// in the browser. The app uploads nothing and holds no token —
// the user reviews the draft and submits it themselves. The
// log rides in the URL, so only the newest lines that fit a
// conservative length budget go in. Lines get redactSensitive
// again plus credential/IP/camera-URL redaction, even though
// the persistent log was already redacted at write time.
final RegExp _sendSecretRe = RegExp(
    r'(password|passwd|token|secret|authorization|api[_-]?key)[^\s]*',
    caseSensitive: false);
final RegExp _sendRtspRe =
    RegExp(r'rtsp://[^\s"' "'" r']+', caseSensitive: false);
final RegExp _sendUserinfoRe = RegExp(r'://[^/\s:@]+:[^/\s@]+@');
final RegExp _sendIpv4Re = RegExp(r'\b(\d{1,3}\.){3}\d{1,3}\b');

String _sanitizeForSend(String line) {
  var s = redactSensitive(line);
  s = s.replaceAllMapped(_sendSecretRe, (m) => '${m.group(1)}=<redacted>');
  s = s.replaceAll(_sendRtspRe, 'rtsp://[redacted]');
  s = s.replaceAll(_sendUserinfoRe, '://[redacted]@');
  s = s.replaceAllMapped(_sendIpv4Re,
      (m) => m.group(0) == '127.0.0.1' ? m.group(0)! : '[ip]');
  return s.replaceAll('```', "'''");
}

/// Prefilled new-issue URL carrying the tail of [log]. The
/// encoded URL never exceeds 6000 characters — safe for every
/// browser/handler in the chain, still dozens of log lines.
String sendLogIssueUrl(String log, String version) {
  const maxUrl = 6000;
  final base = 'https://github.com/shawnrodis/UtilityCloset/issues/new'
      '?title=${Uri.encodeComponent('Log report (Utility Closet $version)')}'
      '&body=';
  String body(String tail, bool truncated) =>
      'What happened:\n\n\n---\n'
      'Utility Closet $version\n'
      'OS: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}\n\n'
      'Diagnostics log${truncated ? ' (newest lines only — Copy Log grabs the full log)' : ''}:\n'
      '```\n$tail\n```\n';
  final lines = log.split('\n').map(_sanitizeForSend).toList();
  if (lines.isEmpty || (lines.length == 1 && lines.single.isEmpty)) {
    lines
      ..clear()
      ..add('(log is empty)');
  }
  final kept = <String>[];
  var truncated = false;
  for (final line in lines.reversed) {
    final trial = <String>[line, ...kept].join('\n');
    if (base.length + Uri.encodeComponent(body(trial, true)).length <=
        maxUrl) {
      kept.insert(0, line);
    } else {
      truncated = true;
      if (kept.isEmpty) {
        // One line alone overflows: keep its tail.
        var tail = line;
        while (tail.isNotEmpty &&
            base.length + Uri.encodeComponent(body(tail, true)).length >
                maxUrl) {
          tail = tail.substring(tail.length ~/ 8 + 1);
        }
        return '$base${Uri.encodeComponent(body(tail, true))}';
      }
      break;
    }
  }
  if (kept.length < lines.length) truncated = true;
  return '$base${Uri.encodeComponent(body(kept.join('\n'), truncated))}';
}

/// Short update fingerprint (name@updated digest=prefix) for
/// log lines: identifies the exact build without a huge line.
String fingerprintShort(String fp) {
  if (fp.isEmpty) return 'none recorded';
  final parts = fp.split('|');
  if (parts.length != 4) return fp.length > 80 ? fp.substring(0, 80) : fp;
  final digest = parts[3].replaceFirst('sha256:', '');
  final short = digest.length > 12 ? digest.substring(0, 12) : digest;
  return '${parts[0]}@${parts[2]} digest=$short';
}
