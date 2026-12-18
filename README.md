# Chase the Caret for Sublime Text (macOS)

[Wersja polska](README.pl.md)

When you share your screen, viewers easily lose track of the text cursor. Chase the Caret
animates every cursor jump in Sublime Text: a short arc flies from the old position to the
new one, lands with a small effect and, optionally, a sound. Typing and moving one line with
the arrow keys are not animated.

![The Rainbow style: a little rainbow flies to the new cursor position and lands in a pixel-art cloud](docs/gifs/rainbow.gif)

## Requirements

- macOS (tested on macOS 26 with Sublime Text build 4215).
- Sublime Text 4 with the Python 3.14 plugin host.
- Xcode Command Line Tools, to build the helper (`xcode-select --install`).

## Installation

1. Clone the repository and build the helper:

   ```sh
   ./helper/build.sh
   ```

2. Link the repository into Sublime's `Packages` folder as a package named `ChaseTheCaret`:

   ```sh
   ln -s "$(pwd)" ~/Library/Application\ Support/Sublime\ Text/Packages/ChaseTheCaret
   ```

3. In Sublime, run **Chase the Caret: Choose Style** from the Command Palette and pick a style.
   The overlay turns on, and from then on starts with Sublime. The status bar shows
   "Caret trail: <style name>" while the overlay is on.

Share the **whole screen**, not just the Sublime window: the overlay is a separate window.

## Commands

| Command | What it does |
|---|---|
| Chase the Caret: Rebuild and Restart | Stops the helper, rebuilds it with `helper/build.sh` and turns the overlay back on. Build output goes to the console. |
| Chase the Caret: Choose Style | Lists all styles, built-in and your own, and **Off**. After a style, a second menu offers its variant: **Full style**, **No sound**, **No target** or **No sound, no target** (only the ones that make a difference for that style). Choosing turns the overlay on. Enter selects and saves it, Esc changes nothing. |
| Chase the Caret: Off | Turns the overlay off (selects **Off**). |
| Chase the Caret: Toggle Target | Shows or hides the target (the figure where the cursor lands) in every style, without making a new style. |
| Chase the Caret: Debug Coordinates | Prints coordinate data to the console, for troubleshooting. |
| Preferences: Chase the Caret Settings | Opens the default and user settings side by side. |

## Styles

A style has a name. The `style` setting selects one by name. Built-in styles are defined in
`styles`; you add your own in `user_styles` in your user settings. They all appear in
**Choose Style**. A user style with the same name as a built-in one replaces it.

| Style | Animation | Target | Sound |
|---|---|---|---|
| Rainbow | a quick rainbow, 20 pt wide, of six constant-width bands | cloud | bells and a pop |
| White Trace | a broad (20 pt), translucent white swipe, like a finger tracing the way on a fogged window | none | none |
| Blue Whoosh | whoosh! a broad (20 pt), translucent blue swing that cuts through the air to the caret | none | energy sword swing |
| Golden Thread | Ariadne's thread: a thin (5 pt) golden line to follow through the labyrinth of code; fades out | magic dust (sparkles) | none |
| Rabbit Hop | the White Rabbit's hop: a quick, high, broad (20 pt) pink bound to where the caret ran off to | White Rabbit | slide whistle and a boing |
| Firefly | a firefly at dusk: a thin (3 pt) green glow that lingers a moment, then fades | none | none |
| Warp Speed | jumping to light speed: two thin (1.5 pt) straight streaks in the caret color from the top and the bottom of the caret, like stars stretched out by the jump | puff of dust | none |

Both ends of every line and rainbow are cut along the caret (vertically, as if the caret
sliced them), so even a thick line never sticks out past the cursor.

### What they look like

The animations below are redrawn by `docs/make_gifs.py` with the helper's geometry and timing,
slowed down 3× (the real ones are over in a fraction of a second). Regenerate them with
`python3 docs/make_gifs.py` after changing a built-in style.

<table>
<tr><td><b>Rainbow</b><br><img src="docs/gifs/rainbow.gif" width="390" alt="Rainbow"></td><td><b>White Trace</b><br><img src="docs/gifs/white-trace.gif" width="390" alt="White Trace"></td></tr>
<tr><td><b>Blue Whoosh</b><br><img src="docs/gifs/blue-whoosh.gif" width="390" alt="Blue Whoosh"></td><td><b>Golden Thread</b><br><img src="docs/gifs/golden-thread.gif" width="390" alt="Golden Thread"></td></tr>
<tr><td><b>Rabbit Hop</b><br><img src="docs/gifs/rabbit-hop.gif" width="390" alt="Rabbit Hop"></td><td><b>Firefly</b><br><img src="docs/gifs/firefly.gif" width="390" alt="Firefly"></td></tr>
<tr><td><b>Warp Speed</b><br><img src="docs/gifs/warp-speed.gif" width="390" alt="Warp Speed"></td></tr>
</table>

### Style keys

| Key | Values |
|---|---|
| `name` | shown in Choose Style |
| `description` | optional, shown under the name |
| `kind` | `"line"` (one line along an arc), `"streaks"` (two straight lines from the top and the bottom end of the caret) or `"rainbow"` |
| `color` | lines only: `#rrggbb`, `#rrggbbaa` or `"caret"` (the caret color of the current color scheme) |
| `width` | width in points (rainbow: of all six bands together) |
| `opacity` | from 0.05 (barely visible) to 1 (solid) |
| `draw_ms` | flight time to the new position; the sounds follow it |
| `vanish_ms` | time to disappear after the flight |
| `target_vanish_ms` | the target's own, slower fading after the landing |
| `ending` | lines only: `"thin"` (thins to nothing) or `"fade"` (fades out); either way the line shortens from its tail |
| `arc` | `"low"` or `"high"` (streaks always fly straight) |
| `target` | a small pixel-art figure where the cursor lands, half a line below it and behind the line: `"cloud"`, `"rabbit"` (the White Rabbit), `"dust"` (a puff of dust), `"sparkles"` (magic dust) or `"none"` |
| `flight_sound` | during the flight: `"whistle"`, `"bells"`, `"saber"` or `"none"` |
| `target_sound` | on landing: `"boing"`, `"pop"` or `"none"` |

A style that leaves out some keys gets the defaults of its kind. Example for your user settings:

```json
{
	"style": "Pink Mark",
	"user_styles": [
		{
			"name": "Pink Mark",
			"kind": "line",
			"color": "#ff73b3",
			"width": 12,
			"opacity": 0.5,
			"target": "none",
			"flight_sound": "none",
			"target_sound": "none",
		},
	],
}
```

Sounds are synthesized by the helper; there are no sound files. With several cursors moving
at once, the sound repeats up to four times, each time a third higher.

## Other settings

| Key | Default | Meaning |
|---|---|---|
| `pause_on_commands` | `["scroll_lines"]` | The overlay hides while these commands scroll the view and comes back 0.4 s after the last one, without a tail. Add your own commands that call `scroll_lines` internally (exact names). |
| `min_distance_em` | `2.5` | Jumps shorter than this many character widths are not animated. |
| `max_cursors` | `10` | Above this many cursors, only the primary cursor is animated. |
| `only_when_frontmost` | `true` | Hide the overlay when Sublime is not the frontmost app. |
| `title_offset` | `"auto"` | Vertical offset of the text area in the window, in points. See Troubleshooting. |
| `crosshair` | `false` | Draws a calibration crosshair where the overlay sees the cursor. |

## How it works

- `ChaseTheCaret.py` (the plugin) computes the cursor centres in window coordinates with
  `View.text_to_window`, scales them by `ui_scale`, and sends them to the helper as JSON,
  one message per line, on its stdin. It sends the selected style with all its parameters too.
- `helper/main.swift` (the helper) finds the Sublime window with `CGWindowListCopyWindowInfo`,
  places a transparent, click-through window (`NSPanel`) over it and draws the animation with
  Core Animation. It needs no Screen Recording or Accessibility permission. When Sublime quits,
  the helper's stdin closes and the helper quits too.
- The position of the text area inside the window (the title bar height) is measured from
  your mouse clicks in the text. Until then the helper uses the AppKit title bar height
  (32 pt on macOS 26), and 0 in full screen.

## Troubleshooting

- **The animation is offset vertically.** Click a few times in the text so the helper can
  calibrate. If it is still off, turn on `"crosshair": true`, then set `title_offset` to a
  number of points (it can be negative) until the crosshair crosses the cursor.
- **The helper code changed (e.g. after `git pull`).** Run **Chase the Caret: Rebuild and
  Restart**. Run it also after building the helper yourself with `helper/build.sh`.
- **`ui_scale` changed.** Restart Sublime; the plugin reads `ui_scale` once, at startup.

Not tested yet: whether Zoom, Meet and Teams show the overlay when sharing the whole screen.
