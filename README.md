# DUGameScript | SRT-Userclass

**SRT Userclass v3.1** — by **mark-o-solo** (Serenity Shipyards)

A pilot-seat control layer that extends [ArchHUD](https://github.com/Archaegeo/Archaeologist-HUD) with a custom flight-mode suite, autonomous autopilots, a bespoke AR HUD, and a two-way link to the companion **SRT Controls** ship board. It lives entirely in ArchHUD's `userclass.lua` hook file plus a ready-to-import autoconf, so it drops on top of a stock ArchHUD install without modifying any of ArchHUD's own class files.

![SRT Userclass in flight](preview.png)

---

## Contents

| File | Purpose |
|------|---------|
| `ArchHUD_SRT.conf` | Ready-to-import DU autoconfiguration ("ArchHud v2.105 \| SRT v3.1"). Apply it to a Remote Controller / Command Seat to wire every slot and load the HUD. |
| `userclass.lua` | The SRT layer. Goes in ArchHUD's `autoconf/custom/archhud/` folder as the `userclass.lua` custom hook. |

---

## Flight Modes

Five toggleable modes, shown as a honeycomb of hex indicators across the top of the SRT HUD (each hex is **clickable in AR**, or bindable to a button on the SRT Controls board):

### VTOL — Vertical Hold
A true thruster-hover flight mode that turns the ship into a hold-at-altitude platform, independent of ArchHUD's aero handling.
- **Altitude-hold PID** with gravity compensation — holds a set altitude rock-steady, including on **up-only** ships (vertical thrusters that can't reverse).
- A **deadband** commands exactly-zero vertical speed on the setpoint so the engines hold a **fixed thrust** instead of pulsing/bang-banging.
- **Space / C** climb and descend; on release it captures and holds the new altitude.
- **Alt+Space / Alt+C** raise/lower the VTOL hold altitude directly (the setpoint the HUD readout and the panel's "VTOL Hold" slider track).
- Auto-retracts landing gear on takeoff; **VTOL self-landing** brings a vertical-thruster ship down under its own engines (ArchHUD's stock brake-landing only works aerodynamically).
- Robust across the **hover-engine ceiling** (a one-way ground-relative → absolute-altitude reference latch prevents drift where hover sensors drop out).

### CPLD — Coupled (coast-brake)
- In **space**: brakes to a **full three-axis stop**, pitching to point thrust against momentum and working against gravity.
- In **atmo**: coast-brake to a controlled stop.
- **Alt+W / Alt+S** longitudinal strafe.

### LIN — Linear Mode
Remaps flight controls for precise 6-DOF maneuvering and holds the ship level:
- **W/S** → fore/aft strafe · **A/D** → yaw · **Q/E** → lateral strafe.
- Disabling Linear restores whatever VTOL/CPLD state you had before.

### GRD — Ground Mode
ArchHUD's ground/altitude stabilization (hover-engine height hold).

### TRQ CR — Torque Correction
Auto-corrects yaw-induced roll/pitch. Includes an in-seat **calibration routine** (`TorqueCalib`) that measures and stores the yaw-roll / yaw-pitch factors for your ship, plus cancel.

---

## Autopilot Systems

### Tactical AP
Fly the autopilot to **any radar contact**. Pick a contact (space **or** atmo radar, longest range first) and the seat resolves its live world position and engages the AP toward it — no atlas waypoint needed.

### VTOL AP "Precision Hop"
A purpose-built autopilot for VTOL ships that lack aero yaw (where ArchHUD's stock AP just circles the target). When a destination is set while in VTOL it auto-engages and:
1. **Climbs** to takeoff altitude,
2. **Turns to face** the target,
3. **Flies** there on a distance-scaled speed profile (braking with ship brakes),
4. **Stops** over the target, then **descends** in a controlled brake-landing.

Collision detection/braking stays on throughout. Stop it any time with **Toggle AP**, **Alt+4**, its own toggle, or Reset Dest.

### Wreck Hunter AP
Autonomous wreck-hunting: scans radar, flies to and services wrecks in sequence, with configurable approach/cruise speeds, a wreck-count cap, a treasure-map counter, and live stats reporting back to the board.

### Standard AP helpers
Toggle AP, Brake-Landing, Orbital Hop, Reset/Reset-Dest, and an alt-hold slider that adjusts the live hold altitude.

---

## HUD & AR

- **Custom SRT HUD** — an alternate flight HUD with a fake navball (heading tape + index carets), the five mode hexes, brake-distance / mass value tabs, an AP-active banner, fuel wheel, and status bars.
- **Live HOVER + VTOL height readout** — while Vertical Hold is on, the HUD shows both the hover-engine height and the VTOL stabilization altitude (tagged AGL/ALT).
- **Clickable AR hexes** — toggle any flight mode by clicking its hex with the AR cursor.
- **HUD Mode cycle** — ArchHUD-native HUD → SRT HUD → no-HUD, with the choice persisted.
- **Free-look override**, orbit map / tactical map toggles, radar-panel widget driver.

---

## SRT Controls integration

The seat exchanges a compact heartbeat with the companion **SRT Controls** ship board (the flight-control panel PB): HUD settings, hover-height and VTOL-hold-altitude sliders, mode buttons, radar/tactical actions, and wreck-hunter stats — all inside DU's tight message-size budget.

---

## Controls quick reference

| Input | Action |
|-------|--------|
| **Space / C** | VTOL climb / descend (captures & holds on release) |
| **Alt+Space / Alt+C** | Raise / lower the VTOL hold altitude |
| **Alt+W / Alt+S** | Longitudinal strafe (VTOL/CPLD) |
| **W/S · A/D · Q/E** | Linear mode: strafe f/a · yaw · strafe lateral |
| **G** | Brake-landing / cancel in-progress brake-landing (retracts gear) |
| **Alt+4 / Toggle AP** | Engage / stop autopilot (also stops a VTOL AP hop) |
| Mode hexes (AR) | Click to toggle VTOL / CPLD / LIN / GRD / TRQ CR |

### Board command reference
`Toggle AP` · `APBL` (brake land) · `Manual` (freeze) · `VertHold` · `CPLD` · `Linear` · `HopAP` · `Collision` · `Follow` · `OrbitalHop` · `Grd. Mode` · `Orbit Map` · `Tact. Map` · `HUDMode` · `APReset` · `huntWreck` · `stopWreck` · `getWrkSt` · `setWreckCap` · `treasureMap` · `TacticalAP` · `TacticalMarker` · `TorqueToggle` · `TorqueCalib` · `CancelCalib` · `GetHudSettings` · `SetHudVar` · `SetFreeLookOverride`

---

## Requirements & slots

Built on **ArchHUD v2.105**. The `ArchHUD_SRT.conf` expects these element slots (auto-selected unless marked manual):

`core` · `radar` (manual) · `antigrav` · `warpdrive` · `gyro` · `weapon` (manual) · `dbHud` databank (manual) · `telemeter` (manual) · `vBooster` (vertical booster) · `hover` (hovercraft) · `door` (manual) · `switch` (manual)

A **databank** is recommended so mode/HUD state persists across reboots (VTOL / CPLD / Linear / HopAP and HUD settings are all restored on boot).

---

## Installation

1. Install [ArchHUD](https://github.com/Archaegeo/Archaeologist-HUD) so the `autoconf/custom/archhud/` folder exists with its class files.
2. Copy **`userclass.lua`** into `.../Game/data/lua/autoconf/custom/archhud/`, replacing the stock `userclass.lua`.
3. Copy **`ArchHUD_SRT.conf`** into `.../Game/data/lua/autoconf/custom/`.
4. In-game, on a Remote Controller / Command Seat: **Advanced → Set the Lua parameters → Paste Lua configuration from clipboard**, or pick **"ArchHud v2.105 | SRT v3.1"** from the autoconf list, then link the required elements.
5. (Optional but recommended) Pair with the **SRT Controls** board for the full flight-control-panel experience.

---

## Credits

- **SRT layer, flight modes, autopilots & HUD:** mark-o-solo · Serenity Shipyards
- **Base HUD framework:** ArchHUD by Archaegeo & contributors

*Community script for Dual Universe. Not affiliated with Novaquark.*
