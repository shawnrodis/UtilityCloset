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

/// Fallback Downloads folder from the environment only — no
/// process spawn. The primary resolution is the Rust core's
/// SHGetKnownFolderPath(FOLDERID_Downloads) via
/// RustBridge.downloadsDirSync (see main.dart), which honours a
/// redirected Downloads folder without launching reg.exe from
/// Dart (a Dart spawn cannot request CREATE_NO_WINDOW, so a
/// console tool launched that way can flash a window). This
/// fallback covers a missing Rust core. Never throws.
Directory resolveDownloadsDir() {
  try {
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home != null && home.isNotEmpty) {
      return Directory('$home${Platform.pathSeparator}Downloads');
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
  String healthSummary = '',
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
      ..writeln(healthSummary.isNotEmpty
          ? sanitizeLogLine(healthSummary)
          : healthSummaryLine(
              version: version,
              os: '${Platform.operatingSystem} '
                  '${Platform.operatingSystemVersion}',
              uptime: Duration.zero,
              updateState: 'unknown',
              recentErrors: countRecentErrors(tail),
            ))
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

/// Repeat throttle: the identical message inside 60s is
/// counted, not re-written; the count flushes ahead of the
/// next different line. Pure decision, unit-tested.
class RepeatThrottle {
  String _last = '';
  int _suppressed = 0;

  /// Returns (writeThisLine, suppressedToFlushFirst).
  (bool, int) decide(String message, bool withinWindow) {
    if (withinWindow && message == _last) {
      _suppressed++;
      return (false, 0);
    }
    final flush = _suppressed;
    _suppressed = 0;
    _last = message;
    return (true, flush);
  }
}

class DiagnosticsLog {
  bool enabled = true;
  File? _file;
  final List<String> _buffer = [];
  int _bufferedBytes = 0;
  final RepeatThrottle _throttle = RepeatThrottle();
  DateTime? _lastWrittenAt;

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
      final now = DateTime.now();
      final within = _lastWrittenAt != null &&
          now.difference(_lastWrittenAt!) <
              const Duration(seconds: 60);
      final (write, suppressed) = _throttle.decide(message, within);
      if (suppressed > 0) {
        _queue('diagnostics repeat throttle: $suppressed '
            'identical line(s) suppressed in the last minute');
      }
      if (write) {
        _lastWrittenAt = now;
        _queue(message);
      }
    } catch (_) {}
  }

  void _queue(String message) {
    final line = formatLogLine(DateTime.now(), redactSensitive(message));
    _buffer.add(line);
    _bufferedBytes += line.length + 1;
    if (_buffer.length >= _flushLineThreshold ||
        _bufferedBytes >= _flushByteThreshold) {
      flush();
    }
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

  /// Whole current log (buffer flushed first), for Copy Log /
  /// Send log (both trim to their newest-lines budget).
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

/// Sanitize one log line for sharing/logging outside the app:
/// profile paths, UNC hosts, credentials, IPs, camera URLs.
String sanitizeLogLine(String line) {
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
String sendLogIssueUrl(String log, String version,
    {String healthSummary = ''}) {
  const maxUrl = 6000;
  final base = 'https://github.com/shawnrodis/UtilityCloset/issues/new'
      '?title=${Uri.encodeComponent('Log report (Utility Closet $version)')}'
      '&body=';
  String body(String tail, bool truncated) =>
      'What happened:\n\n\n---\n'
      '${healthSummary.isEmpty ? '' : '${sanitizeLogLine(healthSummary)}\n'}'
      'Utility Closet $version\n'
      'OS: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}\n\n'
      'Diagnostics log${truncated ? ' (newest lines only — Copy Log grabs the newest ~24,000 characters)' : ''}:\n'
      '```\n$tail\n```\n';
  final lines = log.split('\n').map(sanitizeLogLine).toList();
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

/// Copy Log budget: the newest whole lines that fit in about
/// this many characters, header included. The persistent log
/// can be ~1 MB; pasting all of it into a chat/issue is useless
/// and can fail outright, so Copy Log takes the newest tail.
const int copyLogMaxChars = 24000;

/// Build the Copy Log clipboard text from [log]: a header naming
/// when it was copied and how many of the total lines are
/// included, then the newest whole lines that fit the budget.
/// Every line is sanitized the same way Send log sanitizes
/// (profile paths, UNC hosts, credentials, IPs, camera URLs),
/// even though the persistent log was already redacted at write
/// time — the in-app log fallback is not. A single newest line
/// longer than the whole budget is tail-truncated (marked with
/// an ellipsis) rather than copying nothing. Pure and testable.
({String text, int copiedLines, int totalLines}) buildCopyLog(
  String log, {
  DateTime? now,
  int maxChars = copyLogMaxChars,
  String healthSummary = '',
}) {
  final when = now ?? DateTime.now();
  final trimmed = log.trimRight();
  final lines = trimmed.isEmpty
      ? const <String>[]
      : trimmed.split('\n').map(sanitizeLogLine).toList();
  final health =
      healthSummary.isEmpty ? '' : sanitizeLogLine(healthSummary);
  String header(int n) =>
      'Utility Closet diagnostics (copied ${when.toIso8601String()}, '
      'newest $n of ${lines.length} lines)';
  if (lines.isEmpty) {
    return (
      text: '${health.isEmpty ? '' : '$health\n'}${header(0)}\n(log is empty)',
      copiedLines: 0,
      totalLines: 0
    );
  }
  // Reserve room for the health line + header (the header
  // length depends on the counts, so budget against the
  // widest it can get). The health line is first and is
  // never the part trimmed away.
  final budget = maxChars -
      header(lines.length).length -
      1 -
      (health.isEmpty ? 0 : health.length + 1);
  final kept = <String>[];
  var used = 0;
  for (var i = lines.length - 1; i >= 0; i--) {
    final cost = lines[i].length + (kept.isEmpty ? 0 : 1);
    if (used + cost > budget) break;
    kept.insert(0, lines[i]);
    used += cost;
  }
  if (kept.isEmpty) {
    final tail = lines.last;
    final cut = budget > 1 ? tail.substring(tail.length - (budget - 1)) : '';
    kept.add('…$cut');
  }
  return (
    text: '${health.isEmpty ? '' : '$health\n'}'
        '${header(kept.length)}\n${kept.join('\n')}',
    copiedLines: kept.length,
    totalLines: lines.length,
  );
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

// --- Health summary, update preflight, UI stall watchdog ---
//
// Instrumentation added 2026-12-30: a one-line health summary
// first in copied/shared logs, a warn-only pre-update
// free-disk + clock-skew check, and a deduped UI stall
// watchdog. All pure decision/format helpers here; main.dart
// wires them to the Log page, the updater, and a UI-isolate
// timer, and the Rust core supplies free-disk bytes and the
// GitHub Date header epoch.

String _flatField(String value, int maxChars) {
  final flat = value.replaceAll(_flatNewlines, ' ').trim();
  return flat.length > maxChars ? flat.substring(0, maxChars) : flat;
}

/// One-line health summary, first line of every copied/shared
/// log (Copy Log, Send log, Export bundle, crash report) so
/// the reader knows the app, build, OS, session age, update
/// state, and recent error load before reading any log lines.
String healthSummaryLine({
  required String version,
  required String os,
  required Duration uptime,
  required String updateState,
  required int recentErrors,
  String app = 'UtilityCloset',
}) =>
    'health: app=${_flatField(app, 40)} '
    'version=${_flatField(version, 24)} '
    'os=${_flatField(os, 80)} '
    'uptime_s=${uptime.inSeconds} '
    'update=${_flatField(updateState, 80)} '
    'recent_errors=$recentErrors';

final RegExp _recentErrorRe =
    RegExp(r'\b(error|failed|failure|failures|crash|crashed)\b',
        caseSensitive: false);

/// Error-ish lines among the newest [maxLines] lines.
/// Word-boundary matched, so heartbeat fields like
/// failed_count=0 do not count.
int countRecentErrors(String log, {int maxLines = 200}) {
  final lines = log.trimRight().split('\n');
  final recent =
      lines.length <= maxLines ? lines : lines.sublist(lines.length - maxLines);
  return recent.where((l) => _recentErrorRe.hasMatch(l)).length;
}

/// Epoch seconds from an HTTP Date header (GitHub's answer),
/// or null when missing/unparseable. HttpDate.parse handles
/// the IMF-fixdate GitHub sends.
int? parseHttpDateEpoch(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  try {
    return HttpDate.parse(header.trim()).millisecondsSinceEpoch ~/ 1000;
  } catch (_) {
    return null;
  }
}

String _fmtBytes(int? bytes) {
  if (bytes == null) return 'unknown';
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)}GiB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(0)}MiB';
}

/// Warn-only pre-update check, logged before a download /
/// install and never blocking it: free disk on the temp
/// volume (installer download) and the install volume
/// (install + rollback backup), and local clock skew vs
/// GitHub's Date header (a skewed clock breaks TLS and
/// update timestamps, but the install still proceeds).
/// Low disk warns below 4x the asset + 64 MiB (128 MiB when
/// the asset size is unknown); skew warns past 120 s.
String updatePreflightLine({
  int? tempFreeBytes,
  int? installFreeBytes,
  int assetSize = 0,
  int? clockSkewSeconds,
}) {
  final needed =
      assetSize > 0 ? assetSize * 4 + 64 * 1024 * 1024 : 128 * 1024 * 1024;
  final warnings = <String>[
    if (tempFreeBytes != null && tempFreeBytes < needed)
      'low temp disk (${_fmtBytes(tempFreeBytes)} free, '
          'want ~${_fmtBytes(needed)})',
    if (installFreeBytes != null && installFreeBytes < needed)
      'low install disk (${_fmtBytes(installFreeBytes)} free, '
          'want ~${_fmtBytes(needed)})',
    if (clockSkewSeconds != null && clockSkewSeconds.abs() > 120)
      'clock skew ${clockSkewSeconds}s vs GitHub '
          '(check the system clock)',
  ];
  return '${warnings.isEmpty ? '' : 'WARNING: '}'
      'update preflight (warn-only, install proceeds): '
      'temp_free=${_fmtBytes(tempFreeBytes)} '
      'install_free=${_fmtBytes(installFreeBytes)} '
      'asset_bytes=$assetSize '
      'clock_skew_s=${clockSkewSeconds ?? 'unknown'} '
      'warnings=${warnings.isEmpty ? 'none' : warnings.join('; ')}';
}

/// UI stall watchdog decision: a [tickInterval] timer on the
/// UI isolate ticks late only when the isolate was blocked
/// (or the machine slept). A gap past tick + [stallThreshold]
/// is one stall; repeats inside [dedupeWindow] are counted,
/// not re-logged, and the count rides the next logged stall.
class StallWatchdog {
  StallWatchdog({
    this.tickInterval = const Duration(milliseconds: 500),
    this.stallThreshold = const Duration(seconds: 2),
    this.dedupeWindow = const Duration(seconds: 60),
  });
  final Duration tickInterval;
  final Duration stallThreshold;
  final Duration dedupeWindow;
  int? _lastTickMs;
  int? _lastLoggedMs;
  int _suppressed = 0;

  /// Returns (gapMs, suppressedSinceLastLog) when this tick
  /// should be logged, else null.
  (int, int)? tick(int nowMs) {
    final last = _lastTickMs;
    _lastTickMs = nowMs;
    if (last == null) return null;
    final gap = nowMs - last;
    if (gap <= tickInterval.inMilliseconds + stallThreshold.inMilliseconds) {
      return null;
    }
    final logged = _lastLoggedMs;
    if (logged != null && nowMs - logged < dedupeWindow.inMilliseconds) {
      _suppressed++;
      return null;
    }
    _lastLoggedMs = nowMs;
    final suppressed = _suppressed;
    _suppressed = 0;
    return (gap, suppressed);
  }
}
