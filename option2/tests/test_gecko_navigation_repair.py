"""Regression guards for the Firefox/Gecko navigation bridge and source overlay."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
ENGINE = (ROOT / "Client/GeckoTabEngine.swift").read_text()
OVERLAY = (ROOT / "tools/apply_client_overlay.py").read_text()


def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class GeckoNavigationRepairTests(unittest.TestCase):
    def test_initial_blank_never_replaces_requested_url(self):
        location = section(ENGINE, "fileprivate func locationChanged", "fileprivate func progressChanged")
        self.assertIn('url.absoluteString == "about:blank", requestedURL?.absoluteString != "about:blank"', location)
        self.assertLess(location.index('url.absoluteString == "about:blank"'), location.index('currentURL = url'))

    def test_page_start_does_not_restart_navigation(self):
        start = section(ENGINE, "fileprivate func pageStarted", "fileprivate func locationChanged")
        self.assertNotIn("session.load(", start)
        self.assertIn("applySettings(for: url)", start)

    def test_native_homepage_does_not_block_first_web_request(self):
        load = section(ENGINE, "func load(_ url:", "private func startPendingNavigation")
        self.assertIn("startPendingNavigation(bypassCache: bypassCache)", load)
        self.assertNotIn("if isVisible", load)
        activation = section(ENGINE, "private func updateActivation", "var interactionState")
        self.assertIn("loading && !committedNavigation", activation)

    def test_restore_validates_history_and_does_not_double_load(self):
        restore = section(ENGINE, "func restore(interactionState", "private func armWatchdog")
        self.assertIn("state.history.indices.contains(index)", restore)
        self.assertIn("expectedURL == nil || expectedURL == url", restore)
        pending = section(ENGINE, "private func startPendingNavigation", "func goBack()")
        self.assertIn("session.restoreState(state)", pending)
        self.assertIn("} else {", pending)
        self.assertIn("session.load(", pending)
        self.assertIn("gecko.restore(interactionState: interactionState, expectedURL: url) { return }", OVERLAY)

    def test_old_session_events_are_discarded(self):
        bridge = section(ENGINE, "private func onMain(session:", "// ProgressDelegate")
        self.assertIn("ObjectIdentifier(engine.session) == sessionID", bridge)
        self.assertIn("geckoView.session = nil", ENGINE)

    def test_watchdog_is_generation_bound_and_recovery_bounded(self):
        watchdog = section(ENGINE, "private func armWatchdog", "private func showFirefoxInternalPage")
        self.assertIn("self.navigationGeneration == generation", watchdog)
        self.assertIn("!self.committedNavigation", watchdog)
        self.assertIn("Task.isCancelled", watchdog)
        recovery = section(ENGINE, "fileprivate func recoverFromContentProcessLoss", "// MARK: User agent")
        self.assertIn("recoveryAttempts < 1", recovery)
        self.assertIn("recoveryAttempts += 1", recovery)

    def test_web_surface_is_relaid_out_and_closed(self):
        self.assertIn("gecko?.layoutSurface()", OVERLAY)
        self.assertIn("host.bringSubviewToFront(geckoView)", ENGINE)
        self.assertIn("webView?.gecko?.close()", OVERLAY)

    def test_zombie_reload_is_webkit_only(self):
        self.assertIn('if webView.gecko == nil && webView.url == nil', OVERLAY)
        self.assertIn("updateInContentHomePanel(gecko.currentURL ?? selectedTab.url)", OVERLAY)


if __name__ == "__main__":
    unittest.main()
