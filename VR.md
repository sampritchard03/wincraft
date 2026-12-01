# VR (Quest 2 on a PC, over Link)

The game runs on the PC and renders to the headset through OpenXR. Without a
headset, or without `--xr-mode on`, nothing changes: flat play is exactly as
before. Code: `scripts/world/vr.gd` (rig, movement, input),
`scripts/ui/vr_menu.gd` (hand menu); the shaders' VR code is behind
`VR_STEREO` in `shaders/terrain_common.gdshaderinc`.

## One-time setup (Quest 2 + PC)

1. Install the **Meta Quest Link** app on the PC (meta.com/quest/setup, "Quest
   Link" PC software). Sign in and pair the Quest 2.
2. In the Link app: **Settings > General**:
   - **OpenXR Runtime**: click "Set Meta Quest Link as active" (if SteamVR is
     the active runtime, the game goes through SteamVR instead: that works
     too, with more overhead).
   - **Unknown Sources**: on (the game isn't from the Meta store).
3. Connect the headset with a USB 3 cable (or use Air Link), then in the
   headset: Quick Settings > Quest Link > Launch. You should be in the Link
   home space (the white room).

## Launching

- **From the game**: Worlds > **VR** next to a world. The game restarts with
  OpenXR on and opens that world in the headset. If no headset is found it
  comes back to the menu and says what to check.
- **From the editor**: Debug > Customize Run Instances > Main Run Args:
  `--xr-mode on`, then play (pick a world on the desktop window).
- **Command line**:
  `Godot_v4.7.2-stable_win64.exe --path B:\wincraft2\wincraft --xr-mode on`

It renders with D3D12, the project's driver (multiview checked on the RTX
2060). If the headset stays black, try Vulkan:
`... --xr-mode on --rendering-driver vulkan --rendering-method mobile`.
The VR button passes these flags on when the game was started with them.

The desktop window shows only the HUD (the 3D view is in the headset).

## Controls

| | Right hand (sculpting) | Left hand (menu) |
|---|---|---|
| Trigger | use the tool (left mouse) | |
| Grip | the opposite: carve, deflate... (right mouse) | |
| Stick | left/right: snap turn, up/down: radius | walk (where you look) |
| Stick click | | jump |
| A / X | undo | |
| B / Y | redo | show / hide the hand menu |
| Menu button | | show / hide the hand menu |

The brush strength is in the hand menu (Tools tab).

**Moving**, two ways:
- The left stick walks, where you look; click it to jump.
- Your hands collide with the ground and with objects. A hand that touches
  something stays put, and moving it moves you the other way: push down to
  rise, sweep back to go forward, shove off a wall. Let go and you keep
  your speed (a little extra), then fall. Hands turn blue while touching.
  They let go while you walk with the stick, and the sculpting hand passes
  through things while its trigger or grip is held.

Standing up straight your eyes are 1 m above the ground ("Eye height" in
the hand menu), and crouching lowers them as you'd expect. Your arms reach
1.3 times as far as your real ones ("Arm length"), from the shoulders, so
the ground is just under your hands with your arms hanging. Your standing
height is taken as the highest your head has been; after sitting down or
handing the headset to someone else, press Recenter (hand menu, VR tab).

**Hand menu** (Y): it floats above the left hand. Point at it with the right
hand and pull the trigger; the right stick scrolls. Tabs:
- Tools: every tool, radius, strength, undo/redo, "Opposite" (Alt),
  "Brush at hand" (the brush sits in front of your hand instead of where the
  pointer meets the ground).
- Material: blocks and the paint colour.
- Brush: the N menu.
- VR: render scale, eye height, arm length, your size (world scale), snap turn angle,
  left-handed (swaps the hands), shadows, render distance, recenter,
  respawn, quit.

## Performance

The terrain is ray-marched per pixel. On the RTX 2060, one eye at 1440 x 1584
costs about 5.6 ms (march 4.1, shade 1.4), so both eyes at full Quest 2
resolution don't fit 90 Hz. The default **render scale is 0.7** (about 2.9
ms per eye). Change it in the hand menu's VR tab (saved in
`user://vr_settings.cfg`). Lower it if the headset stutters, raise it if
there's headroom.

## Testing without a headset

`-- --vr-sim` uses Godot's built-in stereo interface on the desktop (no
controllers, no lens warp): the 3D view renders as two eyes into the
viewport's layers. The desktop window doesn't show them; the checks read
them back.

## Not verified yet (needs the headset)

- Actual OpenXR on Meta's runtime with D3D12. Rendering was checked with
  Godot's simulated stereo interface: both eyes, multiview, per-eye rays
  matched to Godot's own view and projection to 0.00 px.
- Controller bindings (Godot's default OpenXR action map: trigger, grip,
  primary, ax/by_button, menu_button; the poses come out as "aim" and
  "grip"). Checked on a Quest 2 over Link: both controllers tracked, trigger
  read.
- How the movement feels. Tuning constants are at the top of `vr.gd`
  (`WALK_SPEED`, `JUMP_MULTIPLIER`, `MAX_JUMP_SPEED`, `GROUND_FRICTION`,
  `HAND_RADIUS`...).
