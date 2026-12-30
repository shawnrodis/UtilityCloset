// Unit tests for the diagnostics log in lib/diagnostics.dart:
// rotation cap, single-line formatting, buffered append, the
// on/off toggle, and that logging failures never throw.
// Run with: flutter test (CI runs this in windows.yml).

import 'dart:convert';
import 'dart:io';

import 'package:utility_closet_flutter/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  sendLogTests();
  copyLogTests();
  instrumentationTests();
  fingerprintTests();
  group('trimLogToCap', () {
    test('content under the cap is unchanged', () {
      expect(trimLogToCap('a\nb\n', 1024), 'a\nb\n');
    });
    test('keeps newest whole lines within the cap', () {
      final content = List.generate(100, (i) => 'line-$i').join('\n');
      final trimmed = trimLogToCap(content, 64);
      expect(utf8.encode(trimmed).length, lessThanOrEqualTo(64));
      expect(trimmed.endsWith('line-99'), isTrue);
      expect(trimmed.contains('line-0\n'), isFalse);
    });
    test('a single enormous line is truncated, not kept whole', () {
      final trimmed = trimLogToCap('x' * 10000, 100);
      expect(utf8.encode(trimmed).length, lessThanOrEqualTo(100));
    });
  });

  group('RepeatThrottle', () {
    test('identical lines count, different line flushes', () {
      final throttle = RepeatThrottle();
      expect(throttle.decide('a', true), (true, 0));
      expect(throttle.decide('a', true), (false, 0));
      expect(throttle.decide('a', true), (false, 0));
      expect(throttle.decide('b', true), (true, 2));
      expect(throttle.decide('b', false), (true, 0));
    });
  });

  group('formatLogLine', () {
    test('flattens newlines so entries cannot be forged', () {
      final line = formatLogLine(DateTime(2026, 12, 19), 'a\nb\r\nc');
      expect(line.contains('\n'), isFalse);
      expect(line.endsWith('a b c'), isTrue);
    });
  });

  group('DiagnosticsLog', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('diag_test_');
      file = File('${dir.path}/log.txt');
    });
    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('buffers then appends on flush', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('hello');
      expect(file.existsSync(), isFalse);
      log.flush();
      expect(file.readAsStringSync(), contains('hello'));
      log.log('again');
      log.flush();
      final text = file.readAsStringSync();
      expect(text, contains('hello'));
      expect(text, contains('again'));
    });

    test('disabled log writes nothing', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: false);
      log.log('secret');
      log.flush();
      expect(file.existsSync(), isFalse);
      expect(log.readAll(), '');
    });

    test('toggling off leaves a marker, then stops', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('before');
      log.setEnabled(false);
      log.log('after');
      log.flush();
      final text = file.readAsStringSync();
      expect(text, contains('before'));
      expect(text, contains('turned off'));
      expect(text, isNot(contains('after')));
    });

    test('rotation keeps the file at or under the cap', () {
      // Pre-fill past the cap, then write: oldest lines drop.
      final filler = List.generate(60000, (i) => 'old line $i padding')
          .join('\n');
      file.writeAsStringSync('$filler\n');
      expect(file.lengthSync(), greaterThan(diagnosticsMaxBytes));
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('newest entry');
      log.flush();
      expect(file.lengthSync(), lessThanOrEqualTo(diagnosticsMaxBytes));
      expect(file.readAsStringSync(), contains('newest entry'));
    });

    test('unwritable path never throws', () {
      final bad = File(dir.path); // a directory: writes must fail soft
      final log = DiagnosticsLog()..init(bad, loggingEnabled: true);
      log.log('x');
      log.flush(); // must not throw
      expect(log.readAll(), isA<String>());
    });

    test('log lines redact profile paths and UNC hosts', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log(r'failed C:\Users\someone\Docs\a.pdf on \\NASBOX\share\b.pdf');
      final text = log.readAll();
      expect(text, isNot(contains('someone')));
      expect(text, isNot(contains('NASBOX')));
      expect(text, contains('a.pdf'));
    });

    test('tail returns only the newest lines', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      for (var i = 0; i < 10; i++) {
        log.log('entry $i');
      }
      final tail = log.tail(maxLines: 3);
      expect(tail, contains('entry 9'));
      expect(tail, isNot(contains('entry 0')));
    });

    test('readAll flushes the buffer first', () {
      final log = DiagnosticsLog()..init(file, loggingEnabled: true);
      log.log('buffered line');
      expect(log.readAll(), contains('buffered line'));
    });
  });

  group('redactSensitive', () {
    test('env profile paths become ~ / %APPDATA%', () {
      final out = redactSensitive(
        r'C:\Users\bob\AppData\Roaming\App\x.log and C:\Users\bob\a.txt',
        env: {
          'USERPROFILE': r'C:\Users\bob',
          'APPDATA': r'C:\Users\bob\AppData\Roaming',
        },
      );
      expect(out, isNot(contains('bob')));
      expect(out, contains(r'%APPDATA%'));
    });
    test('mac home paths are redacted', () {
      expect(redactSensitive('/Users/bob/Downloads/a.txt', env: {}),
          '/Users/<user>/Downloads/a.txt');
    });
  });

  group('writeCrashReport', () {
    test('timestamped name, never overwrites, redacted, has tail', () {
      final dir = Directory.systemTemp.createTempSync('crash_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final when = DateTime(2026, 12, 27, 1, 2, 3);
      final a = writeCrashReport(
        dir: dir,
        appName: 'UtilityCloset',
        version: '1.2.6',
        kind: 'test',
        error: r'boom in C:\Users\bob\x',
        stack: StackTrace.current,
        logTail: 'last log line',
        now: when,
      );
      final b = writeCrashReport(
        dir: dir,
        appName: 'UtilityCloset',
        version: '1.2.6',
        kind: 'test',
        error: 'boom again',
        now: when,
      );
      expect(a, isNotNull);
      expect(b, isNotNull);
      expect(a!.path, endsWith('UtilityCloset-crash-20261227-010203.log'));
      expect(b!.path, endsWith('UtilityCloset-crash-20261227-010203-2.log'));
      final body = a.readAsStringSync();
      expect(body, contains('version: 1.2.6'));
      expect(body, contains('last log line'));
      expect(body, isNot(contains(r'C:\Users\bob')));
    });
  });

  group('CrashThrottle', () {
    test('dedupes same signature and caps per session', () {
      final t = CrashThrottle(maxPerSession: 2);
      final now = DateTime(2026, 12, 27);
      expect(t.allow('a', now), isTrue);
      expect(t.allow('a', now.add(const Duration(seconds: 5))), isFalse);
      expect(t.allow('b', now), isTrue);
      expect(t.allow('c', now), isFalse);
    });
  });
}

void sendLogTests() {
  group('sendLogIssueUrl', () {
    test('keeps newest lines within the URL budget', () {
      final log = List.generate(
              500, (i) => '2026-12-27 event number $i with some detail text')
          .join('\n');
      final url = sendLogIssueUrl(log, '1.2.6');
      expect(url.length, lessThanOrEqualTo(6000));
      expect(
          url,
          startsWith(
              'https://github.com/shawnrodis/UtilityCloset/issues/new?title='));
      expect(url, contains('event%20number%20499'));
      expect(url, isNot(contains('event%20number%200%20')));
      expect(url, contains('newest%20lines%20only'));
    });

    test('redacts again and handles empty', () {
      final url = sendLogIssueUrl(
          r'login token=abc123 from 192.168.1.50 at C:\Users\someone\file',
          '1.2.6');
      expect(url, isNot(contains('abc123')));
      expect(url, isNot(contains('192.168')));
      expect(url, isNot(contains('someone')));
      expect(sendLogIssueUrl('', '1.2.6'), contains('log%20is%20empty'));
    });
  });
}

void fingerprintTests() {
  group('fingerprintShort', () {
    test('names asset, update time and digest prefix', () {
      expect(
          fingerprintShort(
              'UtilityCloset-Setup-v1.2.6.exe|123|2026-12-27T00:00:00Z|sha256:abcdef0123456789'),
          'UtilityCloset-Setup-v1.2.6.exe@2026-12-27T00:00:00Z digest=abcdef012345');
      expect(fingerprintShort(''), 'none recorded');
    });
  });
}

void copyLogTests() {
  group('buildCopyLog', () {
    final now = DateTime(2026, 12, 28, 11, 5, 6);

    test('header plus newest whole lines within ~24k chars', () {
      final log = List.generate(
              2000, (i) => '2026-12-28 event number $i with some detail text')
          .join('\n');
      final copy = buildCopyLog(log, now: now);
      expect(copy.text.length, lessThanOrEqualTo(copyLogMaxChars));
      expect(copy.totalLines, 2000);
      expect(copy.copiedLines, lessThan(2000));
      expect(
          copy.text,
          startsWith('Utility Closet diagnostics (copied '
              '2026-12-28T11:05:06.000, newest ${copy.copiedLines} '
              'of 2000 lines)\n'));
      expect(copy.text, contains('event number 1999'));
      expect(copy.text, isNot(contains('event number 0 ')));
      // Whole lines only: every line after the header is a
      // complete original line.
      for (final line in copy.text.split('\n').skip(1)) {
        expect(line, matches(RegExp(r'^2026-12-28 event number \d+ with some detail text$')));
      }
    });

    test('short log is copied whole and sanitized', () {
      final copy = buildCopyLog(
          r'failed C:\Users\someone\Docs\a.pdf token=abc123 from 192.168.1.50',
          now: now);
      expect(copy.copiedLines, 1);
      expect(copy.totalLines, 1);
      expect(copy.text, contains('newest 1 of 1 lines'));
      expect(copy.text, isNot(contains('someone')));
      expect(copy.text, isNot(contains('abc123')));
      expect(copy.text, isNot(contains('192.168')));
      expect(copy.text, contains('a.pdf'));
    });

    test('empty log and one enormous line', () {
      final empty = buildCopyLog('', now: now);
      expect(empty.copiedLines, 0);
      expect(empty.text, contains('(log is empty)'));
      final huge = buildCopyLog('x' * 100000, now: now);
      expect(huge.text.length, lessThanOrEqualTo(copyLogMaxChars));
      expect(huge.copiedLines, 1);
    });
  });
}


void instrumentationTests() {
  group('health summary', () {
    test('one line with app/version/os/uptime/update/errors', () {
      final line = healthSummaryLine(
        version: '1.2.6',
        os: 'windows "Windows 11" 10.0',
        uptime: const Duration(seconds: 3661),
        updateState: 'paused failed_count=2',
        recentErrors: 3,
      );
      expect(line, startsWith('health: app=UtilityCloset version=1.2.6 '));
      expect(line, contains('uptime_s=3661'));
      expect(line, contains('update=paused failed_count=2'));
      expect(line, endsWith('recent_errors=3'));
      expect(line.contains('\n'), isFalse);
    });

    test('countRecentErrors is word-boundary, newest lines only', () {
      final log = [
        'heartbeat failed_count=0 update_failures=0',
        'ERROR: download failed',
        'update check failed (periodic)',
        'all good',
      ].join('\n');
      expect(countRecentErrors(log), 2);
      final many = List.generate(300, (i) => i < 250 ? 'ERROR old $i' : 'ok $i')
          .join('\n');
      expect(countRecentErrors(many), 150);
    });

    test('health is first in Copy Log and Send log, budget kept', () {
      const health = 'health: app=UtilityCloset version=1.2.6 '
          'os=windows uptime_s=5 update=on recent_errors=0';
      final log = List.generate(2000, (i) => 'event number $i detail').join('\n');
      final copy = buildCopyLog(log, healthSummary: health);
      expect(copy.text.split('\n').first, health);
      expect(copy.text.length, lessThanOrEqualTo(copyLogMaxChars));
      final url = sendLogIssueUrl(log, '1.2.6', healthSummary: health);
      expect(url.length, lessThanOrEqualTo(6000));
      expect(Uri.decodeComponent(url), contains('$health\nUtility Closet'));
    });
  });

  group('update preflight (warn-only)', () {
    test('healthy values warn about nothing', () {
      final line = updatePreflightLine(
        tempFreeBytes: 50 * 1024 * 1024 * 1024,
        installFreeBytes: 50 * 1024 * 1024 * 1024,
        assetSize: 10 * 1024 * 1024,
        clockSkewSeconds: 3,
      );
      expect(line, startsWith('update preflight (warn-only'));
      expect(line, contains('warnings=none'));
      expect(line, contains('clock_skew_s=3'));
    });

    test('low disk and skewed clock warn, unknowns do not', () {
      final line = updatePreflightLine(
        tempFreeBytes: 10 * 1024 * 1024,
        assetSize: 10 * 1024 * 1024,
        clockSkewSeconds: -3600,
      );
      expect(line, startsWith('WARNING: update preflight'));
      expect(line, contains('low temp disk'));
      expect(line, contains('clock skew -3600s'));
      expect(line, contains('install_free=unknown'));
      expect(updatePreflightLine(), contains('warnings=none'));
    });

    test('parses GitHub Date header', () {
      expect(parseHttpDateEpoch('Wed, 30 Dec 2026 18:30:32 GMT'),
          DateTime.utc(2026, 12, 30, 18, 30, 32).millisecondsSinceEpoch ~/ 1000);
      expect(parseHttpDateEpoch(null), isNull);
      expect(parseHttpDateEpoch('not a date'), isNull);
    });
  });

  group('StallWatchdog', () {
    test('logs >2s stall once, dedupes repeats with count', () {
      final w = StallWatchdog();
      expect(w.tick(0), isNull); // first tick arms
      expect(w.tick(500), isNull);
      expect(w.tick(1000), isNull);
      // 3.5s gap: blocked >2s past the 500ms tick.
      expect(w.tick(4500), (3500, 0));
      // Repeat stall inside a minute: suppressed.
      expect(w.tick(8000), isNull);
      expect(w.tick(500 + 8000), isNull);
      // After the dedupe window the next stall logs with count.
      expect(w.tick(8000 + 61000), (60500, 1));
    });

    test('normal jitter never logs', () {
      final w = StallWatchdog();
      var t = 0;
      w.tick(t);
      for (var i = 0; i < 20; i++) {
        t += 700;
        expect(w.tick(t), isNull);
      }
    });
  });
}
