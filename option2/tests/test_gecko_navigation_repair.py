"""Regression checks for the actual native Gecko surface ownership and paint recovery."""
from pathlib import Path
import unittest
ROOT = Path(__file__).resolve().parents[1]
ENGINE = (ROOT / "Client/GeckoTabEngine.swift").read_text()
OVERLAY = (ROOT / "tools/apply_client_overlay.py").read_text()

def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]

class GeckoNavigationRepairTests(unittest.TestCase):
    def test_initial_blank_does_not_replace_requested_url(self):
        location = section(ENGINE, "fileprivate func locationChanged", "fileprivate func progressChanged")
        self.assertIn('url.absoluteString == "about:blank", requestedURL?.absoluteString != "about:blank"', location)
        self.assertLess(location.index('url.absoluteString == "about:blank"'), location.index('currentURL = url'))

    def test_native_content_controller_owns_surface(self):
        self.assertNotIn("host.addSubview(geckoView)", ENGINE)
        self.assertIn("container.addSubview(geckoView)", ENGINE)
        self.assertIn("gecko.mount(in: view)", OVERLAY)
        self.assertIn("gecko?.unmount()", OVERLAY)

    def test_load_after_visible_nonzero_surface(self):
        pending = section(ENGINE, "private func startPendingNavigation", "func goBack()")
        self.assertIn("surfaceContainer?.window != nil", pending)
        self.assertIn("geckoView.bounds.width > 0", pending)
        self.assertLess(pending.index("layoutSurface()"), pending.index("session.load("))
        self.assertIn("browser?.prepareGeckoNavigation(host)", ENGINE)
        self.assertIn("surfaceDidLayout()", OVERLAY)

    def test_no_background_session_launch_from_restore(self):
        pending = section(ENGINE, "private func startPendingNavigation", "func goBack()")
        self.assertIn("isVisible, isMounted", pending)
        self.assertIn("previousWebView.gecko?.unmount()", OVERLAY)
        self.assertIn("geckoView.session = nil", ENGINE)

    def test_restore_validates_history_and_does_not_double_load(self):
        restore = section(ENGINE, "func restore(interactionState", "private func armWatchdog")
        self.assertIn("state.history.indices.contains(index)", restore)
        self.assertIn("expectedURL == nil || expectedURL == url", restore)
        self.assertIn("gecko.restore(interactionState: interactionState, expectedURL: url) { return }", OVERLAY)

    def test_actual_paint_not_url_commit_cancels_watchdog(self):
        location = section(ENGINE, "fileprivate func locationChanged", "fileprivate func progressChanged")
        self.assertNotIn("watchdog?.cancel()", location)
        watchdog = section(ENGINE, "private func armWatchdog", "private func showFirefoxInternalPage")
        self.assertIn("!self.hasPainted", watchdog)
        self.assertIn("self.navigationGeneration == generation", watchdog)
        self.assertIn("func onFirstComposite", ENGINE)
        self.assertIn("func onFirstContentfulPaint", ENGINE)
        self.assertIn("if hasPainted ||", ENGINE)

    def test_bounded_recovery_displays_retry(self):
        recovery = section(ENGINE, "fileprivate func recoverFromContentProcessLoss", "// MARK: User agent")
        self.assertIn("recoveryAttempts < 1", recovery)
        self.assertIn("failureLabel.isHidden = false", recovery)
        self.assertIn("retryButton.isHidden = false", recovery)
        self.assertIn("ObjectIdentifier(engine.session) == sessionID", ENGINE)

    def test_homepage_and_zombie_tab_selection(self):
        self.assertIn("if InternalURL.isValid(url: url)", ENGINE)
        self.assertIn("if gecko.hasPendingWebNavigation { showEmbeddedWebview() }", OVERLAY)
        self.assertIn("if webView.gecko == nil && webView.url == nil", OVERLAY)
        self.assertIn("webView.gecko == nil, tab.screenshot == nil", OVERLAY)

if __name__ == "__main__":
    unittest.main()
