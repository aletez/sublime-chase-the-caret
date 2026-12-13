"""Spike A: zrzut pozycji kursorów (text_to_window) i danych okna do pliku JSON.

Uruchomienie z powłoki:
    subl --command 'cursor_overlay_spike_dump {"path": "/tmp/x.json"}'
"""
import json
import os
import sys

import sublime
import sublime_plugin


def _cursor_info(view):
    out = []
    for i, region in enumerate(view.sel()):
        x, y = view.text_to_window(region.b)
        row, col = view.rowcol(region.b)
        out.append({"i": i, "pt": region.b, "row": row, "col": col, "x": x, "y": y})
    return out


class CursorOverlaySpikeDumpCommand(sublime_plugin.WindowCommand):
    def run(self, path):
        view = self.window.active_view()
        data = {
            "python": sys.version,
            "pid": os.getpid(),
            "ppid": os.getppid(),
            "window_id": self.window.id(),
            "view_id": view.id() if view else None,
            "line_height": view.line_height() if view else None,
            "em_width": view.em_width() if view else None,
            "viewport_position": view.viewport_position() if view else None,
            "viewport_extent": view.viewport_extent() if view else None,
            "layout_extent": view.layout_extent() if view else None,
            "origin_window": view.text_to_window(0) if view else None,
            "layout_to_window_00": view.layout_to_window((0, 0)) if view else None,
            "cursors": _cursor_info(view) if view else [],
        }
        with open(path, "w") as f:
            json.dump(data, f, indent=2)
        sublime.status_message("cursor overlay spike: zapisano " + path)
