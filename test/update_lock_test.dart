import 'package:utility_closet_flutter/update_lock.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('UpdaterButtonLock', () {
    test('first press locks, double-click cannot retrigger', () {
      final lock = UpdaterButtonLock();
      expect(lock.locked, isFalse);
      expect(lock.tryLock('check', 'Checking for updates…'), isTrue);
      expect(lock.locked, isTrue);
      expect(lock.action, 'check');
      // Double-click / second updater button while in flight.
      expect(lock.tryLock('check', 'Checking again…'), isFalse);
      expect(lock.tryLock('reinstall', 'Preparing reinstall…'), isFalse);
      expect(lock.action, 'check');
      expect(lock.progress, 'Checking for updates…');
    });

    test('progress advances only while locked', () {
      final lock = UpdaterButtonLock();
      lock.advance('Downloading…');
      expect(lock.progress, '');
      lock.tryLock('check', 'Checking for updates…');
      lock.advance('Downloading update… 40%');
      expect(lock.progress, 'Downloading update… 40%');
      lock.advance('Update deferred — fullscreen app in foreground');
      expect(lock.locked, isTrue);
    });

    test('unlock records the terminal reason and allows a new press', () {
      final lock = UpdaterButtonLock();
      expect(lock.unlock('up to date'), isFalse);
      lock.tryLock('check', 'Checking for updates…');
      expect(lock.unlock('up to date'), isTrue);
      expect(lock.locked, isFalse);
      expect(lock.terminalReason, 'up to date');
      expect(lock.tryLock('reinstall', 'Preparing reinstall…'), isTrue);
      expect(lock.terminalReason, '');
      expect(lock.unlock('reinstall failed: HTTP 500'), isTrue);
      expect(lock.terminalReason, 'reinstall failed: HTTP 500');
    });
  });
}
