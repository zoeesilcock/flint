# Template

This is a minimal example of how to use Flint. Replace this section with information about your own game.


## Controls
* Space: Switch the color of the background to green.
* F: Toggle fullscreen.


## Internal controls
* F1: Cycle through the frame timing window modes.
* F2: Toggle the memory usage window.
* F3: Toggle the game state inspector window.
* Double click on sprite: Open it in Aseprite.


## Development
This project is built using the zig build system, use `zig build -h` for a list of options or look at the `build.zig` file for more details.

Examples
```
# Run game.
zig build run

# Build an optimized, release build of the game.
zig build -Doptimize=ReleaseFast -Dinternal=false
```
