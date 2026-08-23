# Omarchy Display Panel

A custom Omarchy bar widget for managing displays without leaving the shell.

## Features

- Display brightness
- Shell and GTK text size
- Per-display scaling
- Refresh-rate selection
- Draggable virtual monitor arrangement
- Edge snapping and overlap prevention
- Display enable and disable controls

The arrangement map uses each monitor's logical dimensions. Dragging a display
updates its Hyprland position, while edge snapping keeps adjacent displays
connected for seamless pointer movement.

## Install

```bash
omarchy plugin add https://github.com/Apagafuegos/omarchy-display-panel.git --enable
```

If needed, place it in the right section of the bar:

```bash
omarchy plugin enable display.panel --section right
```

## Remove

```bash
omarchy plugin remove display.panel
```

This removes the plugin from the bar and deletes its local copy. Your display
configuration in `~/.config/hypr/monitors.lua` is left untouched.

## Requirements

- Omarchy 4 or newer
- Hyprland with Omarchy's Lua configuration support

## License

MIT
