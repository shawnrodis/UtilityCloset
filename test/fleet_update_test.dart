import 'package:utility_closet_flutter/fleet_update.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('UpdatePauseState', () {
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);

    test('paused only at two failures and before expiry', () {
      const one = UpdatePauseState(
          fingerprint: 'a|1|t|sha256:x',
          failedCount: 1,
          blockedUntilEpoch: 1700003600);
      expect(one.isPausedAt(now), isFalse);
      const two = UpdatePauseState(
          fingerprint: 'a|1|t|sha256:x',
          failedCount: 2,
          blockedUntilEpoch: 1700003600);
      expect(two.isPausedAt(now), isTrue);
      // Expiry reached: the pause is over, never permanent.
      expect(
          two.isPausedAt(
              DateTime.fromMillisecondsSinceEpoch(1700003600000)),
          isFalse);
      // Legacy block with no expiry recorded still pauses until
      // the next check stamps a bounded one.
      const legacy =
          UpdatePauseState(fingerprint: 'a|1|t|sha256:x', failedCount: 3);
      expect(legacy.isPausedAt(now), isTrue);
      expect(const UpdatePauseState().isPausedAt(now), isFalse);
    });

    test('fromMap reads the persisted Rust fields', () {
      final state = UpdatePauseState.fromMap({
        'failed_fingerprint': 'UtilityCloset-Setup-v1.2.6.exe|10|t|sha256:abcdef0123456789',
        'failed_count': 2,
        'failed_blocked_until': 1700003600,
      });
      expect(state.failedCount, 2);
      expect(state.blockedUntilEpoch, 1700003600);
      expect(state.isPausedAt(now), isTrue);
    });

    test('heartbeat fields carry the persisted pause', () {
      const state = UpdatePauseState(
        fingerprint:
            'UtilityCloset-Setup-v1.2.6.exe|10|2026-12-30|sha256:abcdef0123456789',
        failedCount: 2,
        blockedUntilEpoch: 1700003600,
      );
      final fields = state.heartbeatFields(now);
      expect(fields, contains('update_paused=true'));
      expect(fields, contains('failed_count=2'));
      expect(fields, contains('paused_until_epoch=1700003600'));
      expect(fields, contains('digest=abcdef012345'));
      expect(const UpdatePauseState().heartbeatFields(now),
          contains('update_paused=false failed_count=0'));
    });
  });

  group('PauseLogGate', () {
    test('logs once per fingerprint+expiry, repeats are quiet', () {
      final gate = PauseLogGate();
      const pause = UpdatePauseState(
          fingerprint: 'a|1|t|sha256:x',
          failedCount: 2,
          blockedUntilEpoch: 1700003600);
      expect(gate.shouldLog(pause), isTrue);
      // Every periodic check for hours: same pause, no re-log.
      for (var i = 0; i < 24; i++) {
        expect(gate.shouldLog(pause), isFalse);
      }
      // A renewed expiry is a new pause and logs again.
      const renewed = UpdatePauseState(
          fingerprint: 'a|1|t|sha256:x',
          failedCount: 2,
          blockedUntilEpoch: 1700086400);
      expect(gate.shouldLog(renewed), isTrue);
      // A re-uploaded build (new fingerprint) logs again.
      const reuploaded = UpdatePauseState(
          fingerprint: 'a|2|t|sha256:y',
          failedCount: 2,
          blockedUntilEpoch: 1700086400);
      expect(gate.shouldLog(reuploaded), isTrue);
      expect(gate.shouldLog(reuploaded), isFalse);
    });
  });

  group('evaluateLaunchingRealityState', () {
    final now = DateTime.utc(2026, 12, 30, 12);

    Map<String, dynamic> state({
      Object? generatedAt,
      Object? lastSuccessAt,
      Object? staleReason,
      List<dynamic>? apps,
    }) =>
        {
          'generated_at':
              generatedAt ?? now.subtract(const Duration(minutes: 5)).toIso8601String(),
          'catalog': {
            'last_success_at': lastSuccessAt ??
                now.subtract(const Duration(minutes: 10)).toIso8601String(),
            'stale_reason': staleReason,
          },
          'apps': apps ??
              [
                {
                  'id': 'utilitycloset',
                  'label': 'Utility Closet',
                  'installed_version': '1.2.6',
                  'latest_version': '1.2.6',
                  'update_state': 'current',
                },
              ],
        };

    LaunchingRealityDecision evaluate(Object? decoded) =>
        evaluateLaunchingRealityState(decoded,
            now: now, appVersion: '1.2.6');

    test('fresh current defers', () {
      final d = evaluate(state());
      expect(d.defer, isTrue);
      expect(d.reason, 'fresh_current');
    });

    test('fresh owed defers, including a same-version patch', () {
      final d = evaluate(state(apps: [
        {
          'id': 'utility-closet',
          'label': 'Utility Closet',
          'installed_version': '1.2.6',
          'latest_version': '1.2.7',
          'update_state': 'owed',
        },
      ]));
      expect(d.defer, isTrue);
      expect(d.reason, 'fresh_owed');
      final patch = evaluate(state(apps: [
        {
          'id': 'other',
          'label': 'Utility Closet',
          'installed_version': 'v1.2.6',
          'latest_version': 'v1.2.6',
          'update_state': 'owed',
        },
      ]));
      expect(patch.defer, isTrue);
    });

    test('epoch timestamps, seconds and milliseconds, are read', () {
      final generated = now.subtract(const Duration(minutes: 1));
      final success = now.subtract(const Duration(minutes: 2));
      final d = evaluate(state(
        generatedAt: generated.millisecondsSinceEpoch ~/ 1000,
        lastSuccessAt: success.millisecondsSinceEpoch,
      ));
      expect(d.defer, isTrue);
    });

    test('stale state or catalog does not defer', () {
      expect(
          evaluate(state(
                  generatedAt: now
                      .subtract(const Duration(minutes: 21))
                      .toIso8601String()))
              .defer,
          isFalse);
      expect(
          evaluate(state(
                  lastSuccessAt: now
                      .subtract(const Duration(minutes: 31))
                      .toIso8601String()))
              .defer,
          isFalse);
      expect(evaluate(state(staleReason: 'github unreachable')).defer,
          isFalse);
      expect(evaluate(state(staleReason: '')).defer, isTrue);
      // Far-future timestamps are untrusted, not fresh.
      expect(
          evaluate(state(
                  generatedAt:
                      now.add(const Duration(hours: 2)).toIso8601String()))
              .defer,
          isFalse);
    });

    test('missing, malformed, or unlisted state does not defer', () {
      expect(evaluate(null).defer, isFalse);
      expect(evaluate('junk').defer, isFalse);
      expect(evaluate({}).defer, isFalse);
      expect(evaluate(state(apps: [])).defer, isFalse);
      expect(
          evaluate(state(apps: [
            {
              'id': 'homestead',
              'label': 'Homestead',
              'installed_version': '1.2.6',
              'latest_version': '1.2.6',
              'update_state': 'current',
            },
          ])).defer,
          isFalse);
    });

    test('unknown update states do not defer', () {
      for (final updateState in ['unknown', 'error', 'checking', '']) {
        final d = evaluate(state(apps: [
          {
            'id': 'utilitycloset',
            'label': 'Utility Closet',
            'installed_version': '1.2.6',
            'latest_version': '1.2.6',
            'update_state': updateState,
          },
        ]));
        expect(d.defer, isFalse, reason: updateState);
      }
    });

    test('inconsistent entries do not defer', () {
      Map<String, dynamic> entry(String installed, String latest,
              String updateState) =>
          {
            'id': 'utilitycloset',
            'label': 'Utility Closet',
            'installed_version': installed,
            'latest_version': latest,
            'update_state': updateState,
          };
      // Launching Reality lags the running build.
      expect(evaluate(state(apps: [entry('1.2.5', '1.2.5', 'current')])).defer,
          isFalse);
      // Current but a newer latest is listed.
      expect(evaluate(state(apps: [entry('1.2.6', '1.2.7', 'current')])).defer,
          isFalse);
      // Owed a downgrade.
      expect(evaluate(state(apps: [entry('1.2.6', '1.2.5', 'owed')])).defer,
          isFalse);
      expect(evaluate(state(apps: [entry('', '1.2.6', 'current')])).defer,
          isFalse);
      expect(evaluate(state(apps: [entry('1.2.6', '', 'current')])).defer,
          isFalse);
    });
  });

  group('launchingRealityStateCandidates', () {
    test('default is Documents/Launching Reality/state.json', () {
      expect(
        launchingRealityStateCandidates(
            documentsDir: r'C:\Users\x\Documents', separator: r'\'),
        [r'C:\Users\x\Documents\Launching Reality\state.json'],
      );
      expect(launchingRealityStateCandidates(), isEmpty);
    });

    test('override replaces the default, no fallback', () {
      expect(
        launchingRealityStateCandidates(
            overrideDir: r'D:\lr',
            applicationSupportDir: '/Users/x/Library/Application Support',
            documentsDir: r'C:\Users\x\Documents',
            separator: r'\'),
        [r'D:\lr\state.json', r'D:\lr\Launching Reality\state.json'],
      );
      expect(
        launchingRealityStateCandidates(
            overrideDir: r'D:\lr\state.json', separator: r'\'),
        [r'D:\lr\state.json'],
      );
    });

    test('macOS: Application Support first, Documents fallback', () {
      expect(
        launchingRealityStateCandidates(
            applicationSupportDir: '/Users/x/Library/Application Support',
            documentsDir: '/Users/x/Documents'),
        [
          '/Users/x/Library/Application Support/Launching Reality/state.json',
          '/Users/x/Documents/Launching Reality/state.json',
        ],
      );
      // Application Support alone still yields its candidate;
      // blank values are ignored.
      expect(
        launchingRealityStateCandidates(
            applicationSupportDir: '/Users/x/Library/Application Support',
            documentsDir: '  '),
        ['/Users/x/Library/Application Support/Launching Reality/state.json'],
      );
      expect(
        launchingRealityStateCandidates(
            applicationSupportDir: ' ', documentsDir: '/Users/x/Documents'),
        ['/Users/x/Documents/Launching Reality/state.json'],
      );
    });
  });

  group('DeferralLogGate and deferredCheckDelay', () {
    test('deferral logs on change, then at most hourly', () {
      final gate = DeferralLogGate();
      final t0 = DateTime.utc(2026, 12, 30, 12);
      expect(gate.shouldLog('current@1.2.6', t0), isTrue);
      expect(
          gate.shouldLog(
              'current@1.2.6', t0.add(const Duration(minutes: 10))),
          isFalse);
      expect(
          gate.shouldLog(
              'current@1.2.6', t0.add(const Duration(minutes: 59))),
          isFalse);
      expect(
          gate.shouldLog('owed@1.2.7', t0.add(const Duration(minutes: 11))),
          isTrue);
      expect(
          gate.shouldLog(
              'owed@1.2.7', t0.add(const Duration(hours: 1, minutes: 11))),
          isTrue);
    });

    test('deferred delay adds up to ~5 minutes of jitter', () {
      const base = Duration(minutes: 10);
      expect(deferredCheckDelay(base, 0), base);
      expect(deferredCheckDelay(base, 1),
          const Duration(minutes: 15));
      expect(deferredCheckDelay(base, 0.5),
          const Duration(minutes: 12, seconds: 30));
      expect(deferredCheckDelay(base, 2),
          const Duration(minutes: 15));
    });
  });
}
