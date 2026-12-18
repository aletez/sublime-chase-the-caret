"""Chase the Caret: an overlay that draws attention to the text cursor during screen sharing (macOS).

The plugin computes cursor positions in window coordinates (View.text_to_window) and sends
them to the helper (helper/main.swift), which adds the window's position on screen and draws
the animation.
"""
import json
import os
import time
import subprocess
import threading

import sublime
import sublime_plugin

PKG_DIR = os.path.dirname(os.path.abspath(__file__))
HELPER_PATH = os.path.join(PKG_DIR, "helper", "bin", "chase-the-caret-helper")
BUILD_SCRIPT = os.path.join(PKG_DIR, "helper", "build.sh")
SETTINGS_FILE = "ChaseTheCaret.sublime-settings"
STATUS_KEY = "chase_the_caret"
POLL_MS = 50
MAX_RESTARTS = 3

_enabled = False
_proc = None
_restarts = 0
_generation = 0
_last_sent = None
_last_sel = None
_paused_until = 0.0      # the overlay stays hidden until this time (time.monotonic), e.g. during scroll_lines
_paused = False
SCROLL_PAUSE_S = 0.4     # the overlay comes back this long after the last scroll_lines


def settings():
    return sublime.load_settings(SETTINGS_FILE)


def log(message):
    print("[ChaseTheCaret] " + message)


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
        sublime.error_message("Chase the Caret works only on macOS.")
        return False
    if not os.path.exists(HELPER_PATH):
        sublime.error_message(
            "Helper not found:\n{}\n\nBuild it with helper/build.sh.".format(HELPER_PATH))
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
    global _restarts
    if not helper_running():
        if not _enabled or _restarts >= MAX_RESTARTS:
            return
        _restarts += 1
        log("helper is not running, restarting it ({}/{})".format(_restarts, MAX_RESTARTS))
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
        log("writing to the helper failed: {}".format(e))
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


# Values for keys missing from a style entry (e.g. a user style), by kind.
STYLE_DEFAULTS = {
    "line": {
        "color": "#5ac8fa", "width": 3, "opacity": 0.4, "draw_ms": 40, "vanish_ms": 130,
        "ending": "thin", "arc": "low", "target": "none", "target_vanish_ms": 700,
        "flight_sound": "none", "target_sound": "none",
    },
    "streaks": {
        "color": "caret", "width": 1.5, "opacity": 0.8, "draw_ms": 50, "vanish_ms": 120,
        "ending": "thin", "arc": "low", "target": "none", "target_vanish_ms": 700,
        "flight_sound": "none", "target_sound": "none",
    },
    "rainbow": {
        "width": 12, "opacity": 0.4, "draw_ms": 40, "vanish_ms": 130, "arc": "low",
        "target": "cloud", "target_vanish_ms": 700,
        "flight_sound": "none", "target_sound": "none",
    },
}


def all_styles():
    """Styles to choose from: built-in ones ("styles") first, then the user's ("user_styles").
    A user style with the same name replaces the built-in one in its place."""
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


OFF = "Off"   # the "style" that turns the overlay off


def style_is_off():
    return str(settings().get("style", "")).lower() == OFF.lower()


def current_style():
    """The selected style's entry ("style" is its name), filled in with the defaults of its kind."""
    styles = all_styles()
    wanted = str(settings().get("style", "")).lower()
    entry = next((e for e in styles if e["name"].lower() == wanted), None)
    if entry is None:
        log("no style named {!r}, using the first one".format(settings().get("style")))
        entry = styles[0] if styles else {"name": "Rainbow", "kind": "rainbow"}
    kind = entry.get("kind", "line")
    if kind not in STYLE_DEFAULTS:
        log("unknown kind {!r} in style {!r}, using \"line\"".format(kind, entry["name"]))
        kind = "line"
    style = dict(STYLE_DEFAULTS[kind], **entry)
    style["kind"] = kind
    return style


def send_config():
    s = settings()
    st = current_style()
    show_target = bool(s.get("show_target", True))
    show_sound = bool(s.get("show_sound", True))
    send({
        "type": "config",
        "kind": st["kind"],
        "color": st.get("color", "#5ac8fa"),
        "width": float(st.get("width", 3)) * _ui_scale,
        # "show_sound": false mutes both sounds; "show_target": false hides the target and its sound
        "flight_sound": str(st["flight_sound"]) if show_sound else "none",
        "target_sound": str(st["target_sound"]) if show_target and show_sound else "none",
        "target": str(st["target"]) if show_target else "none",
        "opacity": float(st["opacity"]),
        "draw_ms": float(st["draw_ms"]),
        "vanish_ms": float(st["vanish_ms"]),
        "target_vanish_ms": float(st["target_vanish_ms"]),
        "ending": str(st.get("ending", "thin")),
        "arc": str(st["arc"]),
        "min_distance_em": float(s.get("min_distance_em", 2.5)),
        "title_offset": _optional_float(s.get("title_offset")),
        "crosshair": bool(s.get("crosshair", False)),
        "only_when_frontmost": bool(s.get("only_when_frontmost", True)),
    })


def _optional_float(value):
    """None or "auto" -> None (the helper works it out itself), otherwise a number."""
    if value is None or value == "auto":
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        log("title_offset must be a number or \"auto\", got: {!r}".format(value))
        return None


# --- cursors --------------------------------------------------------------

def is_main_view(view):
    if view is None or view.settings().get("is_widget"):
        return False
    window = view.window()
    return window is not None and window.active_view() == view


# Coordinates from the API (text_to_window, args["event"]) are in DIP, and with ui_scale != 1
# one DIP is ui_scale screen points (measured with ui_scale 1.5 on macOS 26).
# ui_scale takes effect only after restarting Sublime, so it is read once, when the plugin loads.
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
    """Cursor centres in window coordinates (y down). Above the limit, only the primary cursor."""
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
    """Sends cursor positions if they changed.

    An animation is due only when the selection changed. When only the position on screen
    changed (scrolling), the helper just moves the points. This is decided by comparing the
    selection, not by who called push (event or timer): the 50 ms timer can notice a new
    selection before the event does, and the animation would then be lost.
    """
    global _last_sent, _last_sel
    if not _enabled or not is_main_view(view):
        return
    sel = (view.id(), tuple((r.a, r.b) for r in view.sel()))
    if _paused:
        _last_sel = sel   # a selection change during the pause gives no tail after resuming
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
        "pid": os.getppid(),   # the plugin host is a child process of Sublime Text
        "view": view.id(),
        "em": view.em_width() * _ui_scale,
        "line_h": view.line_height() * _ui_scale,
        "caret_color": caret_color(view),
        "cursors": points,
        "scroll": not selection_changed,
    })


def caret_color(view):
    """The caret color of the view's color scheme (#rrggbb or #rrggbbaa), for "color": "caret"."""
    try:
        return view.style().get("caret")
    except Exception:
        return None


def is_scroll_command(name):
    """A scrolling command that hides the overlay. We check the name of the command bound
    to the key, because scroll_lines run from another command (e.g. a user's own command)
    does not go through on_text_command. Exact names, not fragments: scroll_extend moves
    the cursor and should draw a tail."""
    return name in settings().get("pause_on_commands", ["scroll_lines"])


def pause_for_scroll(view):
    """Scrolling: hide the overlay and show it again shortly after the last scroll,
    without a tail animation."""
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
        view.set_status(STATUS_KEY, "Caret trail: " + current_style()["name"])
    else:
        view.erase_status(STATUS_KEY)


def update_all_statuses():
    for window in sublime.windows():
        for view in window.views():
            update_status(view)


def set_enabled(on, stop=False):
    """Turns the overlay on or off. Off only hides the helper's window and keeps the process:
    starting a helper process can take the focus away from Sublime (e.g. while browsing
    styles in Choose Style, where "Off" and the styles alternate). stop=True also quits
    the helper (before a rebuild)."""
    global _enabled, _generation, _restarts, _last_sent, _last_sel, _paused
    if on == _enabled:
        if stop and not on:
            stop_helper()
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
        if stop:
            stop_helper()
        elif helper_running():
            _write({"type": "hide"})
    update_all_statuses()


# --- commands and events -------------------------------------------------

def sync_enabled():
    """The overlay is on unless the selected style is "Off"."""
    set_enabled(not style_is_off())


def choose_style(name, show_sound=None, show_target=None):
    s = settings()
    if show_sound is not None:
        s.set("show_sound", show_sound)
    if show_target is not None:
        s.set("show_target", show_target)
    s.set("style", name)   # on_change turns the overlay on or off and sends the config
    sublime.save_settings(SETTINGS_FILE)


# Variants offered after a style is chosen: (caption, show_sound, show_target)
VARIANTS = [
    ("Full style", True, True),
    ("No sound", False, True),
    ("No target", True, False),
    ("No sound, no target", False, False),
]


def style_variants(style):
    """The variants that differ for this style: "No sound" only if it has a sound,
    "No target" only if it has a target."""
    has_sound = style["flight_sound"] != "none" or style["target_sound"] != "none"
    has_target = style["target"] != "none"
    return [v for v in VARIANTS if (has_sound or v[1]) and (has_target or v[2])]


class ChaseTheCaretOffCommand(sublime_plugin.ApplicationCommand):
    """Turns the overlay off (selects the "Off" style). Choosing a style turns it on again."""

    def run(self):
        choose_style(OFF)

    def is_enabled(self):
        return not style_is_off()


class ChaseTheCaretToggleTargetCommand(sublime_plugin.ApplicationCommand):
    """Shows or hides the target (the figure where the cursor lands) in every style,
    without making a new style."""

    def run(self):
        s = settings()
        s.set("show_target", not s.get("show_target", True))
        sublime.save_settings(SETTINGS_FILE)
        sublime.status_message("Chase the Caret: target " + ("on" if s.get("show_target") else "off"))

    def is_checked(self):
        return bool(settings().get("show_target", True))


_building = False


class ChaseTheCaretRebuildCommand(sublime_plugin.ApplicationCommand):
    """Stops the helper, rebuilds it with helper/build.sh and turns the overlay back on.
    The build runs in the background; its output goes to the console."""

    def run(self):
        global _building
        if sublime.platform() != "osx":
            sublime.error_message("Chase the Caret works only on macOS.")
            return
        _building = True
        set_enabled(False, stop=True)
        sublime.status_message("Chase the Caret: rebuilding the helper...")
        log("rebuilding the helper: " + BUILD_SCRIPT)
        threading.Thread(target=self._build, daemon=True).start()

    def is_enabled(self):
        return not _building

    def _build(self):
        try:   # which code is being built, for checking that the right branch is checked out
            head = subprocess.run(["git", "-C", PKG_DIR, "log", "-1", "--format=%D: %h %s"],
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            log("building from " + head.stdout.decode("utf-8", "replace").strip())
        except OSError:
            pass
        try:
            result = subprocess.run(["/bin/sh", BUILD_SCRIPT], stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT)
            output, ok = result.stdout.decode("utf-8", "replace"), result.returncode == 0
        except OSError as e:
            output, ok = str(e), False
        sublime.set_timeout(lambda: self._done(output, ok), 0)

    def _done(self, output, ok):
        global _building
        _building = False
        for line in output.splitlines():
            log("build: " + line)
        if not ok:
            window = sublime.active_window()
            if window:
                window.run_command("show_panel", {"panel": "console"})
            sublime.error_message("Chase the Caret: building the helper failed. See the console.")
            return
        sync_enabled()
        sublime.status_message("Chase the Caret: helper rebuilt")


class ChaseTheCaretChooseStyleCommand(sublime_plugin.WindowCommand):
    """Choose a style by name (built-in and user styles, and "Off"), then its variant: the full
    style, without sound, without target or without both (only the ones that differ for that
    style). Enter selects and saves it, Esc changes nothing. Choosing a style turns the overlay
    on; "Off" turns it off."""

    def run(self):
        s = settings()
        styles = all_styles()
        names = [OFF] + [e["name"] for e in styles]
        user = {str(e.get("name", "")).lower() for e in s.get("user_styles", []) if isinstance(e, dict)}
        items = [sublime.QuickPanelItem(OFF, details="turn the overlay off")]
        for e in styles:
            kind = e.get("kind", "line")
            annotation = "user" if e["name"].lower() in user else ""
            items.append(sublime.QuickPanelItem(e["name"], details=e.get("description", ""),
                                                annotation=" · ".join(x for x in (kind, annotation) if x)))

        def done(index):
            if index == 0:
                choose_style(OFF)
            elif index > 0:   # the second panel must open after the first one has closed
                sublime.set_timeout(lambda: self.choose_variant(names[index]), 0)

        current = OFF.lower() if style_is_off() else current_style()["name"].lower()
        selected = next((i for i, n in enumerate(names) if n.lower() == current), 0)
        self.window.show_quick_panel(items, done, selected_index=selected)

    def choose_variant(self, name):
        entry = next(e for e in all_styles() if e["name"] == name)
        kind = entry.get("kind", "line")
        style = dict(STYLE_DEFAULTS.get(kind, STYLE_DEFAULTS["line"]), **entry)
        variants = style_variants(style)
        if len(variants) == 1:
            choose_style(name, True, True)
            return
        sound = " + ".join(x for x in (style["flight_sound"], style["target_sound"]) if x != "none")
        items = []
        for caption, show_sound, show_target in variants:
            parts = []
            if style["target"] != "none" and show_target:
                parts.append("target: " + style["target"])
            if sound and show_sound:
                parts.append("sound: " + sound)
            items.append(sublime.QuickPanelItem(caption, details=", ".join(parts) or "only the trail",
                                                annotation=name))
        s = settings()
        now = (bool(s.get("show_sound", True)), bool(s.get("show_target", True)))
        selected = next((i for i, v in enumerate(variants) if (v[1], v[2]) == now), 0)

        def done(index):
            if index >= 0:
                choose_style(name, variants[index][1], variants[index][2])

        self.window.show_quick_panel(items, done, selected_index=selected,
                                     placeholder=name + ": choose a variant")


class ChaseTheCaretDebugCommand(sublime_plugin.WindowCommand):
    """Prints coordinate data to the console, for troubleshooting the overlay position."""

    def run(self):
        view = self.window.active_view()
        if view is None:
            return
        self.window.run_command("show_panel", {"panel": "console"})
        log("plugin host pid: {}, parent pid (Sublime?): {}".format(os.getpid(), os.getppid()))
        log("line_height: {}, em_width: {}, ui_scale: {}".format(
            view.line_height(), view.em_width(), _ui_scale))
        log("viewport_position: {}, viewport_extent: {}".format(
            view.viewport_position(), view.viewport_extent()))
        log("top left corner of the viewport in the window: {}".format(
            view.layout_to_window(view.viewport_position())))
        for i, region in enumerate(view.sel()):
            log("cursor {}: point {}, text_to_window {}".format(
                i, region.b, view.text_to_window(region.b)))
        if start_helper():
            send({"type": "debug"})


class ChaseTheCaretListener(sublime_plugin.EventListener):
    def on_text_command(self, view, command_name, args):
        if _enabled and is_scroll_command(command_name) and is_main_view(view):
            pause_for_scroll(view)
            return None
        # A mouse click in the text: the click point in window coordinates. The helper compares it
        # with the mouse position on screen and works out the title bar height (calibration).
        if not _enabled or command_name != "drag_select" or not is_main_view(view):
            return None
        event = (args or {}).get("event") or {}
        if "x" in event and "y" in event:
            x, y = to_points(float(event["x"]), float(event["y"]))
            send({"type": "click", "x": x, "y": y})
        return None

    def on_selection_modified(self, view):
        if _enabled:
            # give the view a moment to scroll after the cursor before computing the position
            sublime.set_timeout(lambda: push(view), 16)

    def on_activated_async(self, view):
        update_status(view)
        push(view)


def plugin_loaded():
    read_ui_scale()
    settings().add_on_change(STATUS_KEY, _on_settings_change)
    # the overlay starts with Sublime unless the style is "Off"
    if sublime.platform() == "osx" and os.path.exists(HELPER_PATH):
        sublime.set_timeout(sync_enabled, 500)


def _on_settings_change():
    if style_is_off() == _enabled:
        sync_enabled()
    if _enabled:
        send_config()       # also when a hidden helper is shown again with another style
    update_all_statuses()   # the status bar shows the style name


def plugin_unloaded():
    global _enabled
    _enabled = False
    settings().clear_on_change(STATUS_KEY)
    stop_helper()
    update_all_statuses()
