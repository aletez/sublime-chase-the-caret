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


def send_config():
    s = settings()
    send({
        "type": "config",
        "style": s.get("style", "line"),
        "color": s.get("color", "#5ac8fa"),
        "width": float(s.get("width", 3)) * _ui_scale,
        "sound": bool(s.get("sound", False)),
        "landing_rings": bool(s.get("landing_rings", True)),
        "opacity": float(s.get("opacity", 0.4)),
        "duration_ms": float(s.get("duration_ms", 400)),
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
    klawisza, bo scroll_lines wywołane z innej komendy (np. własnej scroll_both) nie
    przechodzi przez on_text_command. Dokładne nazwy, nie fragmenty: scroll_extend
    przesuwa kursor i ma rysować ogon."""
    return name in settings().get("pause_on_commands", ["scroll_lines", "scroll_both"])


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


STYLES = [
    ("rainbow", "Tęcza", "tęcza stałej szerokości zakończona pikselową chmurką"),
    ("line", "Linia", "biegnie łukiem, potem cienieje i skraca się od tyłu (kolor i grubość w ustawieniach)"),
]


class CursorOverlayChooseStyleCommand(sublime_plugin.WindowCommand):
    """Wybór stylu z podglądem: przesuwanie po liście od razu zmienia styl, Enter zapisuje,
    Esc przywraca poprzedni. Podczas wyboru przeskakuj kursorem, żeby zobaczyć animację."""

    def run(self):
        s = settings()
        original = s.get("style", "line")
        keys = [k for k, _, _ in STYLES]
        items = [sublime.QuickPanelItem(name, details=desc) for _, name, desc in STYLES]
        if not _enabled:
            set_enabled(True)

        def preview(index):
            if index >= 0:
                s.set("style", keys[index])   # bez zapisu: on_change wyśle config do helpera

        def done(index):
            if index < 0:
                s.set("style", original)
            else:
                s.set("style", keys[index])
                sublime.save_settings(SETTINGS_FILE)

        selected = keys.index(original) if original in keys else 0
        self.window.show_quick_panel(items, done, selected_index=selected, on_highlight=preview)


class CursorOverlayToggleLandingRingsCommand(sublime_plugin.ApplicationCommand):
    """Włącza i wyłącza kręgi w miejscu, gdzie ląduje linia."""

    def run(self):
        s = settings()
        s.set("landing_rings", not s.get("landing_rings", True))
        sublime.save_settings(SETTINGS_FILE)
        sublime.status_message("Cursor Overlay: kręgi lądowania {}".format(
            "włączone" if s.get("landing_rings") else "wyłączone"))

    def is_checked(self):
        return bool(settings().get("landing_rings", True))


class CursorOverlayToggleSoundCommand(sublime_plugin.ApplicationCommand):
    """Włącza i wyłącza dźwięk tęczy (dzwoneczki w locie, pyknięcie chmurki)."""

    def run(self):
        s = settings()
        s.set("sound", not s.get("sound", False))
        sublime.save_settings(SETTINGS_FILE)
        sublime.status_message("Cursor Overlay: dźwięk tęczy {}".format(
            "włączony" if s.get("sound") else "wyłączony"))

    def is_checked(self):
        return bool(settings().get("sound", False))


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
