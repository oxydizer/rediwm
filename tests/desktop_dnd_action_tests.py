#!/usr/bin/env python3
"""Synthetic Wayland trace regression tests for Desktop DnD action matching."""
import unittest

from desktop_dnd_qualification import parse_drop_actions


class DropActionTests(unittest.TestCase):
    def test_outbound_uses_entered_offer_not_last_unrelated_action(self):
        lines = [
            '[101.1] wl_data_offer#7.action(2)',
            '[101.2] wl_data_offer#8.action(1)',
            '[101.3] wl_data_device#3.enter(12, wl_surface#4, 0, 0, wl_data_offer#7)',
            '[101.4] wl_data_device#3.drop()',
        ]
        self.assertEqual(parse_drop_actions(lines, outbound=True), [2])

    def test_outbound_action_update_and_leave(self):
        lines = [
            'wl_data_offer@8.action(1)',
            'wl_data_device@3.enter(4, wl_surface@1, 1, 2, wl_data_offer@8)',
            'wl_data_device@3.leave()',
            'wl_data_offer@9.action(2)',
            'wl_data_device@3.enter(5, wl_surface@1, 1, 2, wl_data_offer@9)',
            'wl_data_device@3.drop()',
        ]
        self.assertEqual(parse_drop_actions(lines, outbound=True), [2])

    def test_no_drop_cannot_pass(self):
        self.assertEqual(parse_drop_actions(['wl_data_offer#8.action(1)'], outbound=True), [])

    def test_unresolved_offer_is_inconclusive(self):
        self.assertEqual(parse_drop_actions(['wl_data_device#3.drop()'], outbound=True), [None])

    def test_inbound_uses_matching_source_object(self):
        lines = [
            'wl_data_source#4.action(2)',
            'wl_data_source#5.action(1)',
            'wl_data_source#4.dnd_drop_performed()',
        ]
        self.assertEqual(parse_drop_actions(lines, outbound=False), [2])


if __name__ == "__main__":
    unittest.main()
