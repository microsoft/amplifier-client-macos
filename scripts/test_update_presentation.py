"""Source wiring checks; not native menu or real Sparkle acceptance."""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]


class UpdatePresentationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.main = (ROOT / 'Sources/AmplifierApp/main.swift').read_text()
        cls.refresh = cls.main.split('private func refreshLocalService(', 1)[1].split(
            'private func refreshMaintenance(', 1)[0]

    def test_menu_entry_keeps_a_confirmed_snapshot_and_status(self):
        self.assertIn('func menuWillOpen(_ menu: NSMenu) { refreshLocalService() }', self.main)
        # No unconditional clearing before the selected installation is checked.
        preflight = self.refresh.split('let service: RegisteredService', 1)[0]
        self.assertNotIn('localSnapshot = nil', preflight)
        self.assertIn('if localSnapshot?.installation != local { localSnapshot = nil;', self.refresh)
        self.assertIn('if localSnapshot == nil {\n'
                      '            localStatus = "This Mac: checking service…"', self.refresh)
        self.assertIn('if localStatus != previousStatus || localServiceActions != previousActions {', self.refresh)

    def test_cached_actions_and_host_readiness_survive_observation(self):
        actions = self.main.split('private var localServiceActions:', 1)[1].split(
            'func menuWillOpen', 1)[0]
        self.assertNotIn('!observingLocalService', actions)
        self.assertIn('!localOperation', actions)
        self.assertIn('snapshot.installation == local', actions)

    def test_observation_throttles_only_recent_success_for_same_installation(self):
        self.assertIn('force: Bool = false', self.refresh)
        self.assertIn('if !force, let lastLocalObservation, localSnapshot != nil,', self.refresh)
        self.assertIn('(0..<5).contains(Date().timeIntervalSince(lastLocalObservation))', self.refresh)
        self.assertLess(self.refresh.index('if !force,'), self.refresh.index('Task.detached'))
        self.assertIn('localSnapshot = observed; lastLocalObservation = Date()', self.refresh)
        failure = self.refresh.split('} catch {')[-1]
        self.assertIn('localSnapshot = nil; lastLocalObservation = nil', failure)

    def test_wake_and_completed_registration_force_observation(self):
        self.assertIn('func wake() { connect(); refreshLocalService(force: true) }', self.main)
        self.assertIn('if registeredLocal { refreshLocalService(force: true) }', self.main)

    def test_service_mutation_invalidates_older_inflight_observation(self):
        self.assertIn('lastLocalObservation = nil; localServiceRevision += 1', self.main)
        self.assertIn('let revision = localServiceRevision', self.refresh)
        # Both success and failure must ignore a read predating a mutation.
        self.assertEqual(self.refresh.count('guard revision == localServiceRevision else { return }'), 2)
        self.assertIn('localSnapshot = after; lastLocalObservation = Date()', self.main)

    def test_checks_probe_but_install_and_pending_continuation_stay_interactive(self):
        maintenance = self.main.split('private func performMaintenance(', 1)[1].split(
            'private var nativeRestartRefusal:', 1)[0]
        self.assertIn('if updater.awaitingRelaunch { updater.check(); return }', maintenance)
        self.assertIn('if check { updater.checkSilently() } else { updater.check() }', maintenance)

    def test_maintenance_publishes_progress_before_starting_async_work(self):
        maintenance = self.main.split('private func performMaintenance(', 1)[1].split(
            'private var nativeRestartRefusal:', 1)[0]
        progress = 'maintenanceMessage = check ? "Checking Amplifier updates…" : "Starting Amplifier update…"'
        self.assertLess(maintenance.index('maintenanceBusy = true'), maintenance.index(progress))
        self.assertLess(maintenance.index(progress), maintenance.index('allSettings.forEach'))
        self.assertLess(maintenance.index('allSettings.forEach'), maintenance.index('Task {'))
        self.assertLess(maintenance.index('Task {'), maintenance.index('await Task.detached'))
        # The app menu and shared Settings Check both reach this same owner.
        menu = self.main.split('@objc private func showUpdateSettings()', 1)[1].split(
            '\n    }', 1)[0]
        self.assertIn('performMaintenance(check: true)', menu)
        self.assertIn('checkAmplifierUpdate: { [weak self] in self?.performMaintenance(check: true) }', self.main)

    def test_silent_checks_publish_before_channel_or_sparkle_work(self):
        updater = (ROOT / 'Sources/AmplifierApp/AppUpdater.swift').read_text()
        silent = updater.split('func checkSilently()', 1)[1].split('func check(', 1)[0]
        self.assertLess(silent.index('summary = "Checking app updates…"'), silent.index('changed?()'))
        self.assertLess(silent.index('changed?()'), silent.index('updater.checkForUpdateInformation()'))
        self.assertIn('beginChannelRead(.information, waitingForSession: false)', silent)
        channel = updater.split('private func beginChannelRead(', 1)[1].split(
            'private func continueChannelCheck()', 1)[0]
        self.assertLess(channel.index('summary = "Reading this installation’s update channel…"'),
                        channel.index('changed?()'))
        self.assertLess(channel.index('changed?()'), channel.index('Task {'))


if __name__ == '__main__':
    unittest.main()