"""Cursor Overlay: nakładka przyciągająca wzrok do kursora podczas udostępniania ekranu (macOS).

Wtyczka liczy pozycje kursorów we współrzędnych okna (View.text_to_window) i wysyła je
do helpera (helper/main.swift), który dodaje położenie okna na ekranie i rysuje animację.
"""
import json
import os
import time
import subprocess
import threading

import sublime
import sublime_plugin

PKG_DIR = os.path.dirname(os.path.abspath(__file__))
HELPER_PATH = os.path.join(PKG_DIR, "helper", "bin", "cursor-overlay-helper")
SETTINGS_FILE = "CursorOverlay.sublime-settings"
STATUS_KEY = "cursor_overlay"
POLL_MS = 50
MAX_RESTARTS = 3

_enabled = False
_proc = None
_restarts = 0
_generation = 0
_last_sent = None
_last_sel = None
_paused_until = 0.0      # do tej chwili (time.monotonic) nakładka jest ukryta, np. przy scroll_lines
_paused = False
SCROLL_PAUSE_S = 0.4     # tyle po ostatnim scroll_lines nakładka wraca


def settings():
    return sublime.load_settings(SETTINGS_FILE)


def log(message):
    print("[CursorOverlay] " + message)


# --- helper ---------------------------------------------------------------

def _pump_stderr(proc):
    for raw in iter(proc.stderr.readline, b""):
        log("helper: " + raw.decode("utf-8", "replace").rstrip())


def helper_running():
    return _proc is not None and _proc.poll() is None


def start_helper():
    global _proc
    if helper_running():
        return True
    if sublime.platform() != "osx":
        sublime.error_message("Cursor Overlay działa tylko na macOS.")
        return False
    if not os.path.exists(HELPER_PATH):
        sublime.error_message(
            "Brak helpera:\n{}\n\nZbuduj go poleceniem helper/build.sh.".format(HELPER_PATH))
        return False
    _proc = subprocess.Popen(
        [HELPER_PATH],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    threading.Thread(target=_pump_stderr, args=(_proc,), daemon=True).start()
    send_config()
    return True


def send(message):
    global _proc, _restarts
    if not helper_running():
        if not _enabled or _restarts >= MAX_RESTARTS:
            return
        _restarts += 1
        log("helper nie działa, uruchamiam ponownie ({}/{})".format(_restarts, MAX_RESTARTS))
        if not start_helper():
            return
        _write({"type": "show"})
    _write(message)


def _write(message):
    global _proc
    try:
        _proc.stdin.write((json.dumps(message) + "\n").encode("utf-8"))
        _proc.stdin.flush()
    except (OSError, AttributeError) as e:
        log("zapis do helpera nieudany: {}".format(e))
        _proc = None


def stop_helper():
    global _proc
    proc, _proc = _proc, None
    if proc is None:
        return
    try:
        proc.stdin.write(b'{"type": "quit"}\n')
        proc.stdin.flush()
        proc.stdin.close()
        proc.wait(timeout=1)
    except Exception:
        proc.kill()


# Wartości, których brakuje we wpisie stylu (np. w stylu użytkownika), według rodzaju.
STYLE_DEFAULTS = {
    "line": {
        "color": "#5ac8fa", "width": 3, "opacity": 0.4,
        "draw_ms": 140, "vanish_ms": 130,
        "thin_out": True, "shrink_from_tail": True, "fade_out": False,
        "landing": "rings", "sound": "none",
        "arc_height": 0.2, "arc_min_lines": 1.2, "arc_max_lines": 2.5,
        "side_height": 0.2, "side_min_lines": 1.5, "side_max_lines": 3,
    },
    "rainbow": {
        "opacity": 0.4, "vanish_ms": 260, "landing": "cloud", "sound": "none",
        "arc_height": 0.2, "arc_min_lines": 1.2, "arc_max_lines": 2.5,
        "side_height": 0.2, "side_min_lines": 1.5, "side_max_lines": 3,
    },
}


def all_styles():
    """Style do wyboru: najpierw wbudowane ("styles"), potem użytkownika ("user_styles").
    Styl użytkownika o tej samej nazwie zastępuje wbudowany na jego miejscu."""
    s = settings()
    result = []
    for entry in list(s.get("styles", [])) + list(s.get("user_styles", [])):
        if not isinstance(entry, dict) or not entry.get("name"):
            continue
        name = str(entry["name"])
        for i, existing in enumerate(result):
            if existing["name"].lower() == name.lower():
                result[i] = entry
                break
        else:
            result.append(entry)
    return result


def current_style():
    """Wpis wybranego stylu ("style" to nazwa), uzupełniony wartościami domyślnymi rodzaju."""
    styles = all_styles()
    wanted = str(settings().get("style", "")).lower()
    entry = next((e for e in styles if e["name"].lower() == wanted), None)
    if entry is None:
        # starsze ustawienia: "style": "line" / "rainbow" oznaczało rodzaj
        entry = next((e for e in styles if e.get("kind") == wanted), None)
    if entry is None:
        if wanted:
            log("nie ma stylu o nazwie {!r}, używam pierwszego".format(settings().get("style")))
        entry = styles[0] if styles else {"name": "Line", "kind": "line"}
    kind = entry.get("kind", "line")
    if kind not in STYLE_DEFAULTS:
        log("nieznany rodzaj {!r} w stylu {!r}, używam \"line\"".format(kind, entry["name"]))
        kind = "line"
    style = dict(STYLE_DEFAULTS[kind])
    style.update(entry)
    style["kind"] = kind
    # starsze klucze: "landing_rings": true/false, "sound": true/false
    if "landing" not in entry and "landing_rings" in entry:
        style["landing"] = "rings" if entry["landing_rings"] else "none"
    if style.get("landing") in (False, None):
        style["landing"] = "none"
    if style.get("sound") is True:
        style["sound"] = "chimes" if kind == "rainbow" else "cartoon"
    if style.get("sound") in (False, None):
        style["sound"] = "none"
    return style


def send_config():
    s = settings()
    st = current_style()
    send({
        "type": "config",
        "kind": st["kind"],
        "color": st.get("color", "#5ac8fa"),
        "width": float(st.get("width", 3)) * _ui_scale,
        "sound": str(st["sound"]),
        "landing": str(st["landing"]),
        "opacity": float(st["opacity"]),
        "draw_ms": float(st.get("draw_ms", 140)),
        "vanish_ms": float(st["vanish_ms"]),
        "thin_out": bool(st.get("thin_out", False)),
        "shrink_from_tail": bool(st.get("shrink_from_tail", False)),
        "fade_out": bool(st.get("fade_out", False)),
        "arc_height": float(st["arc_height"]),
        "arc_min_lines": float(st["arc_min_lines"]),
        "arc_max_lines": float(st["arc_max_lines"]),
        "side_height": float(st["side_height"]),
        "side_min_lines": float(st["side_min_lines"]),
        "side_max_lines": float(st["side_max_lines"]),
        "min_distance_em": float(s.get("min_distance_em", 2.5)),
        "title_offset": _optional_float(s.get("title_offset")),
        "crosshair": bool(s.get("crosshair", False)),
        "only_when_frontmost": bool(s.get("only_when_frontmost", True)),
    })


def _optional_float(value):
    """None albo "auto" -> None (helper liczy sam), w przeciwnym razie liczba."""
    if value is None or value == "auto":
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        log("title_offset musi być liczbą albo \"auto\", jest: {!r}".format(value))
        return None


# --- kursory --------------------------------------------------------------

def is_main_view(view):
    if view is None or view.settings().get("is_widget"):
        return False
    window = view.window()
    return window is not None and window.active_view() == view


# Współrzędne z API (text_to_window, args["event"]) są w DIP, a przy ui_scale != 1
# jeden DIP to ui_scale punktów ekranu (zmierzone: ui_scale 1.5 na macOS 26).
# ui_scale działa dopiero po restarcie Sublime, więc czytamy go raz, przy starcie wtyczki.
_ui_scale = 1.0


def read_ui_scale():
    global _ui_scale
    try:
        value = float(sublime.load_settings("Preferences.sublime-settings").get("ui_scale", 1.0))
    except (TypeError, ValueError):
        value = 1.0
    _ui_scale = value if value > 0 else 1.0


def to_points(x, y):
    return x * _ui_scale, y * _ui_scale


def cursor_points(view):
    """Środki kursorów w układzie okna (y w dół). Powyżej limitu tylko kursor główny."""
    sel = list(view.sel())
    if len(sel) > settings().get("max_cursors", 10):
        sel = sel[:1]
    visible = view.visible_region()
    half_line = view.line_height() / 2
    points = []
    for region in sel:
        if not visible.contains(region.b):
            continue
        x, y = to_points(*view.text_to_window(region.b))
        points.append([round(x, 1), round(y + half_line * _ui_scale, 1)])
    return points


def push(view):
    """Wysyła pozycje kursorów, jeśli się zmieniły.

    Animacja należy się tylko wtedy, gdy zmieniło się zaznaczenie. Gdy zmieniło się
    samo położenie na ekranie (przewinięcie), helper tylko przesuwa punkty. O tym decyduje
    porównanie zaznaczenia, a nie to, kto wywołał push (zdarzenie czy timer): timer co 50 ms
    potrafi zauważyć nowe zaznaczenie przed zdarzeniem i wtedy animacja by przepadła.
    """
    global _last_sent, _last_sel
    if not _enabled or not is_main_view(view):
        return
    sel = (view.id(), tuple((r.a, r.b) for r in view.sel()))
    if _paused:
        _last_sel = sel   # zmiana zaznaczenia w czasie przerwy nie da ogona po powrocie
        return
    points = cursor_points(view)
    key = (view.id(), view.viewport_position(), tuple(tuple(p) for p in points))
    if key == _last_sent and sel == _last_sel:
        return
    selection_changed = sel != _last_sel
    _last_sent = key
    _last_sel = sel
    send({
        "type": "cursors",
        "pid": os.getppid(),   # host wtyczek jest procesem potomnym Sublime Text
        "view": view.id(),
        "em": view.em_width() * _ui_scale,
        "line_h": view.line_height() * _ui_scale,
        "cursors": points,
        "scroll": not selection_changed,
    })


def is_scroll_command(name):
    """Komenda przewijania, przy której nakładka się chowa. Sprawdzamy nazwę komendy z
    klawisza, bo scroll_lines wywołane z innej komendy (np. z własnej komendy użytkownika) nie
    przechodzi przez on_text_command. Dokładne nazwy, nie fragmenty: scroll_extend
    przesuwa kursor i ma rysować ogon."""
    return name in settings().get("pause_on_commands", ["scroll_lines"])


def pause_for_scroll(view):
    """Przewijanie scroll_lines: ukryj nakładkę i pokaż ją z powrotem chwilę po ostatnim
    przewinięciu, bez animacji ogona."""
    global _paused, _paused_until
    _paused_until = time.monotonic() + SCROLL_PAUSE_S
    if not _paused:
        _paused = True
        send({"type": "hide"})
        sublime.set_timeout(lambda: _resume_after_scroll(_generation), int(SCROLL_PAUSE_S * 1000))


def _resume_after_scroll(generation):
    global _paused, _last_sent
    if generation != _generation or not _paused:
        return
    left = _paused_until - time.monotonic()
    if left > 0:
        sublime.set_timeout(lambda: _resume_after_scroll(generation), int(left * 1000) + 10)
        return
    _paused = False
    if not _enabled:
        return
    _last_sent = None
    send({"type": "show"})
    window = sublime.active_window()
    if window is not None:
        push(window.active_view())


def _tick(generation):
    if not _enabled or generation != _generation:
        return
    window = sublime.active_window()
    if window is not None:
        push(window.active_view())
    sublime.set_timeout(lambda: _tick(generation), POLL_MS)


def update_status(view):
    if view is None:
        return
    if _enabled:
        view.set_status(STATUS_KEY, "● Nakładka")
    else:
        view.erase_status(STATUS_KEY)


def update_all_statuses():
    for window in sublime.windows():
        for view in window.views():
            update_status(view)


def set_enabled(on):
    global _enabled, _generation, _restarts, _last_sent, _last_sel, _paused
    if on == _enabled:
        return
    if on:
        _restarts = 0
        if not start_helper():
            return
        _enabled = True
        _last_sent = None
        _last_sel = None
        _paused = False
        send({"type": "show"})
        _generation += 1
        _tick(_generation)
    else:
        _enabled = False
        # helper kończy pracę, żeby po przebudowaniu wystarczyło wyłączyć i włączyć nakładkę
        stop_helper()
    update_all_statuses()


# --- komendy i zdarzenia -------------------------------------------------

class CursorOverlayToggleCommand(sublime_plugin.ApplicationCommand):
    def run(self, enable=None):
        set_enabled(not _enabled if enable is None else bool(enable))

    def is_checked(self, enable=None):
        return _enabled


KIND_NAMES = {"line": "linia", "rainbow": "tęcza"}


class CursorOverlayChooseStyleCommand(sublime_plugin.WindowCommand):
    """Wybór stylu po nazwie (wbudowane i użytkownika) z podglądem: przesuwanie po liście
    od razu zmienia styl, Enter zapisuje, Esc przywraca poprzedni. Podczas wyboru
    przeskakuj kursorem, żeby zobaczyć animację."""

    def run(self):
        s = settings()
        original = s.get("style", "")
        styles = all_styles()
        if not styles:
            sublime.status_message("Cursor Overlay: brak stylów w ustawieniach")
            return
        names = [e["name"] for e in styles]
        user = {str(e.get("name", "")).lower() for e in s.get("user_styles", []) if isinstance(e, dict)}
        items = []
        for e in styles:
            kind = KIND_NAMES.get(e.get("kind", "line"), e.get("kind", ""))
            annotation = "własny" if e["name"].lower() in user else ""
            items.append(sublime.QuickPanelItem(e["name"], details=e.get("description", ""),
                                                annotation=" · ".join(x for x in (kind, annotation) if x)))
        if not _enabled:
            set_enabled(True)

        def preview(index):
            if index >= 0:
                s.set("style", names[index])   # bez zapisu: on_change wyśle config do helpera

        def done(index):
            if index < 0:
                s.set("style", original)
            else:
                s.set("style", names[index])
                sublime.save_settings(SETTINGS_FILE)

        current = current_style()["name"].lower()
        selected = next((i for i, n in enumerate(names) if n.lower() == current), 0)
        self.window.show_quick_panel(items, done, selected_index=selected, on_highlight=preview)


class CursorOverlayDebugCommand(sublime_plugin.WindowCommand):
    """Wypisuje do konsoli dane do kalibracji współrzędnych (spike A z planu)."""

    def run(self):
        view = self.window.active_view()
        if view is None:
            return
        self.window.run_command("show_panel", {"panel": "console"})
        log("pid hosta wtyczek: {}, pid rodzica (Sublime?): {}".format(os.getpid(), os.getppid()))
        log("line_height: {}, em_width: {}, ui_scale: {}".format(
            view.line_height(), view.em_width(), _ui_scale))
        log("viewport_position: {}, viewport_extent: {}".format(
            view.viewport_position(), view.viewport_extent()))
        log("lewy górny róg viewportu w oknie: {}".format(
            view.layout_to_window(view.viewport_position())))
        for i, region in enumerate(view.sel()):
            log("kursor {}: punkt {}, text_to_window {}".format(
                i, region.b, view.text_to_window(region.b)))
        if start_helper():
            send({"type": "debug"})


class CursorOverlayListener(sublime_plugin.EventListener):
    def on_text_command(self, view, command_name, args):
        if _enabled and is_scroll_command(command_name) and is_main_view(view):
            pause_for_scroll(view)
            return None
        # Kliknięcie myszą w tekst: punkt kliknięcia we współrzędnych okna. Helper porównuje go
        # z położeniem myszy na ekranie i sam wyznacza wysokość paska tytułu (kalibracja).
        if not _enabled or command_name != "drag_select" or not is_main_view(view):
            return None
        event = (args or {}).get("event") or {}
        if "x" in event and "y" in event:
            x, y = to_points(float(event["x"]), float(event["y"]))
            send({"type": "click", "x": x, "y": y})
        return None

    def on_selection_modified(self, view):
        if _enabled:
            # chwila na przewinięcie widoku za kursorem, zanim policzymy pozycję
            sublime.set_timeout(lambda: push(view), 16)

    def on_activated_async(self, view):
        update_status(view)
        push(view)


def plugin_loaded():
    read_ui_scale()
    settings().add_on_change(STATUS_KEY, send_config)


def plugin_unloaded():
    global _enabled
    _enabled = False
    settings().clear_on_change(STATUS_KEY)
    stop_helper()
    update_all_statuses()
