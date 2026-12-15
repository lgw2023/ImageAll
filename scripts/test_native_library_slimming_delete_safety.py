#!/usr/bin/env python3
"""Source-wiring guard; does not compile SwiftUI or touch a media library.

Run the native counterpart on macOS in an isolated test library with generated
folder and PhotoKit fixtures and a fake/observed removal port, not daily data:
  1. Open an analysis group with ordinary recycle confirmation enabled.
     Delete, forward Delete, and Quick Look must all offer recoverable recycle.
     Confirm one generated item and restore it. Repeat with the preference to
     skip small ordinary recycle confirmations: only a recoverable command is
     allowed. Simulate full recycle storage: retain the original, with no
     space-first delete command.
  2. Open the explicit permanent confirmation from the advanced menu, the
     ordinary gallery, a batch plan, and the recycle bin. On presentation,
     keyboard focus must be on Cancel. Invoke Return, keypad Enter, and Escape
     on separate presentations. Each must close without a removal call, or
     purging a recycle entry. Immediately repeat with fresh fixtures.
  3. In a separate fixture explicitly activate each destructive confirmation
     button. Only then may it dispatch the corresponding removal command.
     Mixed batches: file original is removed only on the explicit path;
     Apple Photos still goes to system Recently Deleted; protected favorites
     remain protected by the existing backend rules.
"""

import os
from pathlib import Path
import unittest


REPO = Path(os.environ.get("IMAGEALL_SOURCE_ROOT", Path(__file__).resolve().parents[1]))
SLIMMING = (REPO / "ImageAll/App/LibrarySlimmingWorkspaceUI.swift").read_text(encoding="utf-8")
WORKSPACE = (REPO / "ImageAll/App/LibraryWorkspace.swift").read_text(encoding="utf-8")


def section(text, start, end):
    start_at = text.index(start)
    return text[start_at:text.index(end, start_at + len(start))]


class DeleteSafetyTests(unittest.TestCase):
    def test_delete_keys_and_preview_send_only_recoverable_recycle(self):
        for key in ('.delete', 'KeyEquivalent("\\u{7F}")', '.deleteForward'):
            self.assertTrue(f".onKeyPress({key}, action: handleMoveToRecycleKeyPress)" in SLIMMING, key)
        handler = section(SLIMMING, "private func handleMoveToRecycleKeyPress", "private func handlePreviewSpaceKeyPress")
        self.assertIn("requestMoveToRecycleFromPreview()", handler)
        self.assertIn("requestMoveToRecycleConfirmation()", handler)
        self.assertNotIn("requestFastDelete", handler)
        self.assertIn("onRequestRecycle: requestMoveToRecycleFromPreview", SLIMMING)
        preview = section(SLIMMING, "private func requestMoveToRecycleFromPreview", "private func requestFastDeleteConfirmation")
        self.assertIn("requestMoveToRecycleConfirmation()", preview)
        self.assertNotIn("confirmFastDelete", preview)

    def test_primary_action_is_recoverable_and_advanced_action_is_explicit(self):
        primary = section(SLIMMING, "if model.selectedLibrarySlimmingCluster != nil {", "showsAnalysisNavigator.toggle()")
        menu_at = primary.index("Menu {")
        self.assertIn("requestMoveToRecycleConfirmation()", primary[:menu_at])
        self.assertNotIn("requestFastDeleteConfirmation()", primary[:menu_at])
        self.assertIn('Button("永久删除文件夹原件…", role: .destructive)', primary[menu_at:])
        self.assertIn("requestFastDeleteConfirmation()", primary[menu_at:])
        recycle = section(WORKSPACE, "func moveSelectedLibrarySlimmingMembersToRecycle", "func deleteSelectedLibrarySlimmingMembersImmediately")
        permanent = section(WORKSPACE, "func deleteSelectedLibrarySlimmingMembersImmediately", "func deleteSelectedAssetsImmediately")
        self.assertIn("removalMode: .recoverableRecycle", recycle)
        self.assertNotIn(".releaseSourceSpace", recycle)
        self.assertIn("removalMode: .releaseSourceSpace", permanent)

    def test_return_and_initial_focus_belong_to_cancel_in_irreversible_sheets(self):
        sheets = [
            ("struct LibraryFastDeleteConfirmationSheet", "private struct LibrarySlimmingPurgeConfirmationSheet"),
            ("private struct LibrarySlimmingPurgeConfirmationSheet", "struct LibrarySlimmingCleanupMemberPresentation"),
            ("struct LibrarySlimmingIdenticalCleanupConfirmationSheet", "private struct CleanupMetricCard"),
        ]
        for start, end in sheets:
            with self.subTest(sheet=start):
                ui = section(SLIMMING, start, end)
                self.assertEqual(ui.count(".keyboardShortcut(.defaultAction)"), 1)
                self.assertRegex(ui, r'Button\("取消", role: \.cancel, action: cancel\)\s+\.focused\(\$cancelButtonFocused\)\s+\.keyboardShortcut\(\.defaultAction\)')
                self.assertIn(".defaultFocus($cancelButtonFocused, true, priority: .userInitiated)", ui)
                self.assertIn(".onExitCommand(perform: cancel)", ui)
                self.assertRegex(ui, r'private func cancel\(\) \{\s+onCancel\(\)\s+dismiss\(\)\s+\}')

    def test_explicit_gallery_purge_and_plan_actions_keep_their_own_targets(self):
        gallery = section(WORKSPACE, '.sheet(isPresented: $showSelectedAssetDeleteConfirmation)', '.toolbar {')
        self.assertIn("LibraryFastDeleteConfirmationSheet(", gallery)
        self.assertIn("await model.deleteSelectedAssetsImmediately()", gallery)
        self.assertIn("LibrarySlimmingPurgeConfirmationSheet(", SLIMMING)
        self.assertIn("await model.purgeLibrarySlimmingRecycleEntry(id)", SLIMMING)
        plan = section(SLIMMING, "struct LibrarySlimmingIdenticalCleanupConfirmationSheet", "private struct CleanupMetricCard")
        self.assertIn('Button("执行永久删除", role: .destructive)', plan)
        self.assertIn("onFastDelete()", plan)
        self.assertIn("onRecoverableRecycle()", plan)


if __name__ == "__main__":
    unittest.main()
