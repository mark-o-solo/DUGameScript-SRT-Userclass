-- autoconf/custom/archhud/userclass.lua
-- SRT (Ship Remote Terminal) integration for ArchHUD.
-- Drop into autoconf/custom/archhud/ alongside the other ArchHUD files.
-- No manual seat editing required.

SRT_USERCLASS_VERSION = "SRT Userclass v3.1 | by mark-o-solo"

-- Send a log entry to the PB debug terminal via emitter.
-- Only call from runtime (not at load time). src=[UC], lvl: 0=info, 1=warn, 2=error
-- Queued instead of sent immediately - DU's emitter element can only send
-- ONE message per tick regardless of channel, and this function has 35+
-- call sites across this file with no shared coordination between them -
-- confirmed live as one of the sources of "Emitter can only send 1
-- message per run" errors, alongside sendWreckStats()'s own direct send.
-- _emitterQueue is drained at most once per tick from ExtraOnUpdate(),
-- after the existing HudSettings/HudModeSend/heartbeat priority chain -
-- see the comment there. Bounded so a burst of logging can't leak memory.
function srtLog(msg, lvl)
    lvl = lvl or 0
    if not (SRTEmitter and emitterChannel) then return end
    _emitterQueue = _emitterQueue or {}
    if #_emitterQueue < 40 then
        _emitterQueue[#_emitterQueue+1] = json.encode({"log", {s="[UC]", m=msg, l=lvl}})
    end
end

--
-- LOAD ORDER REALITY:
--   This file is require()d at script startup, BEFORE programClass() runs.
--   At load time: unit, emitter, receiver, AP, RADAR, SHIELD, CONTROL are ALL nil.
--   Only bare Lua globals and slot references (radar_1, radar_2 etc) exist.
--   All slot/API references must therefore live inside functions, not at body level.
--   The Extra* hooks and timer callbacks fire at runtime when everything is available.

--------------------------------------------------
--  SRT CONFIGURATION
--  These are plain value assignments - safe at load time.
--------------------------------------------------

zDist               = 100     --export Stop distance (m) from wreck on final arrival
wreckPrefix         = "w-"    --export Radar name prefix used to identify wrecks
wreckSpeedApproach  = 5000    --export Speed (km/h) for slow final approach (< 2 SU)
wreckSpeed          = 30000   --export Speed (km/h) for long-range transit to wreck
yawRollFactor  = 0.0  --export:@Yaw-to-Roll coupling compensation. Set by /torquecalibration. + = counter-clockwise roll when yawing right. 0 = off.
yawPitchFactor = 0.0  --export:@Yaw-to-Pitch coupling compensation. Set by /torquecalibration. + = nose-up when yawing right. 0 = off.

-- Hardcoded defaults - MUST match the --export literals above.
-- Used by dbLoadOrSave to distinguish a fresh paste (value at default)
-- from a deliberate right-click edit (value differs from default).
local DB_DEFAULT = {
    zDist              = 100,
    wreckPrefix        = "w-",
    wreckSpeedApproach = 5000,
    wreckSpeed         = 30000,
    yawRollFactor  = 0.0,
    yawPitchFactor = 0.0,
}

-- Load a param from SRTDB or save the current --export value to it.
-- Logic:
--   currentVal == default  ->  treat as a paste/restart; restore from DB if stored
--   currentVal ~= default  ->  user just edited via right-click; save new value to DB
--   no DB entry at all     ->  first run; save currentVal (whatever it is) to DB
local function dbLoadOrSave(key, currentVal, defaultVal)
    if not SRTDB then return currentVal end
    if currentVal ~= defaultVal then
        SRTDB.setStringValue(key, tostring(currentVal))
        return currentVal
    elseif SRTDB.hasKey(key) then
        local stored = SRTDB.getStringValue(key)
        return (type(defaultVal) == "number") and (tonumber(stored) or defaultVal) or stored
    else
        SRTDB.setStringValue(key, tostring(currentVal))
        return currentVal
    end
end

-- Moon landing disabled:
-- moonLandHoverHeight      = 10000 --export Altitude (m) above moon surface for approach waypoint
-- moonLandApproachSpeedKmh = 1000  --export Max descent speed (km/h) for final approach
-- moonLandBrakeAlt         = 400   --export Altitude AGL (m) to brake to a stop before BrakeLanding

lastTargetSpeed = nil
flagWreckHunting  = false
flagWreckLaunchFailed = false
wreckFailSeq      = 0
flagAligned       = false
flagThrustKilled  = false
flagPilotPresent  = false
flagPilotScreenMWBlock = false
_mwBlockExpiry = nil
flagApproachingWreck = false
followMode        = false
screenMessage     = ""
targetCoords      = nil
movedCoords       = nil
wreckName         = ""

-- Fast seat->PB heartbeat: driven by ExtraOnUpdate (fires every engine tick,
-- same as the radar's onUpdate-driven pacing) instead of a slow self-rearming
-- timer. _sendDirty lets any state-changing action force an update on the very
-- next tick instead of waiting out the steady interval.
_sendDirty        = true
_lastSendTime     = 0
SEND_INTERVAL     = 0.17  -- steady-state heartbeat cadence, seconds

-- Wreck log - in-memory dedup set (IDs are session-local; server resets them)
local loggedWreckIds = {}
function isRemote()
    return (Nav and Nav.control and Nav.control.isRemoteControlled()) or false
end

-- Shield element capture: wrap ShieldClass before programClass() calls it so we
-- have the raw element reference for save/restore of shield state on seat re-entry.
-- ShieldClass is defined in shieldclass.lua which is required before userclass.lua.
local _capturedShieldEl = nil
if type(ShieldClass) == "function" then
    local _origShieldClass = ShieldClass
    ShieldClass = function(shieldEl, ...)
        _capturedShieldEl = shieldEl
        return _origShieldClass(shieldEl, ...)
    end
end

-- NOTE: SRTEmitter, SRTSpaceRadar, SRTReceiver are set as globals by the
--       autoconf onStart block (before programClass) - use them directly.


--------------------------------------------------
--  ArchHUD USER CLASS TABLES
--  Must be declared at load time so baseclass.lua finds them.
--------------------------------------------------

userBase    = {}
userRadar   = {}
userAP      = {}
userAtlas   = {}
userControl = {}
userHud     = {}
userShield  = {}

-- Performance A/B testing: flip to false to restore normal radar HUD.
-- radarclass.lua merges userRadar into the live RADAR table at construction,
-- so overriding GetRadarHud here fully replaces it, no core file edits needed.
DISABLE_RADAR_HUD_FOR_TESTING = false
if DISABLE_RADAR_HUD_FOR_TESTING then
    function userRadar.GetRadarHud(friendx, friendy, radarX, radarY)
        return nil
    end
end


--------------------------------------------------
--  SAFE TIMER ACCESSORS
--  The slot screenshot confirms: unit IS a valid slot on the pilot seat.
--  However 'unit' the global is only available AFTER programClass() runs.
--  Nav.control is the same object and is accessible at any time after
--  Navigator.new() is called (which happens before ExtraOnStart).
--  Use Nav.control.setTimer / stopTimer everywhere.
--------------------------------------------------

local function sTimer(tag, period)
    if Nav and Nav.control then
        Nav.control.setTimer(tag, period)
    else
        srtLog("sTimer: Nav.control not ready for tag=" .. tostring(tag), 1)
    end
end

local function sStopTimer(tag)
    if Nav and Nav.control then
        Nav.control.stopTimer(tag)
    end
end



--------------------------------------------------
--  GENERAL HELPER FUNCTIONS
--  Pure Lua - safe at load time.
--------------------------------------------------

local function isDUPosString(s)
    -- Accept any ::pos{...} whose body is only numeric chars (digits, spaces, commas, signs,
    -- decimals, e/E) so DU's signed / scientific-notation coords aren't misread as a NAME.
    return type(s) == "string" and s:match("^::pos{[%d%s%.,%+%-eE]*}$") ~= nil
end

local function findOrderedIndexByName(name)
    if type(AtlasOrdered) ~= "table" then return nil end
    for i, v in ipairs(AtlasOrdered) do
        if v and v.name == name then return i end
    end
    return nil
end

local previousTab = "INFO"

function ToggleScopeMap()
    if SelectedTab ~= "SCOPE" then
        previousTab = SelectedTab or "INFO"
        SelectedTab = "SCOPE"
        scopeFOV = 110
    else
        SelectedTab = previousTab or "INFO"
    end
end

function ToggleOrbitMap()
    if SelectedTab ~= "ORBIT" then
        previousTab = SelectedTab or "INFO"
        SelectedTab = "ORBIT"
    else
        SelectedTab = previousTab or "INFO"
    end
end

function currentSpeedKmh()
    local v
    if inAtmo then
        v = vec3(DUConstruct.getWorldVelocity())
    else
        v = vec3(DUConstruct.getWorldAbsoluteVelocity())
    end
    local velMag = v:len()
    return math.floor(velMag * 3.6 + 0.5)
end

function currentMaxSpeedKmh()
    if inAtmo then
        return math.floor(adjustedAtmoSpeedLimit + 0.5)
    else
        return math.floor(adjMaxGameVelocity * 3.6 + 0.5)
    end
end

function leaveSeat()
    stopWreck()
    flagPilotPresent = false
    _sendDirty = true
end


--------------------------------------------------
--  FLIGHT HELPER FUNCTIONS
--------------------------------------------------

function APStartBrakeLanding(heading, hoverAGL)
    if _calib then
        _calibForceYaw = 0
        yawRollFactor  = 0
        yawPitchFactor = 0
        _calib         = nil
        cPrint("Calibration aborted - landing initiated.")
    end
    if not BrakeLanding then
        -- Direct call (e.g. PB "BL" button): initiate the landing sequence via
        -- gear toggle, which is how ArchHUD triggers BrakeLanding internally.
        -- When ArchHUD calls us as a hook, BrakeLanding is already true -
        -- calling landingGear() then would re-toggle it off and leave
        -- GearExtended stale, causing a false "Gear Extended" on next seat entry.
        CONTROL.landingGear()
    end
end

function AP_TakeoffTo(targetMeters)
    local alt = tonumber(targetMeters) or 1000
    if alt < 50 then alt = 50 end
    AutoTakeoffAltitude = math.floor(alt + 0.5)
    spaceLaunch = true
    if not (AP.IsAutopilotActive and AP.IsAutopilotActive()) then
        AP.ToggleAutopilot()
    end
end

-- ===================================================================================================
-- SRT VERTICAL HOLD  (overrides ArchHUD's one-shot Vertical Take-off into a sustained altitude hover)
-- Fully gated behind SRTVertHold (false by default) => zero cost / zero behaviour change on every ship
-- that does not toggle it. Drives ArchHUD's own upAmount (vertical strafe input) from ExtraOnFlush, so
-- it works on plain vertical thrusters (space or atmo) with no wings/hover engines. Toggle via the
-- APCommand "VertHold" (wire an SRT_controls button to it). See [[project_archhud_docking]] for the same
-- upAmount PID math proven on the elevator.
-- ===================================================================================================
SRTVertHold = false   -- VTOL / vertical hold
SRTCoupled  = false   -- CPLD / coupled mode: null the horizontal velocity vector (coast-brake to a stop)
SRTLinear   = false   -- LINEAR mode: bundles VTOL+CPLD + remaps W/S=fwd/back strafe, A/D=yaw, Q/E=lat strafe and
                      -- holds the ship perfectly level. APCommand "Linear". VTOL/CPLD stay individually toggleable.
SRT_AR_MODEBTNS = true -- make the top-status-bar mode hexes (VTOL/CPLD/LIN/GRD/TRQ CR) clickable in the AR: a
                      -- left-click on a hex fires its toggle. Set false to disable and leave the hexes display-only.
_arModeBtns = {}      -- populated by _buildTopStatusBar() each rebuild: {x,y,r,fn} hitboxes for the AR click test
SVH_DEBUG = false     -- set true to re-enable the flight-mode tuning prints ([SVH]/[SRT-A]/etc.), kept for the
                      -- elevator/swarm docking work. Every _dbg(...) call below is gated on this; real error
                      -- handlers and the version/calibration output still print unconditionally.
function _dbg(...) if SVH_DEBUG then DUSystem.print(...) end end
function _dbgV(...) end   -- no-op: silences the noisy per-tick [SVH] alive/LIFT/heartbeat lines while SVH_DEBUG is on
                         -- so the [SVH-V] vertical-hold trace stays readable. Flip to _dbg's body to re-enable.
SVH_LVL_KP  = 2.5     -- auto-level: angular-rate command per radian of pitch/roll tilt (flattens the ship)
SVH_LVL_KD  = 0.6     -- auto-level: damping per rad/s of tilt rate (anti-oscillation)
SVH_YAW_RATE = 1.0    -- yaw input magnitude while A/D held in Linear mode
SVH_LVL_PSIGN = 1     -- flip if pitch auto-level corrects the wrong way in-game
SVH_LVL_RSIGN = 1     -- flip if roll auto-level corrects the wrong way
SVH_YAW_SIGN = -1     -- A/D yaw direction (flip if reversed)
SRTHopAP    = false    -- VTOL AP "precision hop": turn-to-face + fly-forward to the AP target, holding altitude
SVH_HOP_ARRIVE = 15    -- m: within this horizontal distance of the target -> arrived, stop & hover
SVH_HOP_FACE   = 0.30  -- rad (~17 deg): only apply forward throttle once the nose is within this of the target
SVH_HOP_FLY_MARGIN = 15 -- m: fly forward once at/ABOVE the cruise altitude (altErr <= this). Don't wait to be exactly
                        -- AT it - an up-only ship overshoots the climb and can't drop back precisely, so it would
                        -- hover above cruise nose-on-target forever. It descends to cruise while flying instead.
SVH_HOP_YAWK   = 1.0   -- yaw gain: yawInput per radian of bearing error (turn-to-face rate)
SVH_HOP_YAWD   = 0.6   -- yaw damping per rad/s of yaw rate (stops the left/right hunting)
SVH_HOP_YAWSIGN = 1    -- turn-to-face direction; flip if it turns AWAY from the target / faces backward
SVH_HOP_VMAX   = 80    -- m/s: max hop cruise speed
SVH_HOP_APPROACH = 0.4 -- desired approach speed (m/s) per metre of remaining distance - the ship SHIP-BRAKES (not
                       -- throttle: most ships can't reverse-thrust) whenever it's faster than this profile, so it
                       -- decelerates hard and stops at the target. Lower = brake earlier/gentler.
SVH_HOP_THRK   = 0.15  -- forward throttle per (m/s) of speed deficit (accelerate up toward the profile speed)
SVH_HOP_DESCENT = 50   -- m/s: landing descent rate from cruise altitude (eases down near the ground)
SVH_HOP_STOPV  = 0.5   -- m/s: horizontal speed below which the ship counts as "stopped over target" -> descends
                       -- (kept low so almost no forward drift remains to glide during the descent)
SVH_HOP_ALTK   = 0.5   -- proportional gain for LIVE altitude tracking (climb speed = ALTK x altErr, capped at
                       -- SVH_CLIMB_SPD). Eases toward the target so a mid-flight slider change doesn't oscillate.
SVH_PGAIN = 0.03   -- upAmount per metre of altitude error
SVH_DGAIN = 0.08   -- upAmount damping per m/s of vertical speed (anti-bounce)
SVH_KI    = 0.05   -- vertical-speed trim rate (holds vSpd=0)
SVH_AI    = 0.03   -- altitude-error integral (nulls steady-state offset so it actually holds the set height)
SVH_UMAX  = 0.40   -- clamp on the proportional part
-- horizontal immobilise-on-release: null the whole horizontal velocity vector with REVERSE THRUST on both
-- ship axes (symmetric thrust). Longitudinal via PlayerThrottle+navCom, lateral via LeftAmount - both are
-- committed input paths (a bare navCom command from ExtraOnFlush gets overwritten). No brakes.
SVH_HKL      = 0.19  -- longitudinal: reverse throttle per m/s of forward drift (bumped ~5/3 for stronger fwd brake)
SVH_HKV      = 7.0   -- lateral: command an OPPOSING target speed = SVH_HKV x drift so composeAxis runs the
                     -- lateral engines HARD to null it (decel ~ (SVH_HKV+1)*rVel, exponential, capped by the
                     -- lateral thrust - weak lateral just brakes slower). Much stronger than the old 0.392.
SVH_HKI      = 0.20  -- CPLD integral gain: builds thrust from accumulated drift so it fully stops (nulls the
                     -- steady creep from gravity on an inclined ship). Higher = faster null, may overshoot.
SVH_HIMAX    = 1.0   -- clamp on the CPLD drift integral (anti-windup)
SVH_I_BAND   = 1.5   -- m/s: only build the CPLD integral BELOW this speed (near a stop). Above it the P term
                     -- brakes and the integral would just wind up and over-brake/reverse the ship.
SVH_I_DECAY  = 0.90  -- per-tick bleed of the CPLD integral while moving faster than SVH_I_BAND
SVH_STOP_DB  = 0.15  -- m/s: below this the CPLD brake drops its P term (kills velocity-noise jitter) and holds
                     -- with the integral only - a clean standstill with no fwd/back twitch
SVH_STRAFE_THR = 1.0 -- W/S (and Alt+W/S) fore-aft strafe throttle + Q/E lateral strafe level, while held (full)
SVH_HMAX     = 0.35  -- clamp on the lateral LeftAmount
SVH_LON_SIGN = 1     -- flip if forward/back braking is inverted in-game
SVH_LAT_SIGN = 1     -- flip if sideways braking is inverted in-game
SVH_UP_SIGN  = 1     -- SPACE vertical brake direction. apclass proves upAmount>0 = thrust +constructUp (up), so
                     -- +1 makes the brake push UP to null a downward drift. (-1 inverted it into POSITIVE
                     -- feedback -> it drove the ship DOWN harder = the "thrusters keep pushing down" bug.)
SVH_STOP_SPD = 0.5   -- m/s per-axis speed below which we stop commanding that axis (considered stopped)
SVH_PITCH_FREE = 25  -- degrees of pitch beyond which the longitudinal auto-brake yields the throttle to
                     -- the pilot (nose up/down = maneuvering; its rear thrusters must not override input)
SVH_ALT_LON_SIGN = 1 -- Alt+W/Alt+S longitudinal strafe direction; flip if forward/back are reversed
SVH_STILL_SPD = 0.5  -- m/s below which CPLD holds with the (fuel-free) brakes instead of trickling thrust
SVH_THR_YIELD = 0.6  -- s: after the pilot scrolls the throttle (speedup/down), CPLD yields the longitudinal
                     -- axis this long so even a tiny single scroll survives (its step is below noise threshold)
SVH_CLIMB_SPD = 30   -- m/s vertical speed commanded while Space/C is held in VTOL (boosters climb/descend)
SVH_ALT_NUDGE = 10   -- m/s gentle rate at which Alt+Space / Alt+C move the VTOL HOLD altitude (setpoint tracks the climb)
SVH_APCH      = 0.6  -- altitude-hold outer loop: error(m) -> target vertical speed(m/s), clamped to HOLD_VMAX
SVH_KV        = 6.0  -- hold correction gain: desired accel (m/s2) per (m/s) speed error, BEFORE capability
                     -- scaling. Actual command = SVH_KV/aMax * vErr, so it auto-fits the ship's thrust-to-weight
SVH_HOLD_VMAX = 4.0  -- m/s max approach speed while HOLDING (firm recovery; ArchHUD's vertical PID damping limits overshoot)
SVH_MIN_AGL   = 1.5  -- m: while holding, never command downward below this height above ground (no floor rebound)
SVH_LAND_DESCENT = 8 -- m/s: VTOL brake-landing (G) descent speed. VTOL descends ITSELF (a downward upAmount backs the
                     -- up-engines off so gravity lowers it) - ArchHUD's own brake-landing uses airfoil pitch and just
                     -- hovers a vertical-thruster ship. Lower for a gentler descent.
SVH_LAND_GAIN = 0.6  -- ease the descent as it nears the ground: descent speed capped at this per m of AGL over gear height
SVH_HOLD_KP   = 0.05  -- ATMO altitude-hold P: upAmount per m of altitude error (pulls back to the setpoint/slider)
SVH_HOLD_KD   = 0.15  -- ATMO world-vertical velocity brake: upAmount per m/s of climb/fall - THE stabiliser. Fires
                      -- the thrusters HARD against any vertical motion, proportional to speed (can't wind up/run away).
                      -- Raise to arrest harder if it still climbs/sinks; lower if it hunts/oscillates.
SVH_FOLLOW_SPD = 1.5  -- m/s: above this vertical speed the hold SETPOINT follows the current altitude, so VTOL only
                      -- nulls velocity and holds WHERE IT ENDS UP (never snaps back to a stale altitude after a
                      -- dive/climb). Below it the setpoint locks and the P term gently holds it. Lower = follows more
                      -- readily (less position hold); higher = holds harder (may snap back after a big maneuver).
SVH_HOLD_KI   = 0.03  -- ATMO integrator: trims only the small steady offset the PD leaves. Kept tiny + leaky +
                      -- near-setpoint-only (below) so it can NEVER wind into a runaway climb/descent.
SVH_HOLD_IMAX = 0.35  -- tight clamp on the integrator bias (anti-runaway)
SVH_HOLD_IBAND = 5    -- m: only integrate within this of the setpoint
SVH_HOLD_IVMAX = 2.0  -- m/s: only integrate when vertical speed is below this (don't wind during a drift)
SVH_HOLD_ILEAK = 0.995 -- per-tick leak so a stale integrator bias always bleeds away (belt-and-braces anti-runaway)
SVH_HOLD_DB   = 1.2  -- m: DEADBAND. Within this of the setpoint (and low vsp) command EXACTLY 0 target speed so
                     -- ArchHUD's gravity-comp holds a STEADY hover thrust - stops the up-only bang-bang pulsing.
SVH_HOLD_DBV  = 0.6  -- m/s: deadband also requires |vsp| below this (don't zero the command while still drifting)
SVH_ALT_LON_GAIN = 1.5 -- ATMO: how hard the REAR (longitudinal) engines help hold altitude when the ship is PITCHED
                       -- (reverse-thrust nose-up pushes DOWN, so an up-only-hover ship can still stop an airfoil
                       -- climb). Only when the pilot has released thrust (throttle+key ~0). Raise to arrest a climb
                       -- faster / with less overshoot; the up-only vertical engines can't help stop a climb at all.
SVH_ALT_LAT_GAIN = 1.5 -- ATMO: same, for the side (lateral) engines when the ship is ROLLED
SVH_ALT_AX_MIN = 0.05  -- min |axis . world-up| (how tilted) before that axis is enlisted for altitude (skip near level)
SVH_ALT_AX_MAX = 1.0   -- clamp on each longitudinal/lateral altitude-assist (full authority to arrest a pitched climb)
SVH_ALT_THR_DB = 0.05  -- throttle below this (and no forward key) = pilot has RELEASED longitudinal -> rear engines may
                       -- assist altitude. Above it the pilot keeps full throttle control (VTOL never overrides thrust).
SVH_ALT_STRAFE_DB = 0.05 -- LeftAmount below this = pilot has released strafe -> side engines may assist altitude
SVH_TILT_MIN  = 0.25  -- clamp on cos(pitch tilt) so the 1/cos hold-authority boost stays finite past ~75 deg pitch
SVH_SETTLE_SPD = 0.5 -- m/s: on Space/C release, brake vertical speed below this before capturing the hold altitude
-- SPACE vertical: near a moon the vertical axis is byThrottle (tied to the throttle master mode, not settable per
-- axis), so upAmount is ignored and we must drive the vertical THROTTLE. The throttle path isn't gravity-comped,
-- so a slow trim learns the hover throttle while P tracks the target speed.
SVH_VKP    = 0.08    -- vertical throttle per m/s of speed error
SVH_VKI    = 0.20    -- rate the trim learns the hover (gravity-hold) throttle
SVH_V_IBAND = 3.0    -- m/s: only grow the trim near the target speed (anti-windup during a fast climb/descend)

-- CPLD coast-brake: null the ship's velocity vector with reverse thrust on the ship's axes (symmetric
-- thrust decelerates as hard as it accelerates), driven through the committed input paths (PlayerThrottle
-- for longitudinal, LeftAmount for lateral, upAmount for vertical). ACTIVE only when SRTCoupled AND we're
-- in an allowed context (in atmo -> VTOL only; in space -> any mode). In ATMO we brake only the HORIZONTAL
-- velocity (VTOL holds altitude); in SPACE we brake the FULL velocity along the ship's axes (full stop).
-- Command is continuous & proportional (never releases at a stop threshold) so it keeps the ship steady in
-- a gravity well. Each axis disambiguates our own value from the pilot's and hands back on pilot input.
-- Alt+W/Alt+S strafe works regardless of SRTCoupled (VTOL only, via the flags).
function _svhHorizBrake(up)
    up = up or ((worldVertical and worldVertical:len() > 0.01) and -worldVertical or constructUp or vec3(0,0,1))
    local space = not inAtmo
    local coast = SRTCoupled and (space or SRTVertHold)
    local now = time or DUSystem.getArkTime()   -- ArchHUD's per-tick clock (set in AP.onFlush, before us)
    local dt  = (_svhBrakePrevT and now > _svhBrakePrevT) and math.min(0.1, now - _svhBrakePrevT) or 0.016
    _svhBrakePrevT = now
    local vel = constructVelocity or vec3()
    local nc  = Nav and Nav.axisCommandManager
    local spdLim_ms = ((adjustedAtmoSpeedLimit and adjustedAtmoSpeedLimit > 1) and adjustedAtmoSpeedLimit or 300) / 3.6
    -- axes: atmo = horizontal-projected (altitude left to VTOL); space = full ship axes
    local fAxis, rAxis
    if space then
        fAxis = constructForward or vec3(1,0,0)   -- already unit (getWorldOrientationForward)
        rAxis = constructRight   or vec3(0,1,0)
    else
        fAxis = (constructForward or vec3(1,0,0)); fAxis = fAxis - fAxis:project_on(up); fAxis = (fAxis:len() > 0.001) and fAxis:normalize() or vec3(1,0,0)
        rAxis = (constructRight   or vec3(0,1,0)); rAxis = rAxis - rAxis:project_on(up); rAxis = (rAxis:len() > 0.001) and rAxis:normalize() or fAxis:cross(up)
    end
    local fVel = vel:dot(fAxis); local rVel = vel:dot(rAxis)
    -- Only poll the forward-input syscall when it can matter (CPLD coasting, or a throttle we latched and may need
    -- to hand back). In plain VTOL hover (no CPLD, nothing latched) it's unused, so skip it every tick.
    local fwdIn = 0
    if coast or _svhMyThr ~= nil then pcall(function() fwdIn = DUSystem.getControlDeviceForwardInput() or 0 end) end
    local function setLon(v) if nc and axisCommandId then pcall(function() nc:setThrottleCommand(axisCommandId.longitudinal, v) end) end end
    -- LONGITUDINAL
    local pThr = PlayerThrottle or 0
    if _svhMyThr ~= nil and math.abs(pThr - _svhMyThr) < 0.025 then pThr = 0 end
    local pitched = (not space) and math.abs(adjustedPitch or 0) > SVH_PITCH_FREE
    local scrolled = (_svhThrInputT ~= nil) and (now - _svhThrInputT < SVH_THR_YIELD)   -- pilot on the throttle wheel
    local rev = 0
    if (_svhAltFwd or _svhAltBwd) and SRTVertHold then   -- Alt+W/S strafe is a VTOL-only feature. Gate on VTOL so a
        rev = SVH_ALT_LON_SIGN * (_svhAltFwd and SVH_STRAFE_THR or -SVH_STRAFE_THR)   -- STALE flag (left set when VTOL
        PlayerThrottle = rev; setLon(rev); _svhMyThr = rev; _svhLonI = 0             -- exited via G) can't drive full
        -- forward throttle here in CPLD-only space mode = the runaway FWD-thrust-until-you-brake bug.
    elseif pitched or scrolled or math.abs(pThr) > 0.02 or math.abs(fwdIn) > 0.01 then
        -- Pilot is driving the throttle (scroll/keys/nose) -> hand back. Strip OUR brake bias so their scroll
        -- step survives: spdLoop added the step on top of the value we wrote last tick, so subtract that value
        -- to leave just the pilot's accumulated throttle. No lower gate, so even a single tiny scroll survives.
        if _svhMyThr ~= nil and math.abs((PlayerThrottle or 0) - _svhMyThr) > 0.0005 then
            PlayerThrottle = math.max(-1, math.min(1, (PlayerThrottle or 0) - _svhMyThr)); setLon(PlayerThrottle)
        end
        _svhMyThr = nil; _svhLonI = 0
    elseif coast then
        -- PI brake. The integral nulls a slow steady creep (gravity on an inclined ship) that a P-only brake
        -- leaves as a perpetual crawl. BUT it must only build NEAR ZERO velocity: integrating during a fast
        -- stop winds it up and it keeps braking past zero -> the ship over-brakes and reverses ~1 m. So we
        -- integrate only when |fVel| < SVH_I_BAND and bleed it off at speed; the P term does the real braking.
        if math.abs(fVel) < SVH_STOP_DB then
            -- essentially stopped: no P term (velocity-noise x P was the fwd/back twitch) but keep INTEGRATING
            -- so the integral nulls any slow residual drift to a true zero (and holds against an incline).
            _svhLonI = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhLonI or 0) + fVel * dt))
            rev = math.max(-1, math.min(1, SVH_LON_SIGN * (-SVH_HKI * _svhLonI)))
        else
            if math.abs(fVel) < SVH_I_BAND then
                _svhLonI = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhLonI or 0) + fVel * dt))
            else
                _svhLonI = (_svhLonI or 0) * SVH_I_DECAY
            end
            rev = math.max(-1, math.min(1, SVH_LON_SIGN * (-SVH_HKL * fVel - SVH_HKI * _svhLonI)))
        end
        PlayerThrottle = rev; setLon(rev); _svhMyThr = rev
    elseif _svhMyThr ~= nil then
        PlayerThrottle = 0; setLon(0); _svhMyThr = nil; _svhLonI = 0
    end
    -- LATERAL (skipped if the ship has no lateral thrusters -> just coast until the pilot brakes)
    local pLeft = LeftAmount or 0
    if _svhMyLeft ~= nil and math.abs(pLeft - _svhMyLeft) < 1e-4 then pLeft = 0 end
    local lat = 0
    if math.abs(pLeft) > 0.02 then   -- pilot strafing (Q/E) -> yield; else CPLD brakes regardless of _svhHasLat
        _svhMyLeft = nil; _svhLatI = 0
    elseif coast then
        -- Same PI brake + velocity-gated integral as longitudinal (integrate only near zero so it can't wind up
        -- during a fast side-stop and over-brake). Nulls a side-slope creep; P does the real braking.
        if math.abs(rVel) < SVH_STOP_DB then
            -- near stop: integrate to null residual drift (matches longitudinal), no P jitter
            _svhLatI = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhLatI or 0) + rVel * dt))
            lat = math.max(-1, math.min(1, SVH_LAT_SIGN * (-SVH_HKI * _svhLatI) / spdLim_ms))
        else
            -- brake toward zero: target a lateral speed OPPOSITE the drift (magnitude SVH_HKV x current) so
            -- composeAxis drives the lateral engines hard to null it. The moving target = -HKV*rVel converges
            -- to 0 (no overshoot); higher HKV = faster braking, capped by the lateral thrust. (Replaces the
            -- decel-ramp, which targeted the SAME direction as the drift and barely braked at all.)
            if math.abs(rVel) < SVH_I_BAND then
                _svhLatI = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhLatI or 0) + rVel * dt))
            else
                _svhLatI = (_svhLatI or 0) * SVH_I_DECAY
            end
            lat = math.max(-1, math.min(1, SVH_LAT_SIGN * (-SVH_HKV * rVel - SVH_HKI * _svhLatI) / spdLim_ms))
        end
        LeftAmount = lat; _svhMyLeft = lat
        -- SPACE: LeftAmount (a target-speed) is IGNORED in throttle mode, so the lateral brake did nothing once the
        -- drift went sideways. Drive the lateral THROTTLE directly, same PI form as the longitudinal (HKL/HKI).
        if space and nc and axisCommandId then
            local latThr = math.max(-1, math.min(1, SVH_LAT_SIGN * (-SVH_HKL * rVel - SVH_HKI * _svhLatI)))
            pcall(function() nc:setThrottleCommand(axisCommandId.lateral, latThr) end)
        end
    elseif _svhMyLeft ~= nil then
        LeftAmount = 0; _svhMyLeft = nil; _svhLatI = 0
        if nc and axisCommandId then pcall(function() nc:setThrottleCommand(axisCommandId.lateral, 0) end) end   -- unlatch
    end
    -- VERTICAL brake: in space CPLD must stop the ship on ALL 3 axes (atmo/VTOL leave the vertical to lift). Mirror
    -- the STRONG longitudinal/lateral PI brake (same SVH_HKL P + near-zero SVH_HKI integral) on the ship-up velocity,
    -- so pitching to face the momentum actually decelerates hard via the up/down thrusters, and the integral holds
    -- against gravity at rest. NOT while VTOL owns the vertical, and NOT during a brake landing (that must descend -
    -- the old weak trim-brake here fired the boosters UP and blocked the landing).
    if coast and space and not SRTVertHold and not BrakeLanding then
        local uVel = vel:dot((constructUp or vec3(0,0,1)):normalize())
        local vThr
        if math.abs(uVel) < SVH_STOP_DB then
            _svhVInt = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhVInt or 0) + uVel * dt))
            vThr = math.max(-1, math.min(1, SVH_UP_SIGN * (-SVH_HKI * _svhVInt)))
        else
            if math.abs(uVel) < SVH_I_BAND then
                _svhVInt = math.max(-SVH_HIMAX, math.min(SVH_HIMAX, (_svhVInt or 0) + uVel * dt))
            else
                _svhVInt = (_svhVInt or 0) * SVH_I_DECAY
            end
            vThr = math.max(-1, math.min(1, SVH_UP_SIGN * (-SVH_HKL * uVel - SVH_HKI * _svhVInt)))
        end
        upAmount = (math.abs(vThr) > 0.001) and vThr or 0.001   -- keep apclass's vertical gate open or it zeroes us
        if nc and axisCommandId then pcall(function() nc:setThrottleCommand(axisCommandId.vertical, vThr) end) end
        _svhVThr = vThr; _svhVBraking = true
    elseif _svhVBraking and not SRTVertHold then
        -- brake landing started (or CPLD/space left): stop fighting the vertical so the ship can actually descend
        _svhVBraking = false; _svhVInt = 0; _svhVThr = nil; upAmount = 0
        if nc and axisCommandId then pcall(function() nc:setThrottleCommand(axisCommandId.vertical, 0) end) end
    end
    if not _svhDbgT or now - _svhDbgT > 1 then
        _svhDbgT = now
        _dbg(string.format("[SVH] %s coast=%s fVel=%.2f rVel=%.2f | rev=%.2f lat=%.3f | pitch=%.0f pit=%s pThr=%.2f fIn=%.2f scr=%s LonI=%.2f",
            space and "SPC" or "ATM", tostring(coast), fVel, rVel, rev, LeftAmount or 0,
            adjustedPitch or 0, tostring(pitched or false), pThr, fwdIn, tostring(scrolled or false), _svhLonI or 0))
    end
end

-- Release every axis the coast-brake drives AND zero the committed commands, so nothing stays latched when
-- CPLD disengages (untoggle, mode switch, or a seat exit/re-entry). Without this the last upAmount/throttle
-- keeps the thrusters firing because _svhHorizBrake - which held the release logic - is no longer called.
function _svhClearBrake()
    if not SRTVertHold then upAmount = 0 end   -- don't stomp VTOL's altitude hold if it owns the vertical axis
    LeftAmount = 0; PlayerThrottle = 0
    _svhMyThr = nil; _svhMyLeft = nil; _svhLonI = 0; _svhLatI = 0; _svhVInt = 0; _svhVBraking = false
    local nc = Nav and Nav.axisCommandManager
    if nc and axisCommandId then
        pcall(function() nc:setThrottleCommand(axisCommandId.longitudinal, 0) end)
        pcall(function() nc:setThrottleCommand(axisCommandId.lateral, 0) end)
        if not SRTVertHold then pcall(function() nc:setThrottleCommand(axisCommandId.vertical, 0) end) end
    end
end

-- Per-tick controller. Runs ONLY when SRTVertHold is on (called from ExtraOnFlush, per physics tick).
function _svhControl()
    -- G-tap LANDING: ArchHUD sets BrakeLanding to bring the ship down and cut thrust on touchdown. VTOL's hover
    -- would counter gravity and bounce/float the ship back up, so hand the vertical back to ArchHUD - exit VTOL
    -- (all thrust off once landed). Set flags directly, no nav calls from this flush thread.
    if BrakeLanding then
        -- VTOL self-landing: ArchHUD's own brake-landing descends via airfoil PITCH and just HOVERS a vertical-
        -- thruster ship, so we descend ourselves. A downward upAmount backs the up-engines off below gravity-comp so
        -- the ship sinks; eased near the ground for a soft touchdown. ArchHUD's brakes null the horizontal meanwhile.
        local _agl = abvGndDet or -1
        local _gH  = LandingGearGroundHeight or 2
        if _agl ~= -1 and _agl <= _gH + 0.6 and (velMag or 0) < 2 then
            -- touchdown: end the landing and let VTOL hold this ground altitude (rests on the deck; Space to lift off)
            BrakeLanding = false; upAmount = 0
            _svhSet = nil; _svhRef = nil; _svhHoverUp = nil; _svhHoverDn = nil
            if type(BrakeIsOn) == "string" then BrakeIsOn = false end
            allowedHorizontalDrift = nil
            _dbg("[SVH] VTOL landed (G)")
            return
        end
        local _descV = -SVH_LAND_DESCENT
        if _agl ~= -1 then _descV = math.max(-SVH_LAND_DESCENT, -math.max(0.3, _agl - _gH) * SVH_LAND_GAIN) end
        local _spdLim = (adjustedAtmoSpeedLimit and adjustedAtmoSpeedLimit > 1) and adjustedAtmoSpeedLimit or 200
        upAmount = math.max(-1, math.min(1, _descV * 3.6 / _spdLim))
        if not inAtmo then pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.vertical, upAmount) end) end
        _svhSet = nil; _svhRef = nil; _svhHoverUp = nil; _svhHoverDn = nil
        allowedHorizontalDrift = 0.8
        _dbg(string.format("[SVH] VTOL landing: agl=%.1f descV=%.1f up=%.3f", _agl, _descV, upAmount))
        return
    end
    -- keep ArchHUD's own vertical modes out of the way so it treats upAmount as plain vertical strafe
    VertTakeOff = false; AltitudeHold = false; AutoTakeoff = false
    local up = (worldVertical and worldVertical:len() > 0.01) and -worldVertical or vec3(0,0,1)  -- already unit
    local now = time or DUSystem.getArkTime()   -- reuse ArchHUD's per-tick clock instead of a fresh syscall
    local dt  = (_svhPrevT and now > _svhPrevT) and math.min(0.1, now - _svhPrevT) or 0.016
    _svhPrevT = now
    if not _svhAliveT or now - _svhAliveT > 1 then _svhAliveT = now
        _dbgV(string.format("[SVH] alive stbl=%s hov=%s agl=%.1f | vTWR=%.2f bstTWR=%.2f (boosters-only, in-atmo)",
            tostring(stablized), tostring(_svhHasHover), abvGndDet or -1, _svhTWR or -1, _svhBoostTWR or -1)) end
    _svhHorizBrake(up)   -- CPLD coast-brake (gated inside on SRTCoupled) + Alt+W/S strafe
    -- VERTICAL LIFT: upAmount is a TARGET SPEED for ArchHUD's vertical axis, and ArchHUD's vertical PID is
    -- already GRAVITY-COMPENSATED (apclass composeAxisAccelerationFromTargetSpeedV adds -gravity to the command).
    -- So a steady speed target -> steady engine thrust, NO flashing. The old trim/kp thrust loop wrapped a second
    -- PID around that inner one; the two fought and jittered upAmount - THAT was the engine flashing. We drop it
    -- and just feed a clean target speed. At desiredV=0 (hover) upAmount=0 and, with the gear retracted above,
    -- ArchHUD holds 0 vertical speed = a rock-steady hover (both boosters and hover engines gravity-held).
    -- (ground stabilization is deactivated once on VTOL engage, in cmdToggleVertHold - NOT per-tick: a nav
    --  axis-command every flush spams "wrong thread" warnings and is pure overhead.)
    local vsp = vSpd or 0
    -- Desired vertical speed (m/s, +up). Space/C command a fixed climb/descend rate; on release brake to zero
    -- then capture & hold; hands-off holds the captured altitude via a gentle proportional outer loop.
    local desiredV, holdErr, holding
    if _svhAltRaise or _svhAltLower then
        -- Alt+Space / Alt+C: MOVE the VTOL hold altitude (vs plain Space/C which is a transient 30 m/s climb). Ramp
        -- up/down at the gentle SVH_ALT_NUDGE rate while held and let the setpoint TRACK the ship's real altitude,
        -- so releasing captures & holds the new height and the HUD "VTOL" readout counts up/down live. Never drive
        -- the target into the ground when lowering near the surface.
        local goDn = _svhAltLower and not _svhAltRaise
        desiredV = goDn and -SVH_ALT_NUDGE or SVH_ALT_NUDGE
        if goDn and (abvGndDet or -1) ~= -1 and abvGndDet < SVH_MIN_AGL then desiredV = 0 end
        if stablized and (abvGndDet or -1) ~= -1 then _svhSet = abvGndDet; _svhRef = "agl"
        else _svhSet = coreAltitude or 0; _svhRef = "alt" end
        holding = false
    elseif _svhHoverUp or _svhHoverDn then
        desiredV = _svhHoverUp and SVH_CLIMB_SPD or -SVH_CLIMB_SPD
        _svhSet = nil; _svhRef = nil; holding = false
    elseif _svhSet == nil then
        -- RELEASED but not settled: brake the vertical velocity to ZERO, THEN capture & hold where it stops
        -- (so releasing doesn't freeze the setpoint mid-climb and let momentum overshoot).
        desiredV = 0; holding = false
        if math.abs(vsp) < SVH_SETTLE_SPD then
            if stablized and (abvGndDet or -1) ~= -1 then _svhSet = abvGndDet; _svhRef = "agl" else _svhSet = coreAltitude or 0; _svhRef = "alt" end
        end
    else
        -- HOLDING the captured altitude (ABSOLUTE by default; height-above-ground only with GRD on + in hover range).
        holding = true
        -- ONE-WAY reference latch. The reference is captured at settle. If we were holding AGL and the ship leaves
        -- hover range - abvGndDet drops to -1 at the ~50m ceiling of small hover engines, and FLICKERS there -
        -- convert ONCE to an absolute-altitude hold at the current altitude. One-way, so it can NEVER thrash agl<->alt
        -- at the flickering ceiling (the old per-tick switch re-captured the setpoint every flicker = the upward
        -- creep). To hold AGL again the pilot re-captures (Space/C release settles a fresh reference).
        if _svhRef == "agl" and (abvGndDet or -1) == -1 then _svhSet = coreAltitude or 0; _svhRef = "alt" end
        local cur
        if _svhRef == "agl" and (abvGndDet or -1) ~= -1 then cur = abvGndDet else cur = coreAltitude or 0; _svhRef = "alt" end
        holdErr = (_svhSet or cur) - cur
        -- Follow the current altitude ONLY when moving fast AWAY from the setpoint (vsp and holdErr opposite signs) -
        -- that's pilot-driven drift the engines can't fully counter (a dive/climb from pitch/thrust), so VTOL accepts
        -- the new altitude and holds it. Moving TOWARD the setpoint is KEPT, so a SLIDER-set target (or a recovery)
        -- makes VTOL fly there like a held Space/C and hold it; pressing Space/C re-captures and overrides the slider.
        if math.abs(vsp) > SVH_FOLLOW_SPD and (vsp * holdErr) < 0 then _svhSet = cur; holdErr = 0 end
        desiredV = math.max(-SVH_HOLD_VMAX, math.min(SVH_HOLD_VMAX, SVH_APCH * holdErr))
        -- Ground floor: within SVH_MIN_AGL of the surface, never command downward. Pressing C still descends
        -- fully (that path sets holding=false).
        if (abvGndDet or -1) ~= -1 and abvGndDet < SVH_MIN_AGL and desiredV < 0 then desiredV = 0 end
    end
    local spdLimKmh = (adjustedAtmoSpeedLimit and adjustedAtmoSpeedLimit > 1) and adjustedAtmoSpeedLimit or 200
    -- ATMO vertical hold: a PD on WORLD-vertical - P (SVH_HOLD_KP*altErr) pulls to the setpoint/slider, D
    -- (-SVH_HOLD_KD*vsp) brakes the vertical velocity - plus a tiny leaky integrator for the steady offset, and a
    -- 1/cos(tilt) authority boost. It ALWAYS stabilizes, including while the pilot holds throttle. On an up-only ship
    -- the "down" commands simply make no thrust, so a pilot climb via pitched thrust is free; a fall is arrested by
    -- up-thrust. (Space/C pass their own rate; space overrides upAmount below with its throttle path.)
    local cmd
    local _dbgAcmd, _dbgTilt = 0, 1
    if inAtmo then
        local tiltCos = math.max(SVH_TILT_MIN, ((worldVertical and -worldVertical) or vec3(0,0,1)):dot(constructUp or vec3(0,0,1)))
        _dbgTilt = tiltCos
        if _svhHoverUp or _svhHoverDn or _svhAltRaise or _svhAltLower then
            cmd = (desiredV * 3.6 / spdLimKmh) / tiltCos            -- pilot Space/C or Alt+Space/Alt+C: pass the rate, boosted
            _svhAtmoI = (_svhAtmoI or 0) * 0.95
        elseif holding and math.abs(holdErr or 0) < SVH_HOLD_DB and math.abs(vsp) < SVH_HOLD_DBV then
            -- DEADBAND: parked on the setpoint with low vertical speed -> command EXACTLY 0 target speed. ArchHUD's
            -- vertical PID is gravity-compensated, so a 0 target = a STEADY hover thrust (fixed, not pulsing). Without
            -- this an up-only ship bang-bangs at the setpoint: it can only CUT engines for "down", then gravity drops
            -- it back through the setpoint and it thrusts again = the audible pulsing. Bleed the integrator here so a
            -- climb transient can't leave a bias that slowly creeps the ship off the hold.
            _svhAtmoI = (_svhAtmoI or 0) * 0.90
            cmd = 0; _dbgAcmd = 0
        else
            local altErr = holdErr or 0                            -- 0 while settling (null vsp only), real while holding
            if holding and math.abs(altErr) < SVH_HOLD_IBAND and math.abs(vsp) < SVH_HOLD_IVMAX then
                _svhAtmoI = (_svhAtmoI or 0) + SVH_HOLD_KI * altErr * dt
            end
            _svhAtmoI = math.max(-SVH_HOLD_IMAX, math.min(SVH_HOLD_IMAX, (_svhAtmoI or 0) * SVH_HOLD_ILEAK))
            local aCmd = SVH_HOLD_KP * altErr - SVH_HOLD_KD * vsp + (_svhAtmoI or 0)   -- world-vertical demand (+up)
            _dbgAcmd = aCmd
            cmd = aCmd / tiltCos
            if (abvGndDet or -1) ~= -1 and abvGndDet < SVH_MIN_AGL and cmd < 0 then cmd = 0 end   -- ground floor
        end
        cmd = math.max(-1, math.min(1, cmd))
    else
        cmd = math.max(-1, math.min(1, desiredV * 3.6 / spdLimKmh))
    end
    upAmount = cmd
    if inAtmo and (not _svhVDbgT or now - _svhVDbgT > 0.5) then _svhVDbgT = now
        _dbg(string.format("[SVH-V] set=%.1f(%s) err=%.1f vsp=%.2f agl=%.1f grd=%s aCmd=%.3f I=%.3f up=%.3f tilt=%.2f %s",
            _svhSet or -1, _svhRef or "?", holdErr or 0, vsp, abvGndDet or -1, tostring(stablized and true or false),
            _dbgAcmd, _svhAtmoI or 0, upAmount or 0, _dbgTilt,
            (_svhHoverUp and "UP") or (_svhHoverDn and "DN")
            or (_svhAltRaise and "A+") or (_svhAltLower and "A-") or (holding and "HOLD" or "settle"))) end
    -- SPACE: the vertical axis is byThrottle (can't be flipped per-axis; upAmount & setTargetSpeedCommand are both
    -- ignored - confirmed vCmdType stays 0). Drive the vertical THROTTLE directly. It's NOT gravity-compensated, so
    -- a trim integrator learns the hover throttle (grown only near the target speed to avoid windup) and P tracks
    -- desiredV. At desiredV=0 the trim settles to the exact gravity-hold throttle = a steady hover.
    if not inAtmo then
        local vErr = desiredV - vsp
        -- Learn/adjust the trim (gravity-hold throttle) whenever the pilot is NOT actively climbing/descending via
        -- Space/C. This INCLUDES the hold loop's gentle +/-HOLD_VMAX correction, so a wound-up trim can UNWIND -
        -- gating on |desiredV|<0.5 froze it during the descend-to-setpoint (dV=-2), leaving a too-high trim (0.74)
        -- riding the ship up in a permanent climb. Frozen only during Space/C so a real climb/descend can't drag it.
        if not (_svhHoverUp or _svhHoverDn) then
            _svhVTrim = math.max(0, math.min(1, (_svhVTrim or 0) + SVH_VKI * vErr * dt))
        end
        _svhVThr = math.max(-1, math.min(1, (_svhVTrim or 0) + SVH_VKP * vErr))
        -- CRITICAL: ArchHUD (apclass:2989) only APPLIES the vertical throttle when upAmount~=0 OR the pilot is
        -- holding Space/C; otherwise it RESETS the vertical engines to zero every frame. On release both are 0, so
        -- our brake/hold throttle was being thrown away (=the "no catch"). Keep upAmount nonzero so the gate passes.
        upAmount = (math.abs(_svhVThr) > 0.001) and _svhVThr or 0.001
        pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.vertical, _svhVThr) end)
    end
    -- INSUFFICIENT-LIFT WARNING: pilot is holding Space (commanding a real climb) but the ship isn't rising -
    -- vertical thrust ~ weight here (typically the hover ceiling). Debounced ~1s so it doesn't fire during the
    -- normal ramp-up. Shows an info line on the SRT flight-ctrl panel (screenMessage) for 10s per attempt.
    if _svhHoverUp and desiredV > 5 and vsp < 1.5 then
        _svhStuckLiftT = _svhStuckLiftT or now
        if now - _svhStuckLiftT > 1.0 then
            screenMessage = "\u{24D8} VTOL thrust insufficient - can't climb higher"
            _svhLiftWarnUntil = now + 10
        end
    else
        _svhStuckLiftT = nil
    end
    if _svhLiftWarnUntil and now > _svhLiftWarnUntil then   -- auto-clear after 10s (unless overwritten since)
        if screenMessage == "\u{24D8} VTOL thrust insufficient - can't climb higher" then screenMessage = "" end
        _svhLiftWarnUntil = nil
    end
    if not _svhVT or now - _svhVT > 1 then _svhVT = now
        _dbgV(string.format("[SVH] LIFT vSpd=%.1f dV=%.1f up=%.3f | vThr=%.2f trim=%.2f inAtmo=%s gear=%s",
            vsp, desiredV, cmd, _svhVThr or 0, _svhVTrim or 0, tostring(inAtmo), tostring(GearExtended))) end
end

-- Toggle the mode. Wire an SRT_controls button to APCommand "VertHold". Overrides normal flight.
function cmdToggleVertHold()
    SRTVertHold = not SRTVertHold
    if SRTVertHold then
        Autopilot=false; VectorToTarget=false; BrakeLanding=false; Reentry=false
        AutoTakeoff=false; spaceLaunch=false; IntoOrbit=false; followMode=false
        AltitudeHold=false; VertTakeOff=false
        _svhRef=nil; _svhPrevT=nil
        _svhHoverUp=nil; _svhHoverDn=nil; _svhVTrim=nil; _svhVThr=nil; _svhAtmoI=nil   -- fresh vertical controllers
        _dbg("[SRT-A] Vertical Hold ON (hover; Space/C set altitude)")
        _svhCheckEngines(); _svhThrustInfo()   -- inform (don't refuse) if an axis lacks thrust here
        -- Turn DU's ground-altitude stabilization OFF: in VTOL we drive lift with the vertical strafe PID
        -- (boosters primary, hover engines assist). The auto-hold would fight/pulse against that. _svhControl
        -- re-asserts this each tick in case something re-activates it.
        local nc = Nav and Nav.axisCommandManager
        if nc then pcall(function() nc:deactivateGroundEngineAltitudeStabilization() end) end
    else
        upAmount=0; _svhHoverUp=nil; _svhHoverDn=nil; _svhVTrim=nil; _svhVThr=nil; _svhAtmoI=nil
        -- clear the space vertical throttle we were driving, or the boosters latch on and keep firing after exit
        pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.vertical, 0) end)
        _dbg("[SRT-A] Vertical Hold OFF")
    end
    if SRTDB then pcall(SRTDB.setStringValue, "srtVertHold", tostring(SRTVertHold)) end  -- persist across reboots
end

-- Toggle CPLD / coupled mode: the horizontal coast-brake. Wire an SRT_controls button to APCommand "CPLD"
-- (replacing the old "Collision" button). Active only in VTOL when in atmo, but in any flight mode in space.
function cmdToggleCoupled()
    SRTCoupled = not SRTCoupled
    if not SRTCoupled then _svhClearBrake() end   -- release inputs AND zero the latched commands on disengage
    _dbg("[SRT-A] Coupled (coast-brake) " .. (SRTCoupled and "ON" or "OFF"))
    if SRTDB then pcall(SRTDB.setStringValue, "srtCoupled", tostring(SRTCoupled)) end
end

-- LINEAR mode: master toggle. Turns VTOL + CPLD on together and adds a drone-style remap - W/S = forward/back
-- strafe, A/D = yaw, Q/E = lateral strafe - while auto-leveling the ship. It does NOT lock VTOL/CPLD: the pilot
-- can switch either off afterward (e.g. to facedive), which restores normal pitch control because the remap +
-- leveling are gated on SRTVertHold. Wire an SRT_controls button to APCommand "Linear".
function cmdToggleLinear()
    SRTLinear = not SRTLinear
    if SRTLinear then
        _svhLinPrevVTOL = SRTVertHold   -- remember what was already active so disengaging Linear restores it
        _svhLinPrevCPLD = SRTCoupled
        if not SRTVertHold then cmdToggleVertHold() end   -- bundle VTOL (also runs the thrust warnings)
        if not SRTCoupled  then cmdToggleCoupled()  end   -- bundle CPLD (horizontal stop-on-release)
        _dbg("[SRT-A] LINEAR ON: W/S strafe, A/D yaw, Q/E strafe, auto-level (VTOL+CPLD engaged)")
    else
        _svhLinYawL=nil; _svhLinYawR=nil; _svhLinStrafeL=nil; _svhLinStrafeR=nil; yawInput=0; pitchInput=0; rollInput=0
        -- Restore the pre-Linear state instead of forcing both off: only switch off the modes Linear itself turned
        -- on (that weren't already active). If VTOL/CPLD were on before Linear, keep them on.
        if SRTVertHold and not _svhLinPrevVTOL then cmdToggleVertHold() end
        if SRTCoupled  and not _svhLinPrevCPLD then cmdToggleCoupled()  end
        _svhLinPrevVTOL = nil; _svhLinPrevCPLD = nil
        _dbg("[SRT-A] LINEAR OFF")
    end
    if SRTDB then pcall(SRTDB.setStringValue, "srtLinear", tostring(SRTLinear)) end
end

-- Per-tick in Linear mode (from ExtraOnFlush, after _svhControl): yaw from A/D, and drive pitch/roll to hold
-- the ship perfectly horizontal. Sets the committed angular inputs. pitch/roll are the tilt of the ship axes
-- vs world-up; we command an opposing angular rate (P on tilt + D on tilt rate). Signs are tunable-flippable.
function _svhLevel()
    local yaw = (_svhLinYawR and 1 or 0) - (_svhLinYawL and 1 or 0)
    yawInput = SVH_YAW_SIGN * yaw * SVH_YAW_RATE
    -- Q/E lateral strafe: only override LeftAmount while a strafe key is held (else leave CPLD's coast-brake
    -- value in place). Runs after _svhControl/CPLD, so this wins while strafing; CPLD nulls the drift on release.
    if _svhLinStrafeR or _svhLinStrafeL then
        LeftAmount = SVH_LAT_SIGN * ((_svhLinStrafeR and 1 or 0) - (_svhLinStrafeL and 1 or 0)) * SVH_STRAFE_THR
    end
    -- Level using ArchHUD's OWN attitude angles + its autoRoll sign - no coordinate-handedness guessing (the
    -- asin and cross-product versions both flipped the ship because DU's frame handedness didn't match). ArchHUD
    -- autoRoll does: targetAngularVelocity += (-k*adjustedRoll)*constructForward, i.e. rollInput ~ -adjustedRoll
    -- drives roll->0. adjustedRoll spans +-180, so an upside-down ship (roll ~ +-180) gets a strong correction
    -- and rolls back UPRIGHT (asin/cross read ~0 at inverted and settled it on its head). Pitch is analogous.
    local pRate, rRate = 0, 0
    pcall(function()
        local av = vec3(DUConstruct.getWorldAngularVelocity())
        pRate = av:dot(constructRight or vec3(0,1,0)); rRate = av:dot(constructForward or vec3(1,0,0))
    end)
    rollInput  = math.max(-1, math.min(1, SVH_LVL_RSIGN * (-SVH_LVL_KP * ((adjustedRoll  or 0) / 180) - SVH_LVL_KD * rRate)))
    pitchInput = math.max(-1, math.min(1, SVH_LVL_PSIGN * (-SVH_LVL_KP * ((adjustedPitch or 0) / 180) - SVH_LVL_KD * pRate)))
end

-- VTOL AP "precision hop": ArchHUD's aero AP circles a target on ships without aero yaw. This instead TURNS in
-- place to face the target (hover yaw), then flies straight forward to it, holding altitude, GRD on, collision
-- braking respected. Uses the coords ArchHUD already stored and suppresses its aero steering. APCommand "HopAP".
function cmdToggleHopAP()
    SRTHopAP = not SRTHopAP
    if SRTHopAP then
        if not SRTVertHold then cmdToggleVertHold() end   -- VTOL owns the altitude hold
        if not stablized then stablized = true
            pcall(function() Nav.axisCommandManager:activateGroundEngineAltitudeStabilization(currentGroundAltitudeStabilization or 0) end) end
        CollisionSystem = true                            -- keep forward-collision detection/braking on
        _svhHopTarget = nil; _svhHopLanding = nil; _svhHopStopping = nil
        _dbg("[SRT-A] VTOL AP HOP ON (set a destination; it climbs, turns to face and flies there)")
    else
        _svhHopTarget = nil; yawInput = 0; PlayerThrottle = 0
        if SRTVertHold then                               -- capture & hold current altitude (see resetAP note): keeps
            _svhHoverUp = nil; _svhHoverDn = nil            -- the ship from sinking below where the hop was toggled off
            if stablized and (abvGndDet or -1) ~= -1 then _svhSet = abvGndDet; _svhRef = "agl"
            else _svhSet = coreAltitude or 0; _svhRef = "alt" end
        end
        _dbg("[SRT-A] VTOL AP HOP OFF")
    end
    if SRTDB then pcall(SRTDB.setStringValue, "srtHopAP", tostring(SRTHopAP)) end
end

-- Per-tick hop nav (from ExtraOnFlush, AFTER _svhControl which holds altitude). Drives yawInput + PlayerThrottle.
function _svhHopControl()
    -- refresh target from ArchHUD's selection; keep its aero AP disengaged so the two don't fight (the circling)
    pcall(function()
        -- Prefer the actual clicked waypoint (CustomTarget.position). AutopilotTargetCoords is only a fallback:
        -- atlasclass aims it at the PLANET CENTER until ArchHUD aligns, and since we disable Autopilot it may
        -- never align - flying at the planet center is why some destinations "kept failing". If both are gone
        -- (reset dest / clearAll), drop ours so the hop stops instead of coasting to the stale target.
        if CustomTarget and CustomTarget.position then _svhHopTarget = vec3(CustomTarget.position)
        elseif AutopilotTargetCoords then _svhHopTarget = vec3(AutopilotTargetCoords)
        else _svhHopTarget = nil end
    end)
    if Autopilot or VectorToTarget then Autopilot = false; VectorToTarget = false end
    -- own the flight: cancel ArchHUD's auto-takeoff so it doesn't fight us (leave a real collision brake alone)
    if AutoTakeoff then AutoTakeoff = false end
    if spaceLaunch then spaceLaunch = false end
    if BrakeIsOn == "ATO Hold" then BrakeIsOn = false end
    local now = time or DUSystem.getArkTime()
    local _hopDbg = (not _svhHopDbgT or now - _svhHopDbgT > 0.5); if _hopDbg then _svhHopDbgT = now end
    if not _svhHopTarget then
        yawInput = 0
        if _hopDbg then _dbg("[HOP] running but NO TARGET (CustomTarget.position & AutopilotTargetCoords both nil) - idle") end
        return
    end
    local up = (worldVertical and worldVertical:len() > 0.01) and -worldVertical or vec3(0,0,1)
    -- STOP phase: reached the target horizontally -> kill ALL horizontal velocity BEFORE descending, so the ship
    -- doesn't keep gliding forward past the target while it drops. Hold altitude, full ship brakes, no throttle.
    if _svhHopStopping then
        local vel = constructVelocity or vec3()
        local vHoriz = (vel - vel:project_on(up)):len()
        BrakeIsOn = true; upAmount = 0; yawInput = 0; PlayerThrottle = 0
        _svhHoverUp = nil; _svhHoverDn = nil; _svhSet = nil
        pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.longitudinal, 0) end)
        if not _svhHopStopT or now - _svhHopStopT > 0.5 then _svhHopStopT = now
            _dbg(string.format("[SVH] HOP stopping over target: vHoriz=%.1f", vHoriz)) end
        if vHoriz < SVH_HOP_STOPV then                    -- stopped -> descend straight down in a brake-landing
            _svhHopStopping = false; _svhHopLanding = true; BrakeIsOn = false
            _dbg("[SRT-A] VTOL AP HOP stopped over target - descending")
        end
        return
    end
    -- LANDING phase: at 120m we're ABOVE hover-engine range (agl=-1) so ArchHUD's BrakeLanding has nothing to
    -- descend on. Drive the descent ourselves; the pilot can hit the brakes ANY time to PAUSE it (collisions).
    if _svhHopLanding then
        local agl = abvGndDet or -1
        if BrakeIsOn then                                 -- pilot / collision brake -> PAUSE descent, hold, respect it
            upAmount = 0; _svhHoverUp = nil; _svhHoverDn = nil; _svhSet = nil; yawInput = 0; PlayerThrottle = 0
            if not _svhHopLandT or now - _svhHopLandT > 0.5 then _svhHopLandT = now
                _dbg(string.format("[SVH] HOP landing PAUSED (brake): agl=%.1f", agl)) end
            return
        end
        if agl ~= -1 then                                 -- dropped INTO hover range -> hand off to ArchHUD.
            -- Our raw down-command stalls here: once in hover range ArchHUD gravity-HOLDS the hover engines, so
            -- upAmount can't push the ship down. ArchHUD's BrakeLanding descends through the hover range, BUT it
            -- only starts dropping once horizontal drift is under `allowedHorizontalDrift` (default 0.05 m/s - so
            -- tight the ship never reaches it and just hovers). Raise it so it actually settles.
            allowedHorizontalDrift = 0.8
            SRTVertHold = false; SRTHopAP = false; _svhHopLanding = false; BrakeLanding = true; upAmount = 0
            _svhRestoreVTOL = true                        -- once ArchHUD finishes the landing, return to VTOL mode
            Autopilot = false; VectorToTarget = false; LeftAmount = 0   -- nothing re-drives toward target on the deck
            -- Clear any residual throttle command. If CPLD was on, _svhHorizBrake left a REVERSE-brake throttle
            -- (rev<0); once VTOL exits that command persists and slides the ship backward across the ground.
            PlayerThrottle = 0; _svhMyThr = nil
            pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.longitudinal, 0) end)
            pcall(function() Nav.control.deployLandingGears() end); GearExtended = true
            _dbg("[SRT-A] VTOL AP HOP in hover range -> ArchHUD BrakeLanding")
            return
        end
        -- Still ABOVE hover range (agl == -1): drive the descent ourselves (cut lift, gravity/boosters take it down).
        local spdLim = (adjustedAtmoSpeedLimit and adjustedAtmoSpeedLimit > 1) and adjustedAtmoSpeedLimit or 200
        upAmount = math.max(-1, (-SVH_HOP_DESCENT) * 3.6 / spdLim)     -- overrides _svhControl's vertical (runs after)
        _svhHoverUp = nil; _svhHoverDn = nil; _svhSet = nil; yawInput = 0; PlayerThrottle = 0
        if not _svhHopLandT or now - _svhHopLandT > 0.5 then _svhHopLandT = now
            _dbg(string.format("[SVH] HOP descending: agl=%.1f vSpd=%.1f alt=%.0f",
                agl, vSpd or 0, coreAltitude or 0)) end
        return
    end
    -- CLIMB to the takeoff altitude FIRST, THEN fly. Target absolute alt = ground-at-engage + AutoTakeoffAltitude
    -- (same as ArchHUD's ATO, apclass HoldAltitude = coreAltitude + AutoTakeoffAltitude). coreAltitude has no
    -- hover-range cap, so it works all the way up. Without this the ship just skims straight at ground level.
    -- Flight altitude = AutoTakeoffAltitude ABOVE THE DESTINATION's ground. The target sits on the ground, so its
    -- absolute altitude = our altitude + the vertical offset to it (toT . up). Robust whether we engaged landed or
    -- already airborne - the old "altitude-at-engage + ATO" sent the ship to ATO above wherever it happened to be
    -- hovering (engage at 112m + 98 = 210m instead of ~98m over the target).
    local toT = _svhHopTarget - (worldPos or vec3())
    local horiz = toT - toT:project_on(up)
    local dist = horiz:len()
    local tgtAlt = (coreAltitude or 0) + toT:dot(up) + (AutoTakeoffAltitude or 100)
    local altErr = tgtAlt - (coreAltitude or 0)
    local atAlt = math.abs(altErr) <= 3
    -- PROPORTIONAL climb/descent that eases toward the target (bang-bang at a fixed 30 m/s overshot the band and
    -- oscillated up/down/up when the slider was dragged mid-flight). upAmount set directly (runs after _svhControl).
    local climbV = math.max(-SVH_CLIMB_SPD, math.min(SVH_CLIMB_SPD, altErr * SVH_HOP_ALTK))
    local _spdLimV = (adjustedAtmoSpeedLimit and adjustedAtmoSpeedLimit > 1) and adjustedAtmoSpeedLimit or 200
    _svhHoverUp = nil; _svhHoverDn = nil; _svhSet = nil
    upAmount = math.max(-1, math.min(1, climbV * 3.6 / _spdLimV))
    if dist < SVH_HOP_ARRIVE then                         -- over the target -> STOP horizontally, THEN descend
        _svhHopStopping = true
        stablized = false                                 -- release GRD so hover engines don't fight the descent
        yawInput = 0; PlayerThrottle = 0; _svhHoverUp = nil
        pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.longitudinal, 0) end)
        _dbg("[SRT-A] VTOL AP HOP over target - stopping")
        return
    end
    local dir = horiz:normalize()
    local fwd = (constructForward or vec3(1,0,0)); fwd = fwd - fwd:project_on(up)
    fwd = (fwd:len() > 0.01) and fwd:normalize() or vec3(1,0,0)
    local bearing = math.atan(fwd:cross(dir):dot(up), fwd:dot(dir))   -- signed angle to target (0 = facing it)
    local yawRate = 0
    pcall(function() yawRate = vec3(DUConstruct.getWorldAngularVelocity()):dot(up) end)
    yawInput = math.max(-1, math.min(1, SVH_HOP_YAWSIGN * (SVH_HOP_YAWK * bearing - SVH_HOP_YAWD * yawRate)))
    -- APPROACH: throttle OUT to the cruise profile, but decelerate with the SHIP BRAKES (fast; throttle can't
    -- reverse on most ships). Brake whenever we're faster than the distance-scaled profile so it stops AT target.
    local vTowardT = (constructVelocity or vec3()):dot(dir)
    local desiredV = math.min(SVH_HOP_VMAX, dist * SVH_HOP_APPROACH)
    -- Fly once we've climbed to a SAFE cruise height, not only when we've hit the EXACT target altitude. A weak or
    -- gravity-limited (up-only) climb can stall a few metres shy of it - altErr stuck ~20 - and, gated solely on
    -- altErr<=margin, the ship would then hover FOREVER at zero throttle ("lifted up, but no thrust"). Accept ANY of:
    -- near/above the target altitude (altErr negative = overshoot, also covered), above ground-detection range
    -- (agl=-1 => well clear of terrain), or at least half the takeoff altitude above the local ground.
    local _aglF = abvGndDet or -1
    local _safeAGL = (AutoTakeoffAltitude or 100) * 0.5
    local highEnough = (altErr <= SVH_HOP_FLY_MARGIN) or (_aglF == -1) or (_aglF >= _safeAGL)
    local facing = highEnough and math.abs(bearing) < SVH_HOP_FACE   -- fly when turned toward target + safely airborne
    local thr = 0
    if type(BrakeIsOn) == "string" then                   -- collision / other AP brake engaged (e.g. "Collision")
        thr = 0                                           -- -> HOLD: no forward throttle, and don't clear it, so the
                                                          --    collision brake actually stops the ship (was ignored)
    elseif facing and vTowardT > desiredV + 3 then        -- too fast for the remaining distance -> full ship brakes
        BrakeIsOn = true
    else
        if BrakeIsOn == true then BrakeIsOn = false end    -- release ONLY our own approach brake
        if facing and vTowardT < desiredV - 3 then
            thr = math.max(0, math.min(1, SVH_HOP_THRK * (desiredV - vTowardT)))
        end
    end
    PlayerThrottle = thr   -- NOT _svhMyThr: leave it so CPLD reads a pilot throttle and yields (else it brakes us)
    if thr > 0.02 then _svhThrInputT = time or DUSystem.getArkTime() end   -- force CPLD to yield longitudinal
    pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.longitudinal, thr) end)
    if _hopDbg then _dbg(string.format("[HOP] fly dist=%.0f altErr=%.1f atAlt=%s bear=%.0f facing=%s vT=%.1f thr=%.2f yaw=%.2f",
        dist, altErr, tostring(atAlt), math.deg(bearing), tostring(facing), vTowardT, thr, yawInput)) end
end

-- Alt+W / Alt+S = longitudinal strafe (move forward/back), mirroring Alt+A/D lateral strafe. ArchHUD has
-- no such binding (Alt+W just pitches), so we wrap the action dispatcher CONTROL.startControl/stopControl
-- from userclass and, while Alt is held, drive the longitudinal axis command directly - the same path the
-- 'straferight'/'strafeleft' actions use for lateral. We track our own start so the stop always matches
-- even if Alt is released first (otherwise the strafe could stick on). Runs once (guarded).
function _svhWrapControls()
    if _svhCtrlWrapped or not (CONTROL and CONTROL.startControl and CONTROL.stopControl) then return end
    _svhCtrlWrapped = true
    local origStart, origStop = CONTROL.startControl, CONTROL.stopControl
    -- Alt+W/Alt+S set a flag that _svhControl turns into forward/back strafe THROTTLE (the committed path).
    -- Only meaningful in VTOL/Vertical Hold. Debug prints confirm the interception fires.
    CONTROL.startControl = function(action)
        -- BUGFIX: with the autonomous SRT HUD (or no-HUD) active, block ArchHUD's widget toggle ("3"/option3).
        -- It flips showHud back on, rendering the native HUD ON TOP of the SRT HUD -> render CPU overload /
        -- control-unit shutdown. Only the widget-toggle combos are blocked; Alt+Shift+3 (docked-ship list) passes.
        if action == "option3" and _srtSuppressArchWidgets and not (AltIsOn and holdingShift) then return end
        if SRTVertHold and AltIsOn and action == "forward"  then _svhAltFwd = true; _dbg("[SVH] Alt+W strafe fwd"); return end
        if SRTVertHold and AltIsOn and action == "backward" then _svhAltBwd = true; _dbg("[SVH] Alt+S strafe back"); return end
        -- Alt+Space / Alt+C: RAISE / LOWER the VTOL hold altitude (distinct from plain Space/C climb). AltIsOn
        -- distinguishes them; _svhControl ramps the setpoint while the flag is held (see SVH_ALT_NUDGE). Checked
        -- before the plain up/down handlers below so the Alt-combo isn't swallowed as a climb/descend.
        if SRTVertHold and AltIsOn and action == "up"   then _svhAltRaise = true; _dbg("[SVH] Alt+Space raise VTOL alt"); return end
        if SRTVertHold and AltIsOn and action == "down" then _svhAltLower = true; _dbg("[SVH] Alt+C lower VTOL alt");   return end
        -- LINEAR mode remap (gated on VTOL active, so switching VTOL off restores normal pitch/roll for a
        -- facedive): W/S = fore/aft strafe, A/D (yawleft/yawright) = yaw, Q/E (left/right) = lateral strafe.
        if SRTLinear and SRTVertHold then
            if action == "forward"  then _svhAltFwd     = true; return end
            if action == "backward" then _svhAltBwd     = true; return end
            if action == "yawleft"  then _svhLinYawL    = true; return end
            if action == "yawright" then _svhLinYawR    = true; return end
            if action == "left"     then _svhLinStrafeL = true; return end
            if action == "right"    then _svhLinStrafeR = true; return end
        end
        -- VTOL: capture Space/C (up/down) as hold-flags. ArchHUD's AP.vertical would deactivate the ground
        -- stabilization and drive a raw strafe; instead _svhControl reads these flags to command a smooth
        -- climb/descend SPEED through the vertical-lift PID. Swallow so AP.vertical never runs.
        if SRTVertHold and action == "up"   then _svhHoverUp = true;
            pcall(function() Nav.control.retractLandingGears() end); GearExtended = false   -- VTOL takeoff (Space): raise the gear
            _dbg("[SVH] climb hold");  return end
        if SRTVertHold and action == "down" then _svhHoverDn = true;  _dbg("[SVH] descend hold"); return end
        -- Pilot scrolled the throttle: mark the time so CPLD yields the longitudinal axis (its single-scroll
        -- step is smaller than the brake-disambiguation noise, so it must be detected here, not by delta). We
        -- do NOT return - ArchHUD still applies the scroll to PlayerThrottle.
        if SRTCoupled and (action == "speedup" or action == "speeddown") then _svhThrInputT = DUSystem.getArkTime() end
        -- Mousewheel CLICK = "stopengines", which toggles throttle full<->0 by testing PlayerThrottle~=0. While
        -- CPLD holds a brake value there the toggle always sees non-zero and only ever picks 0. Strip our brake
        -- bias so it sees the pilot's real ~0 (-> toggles to FULL), and yield CPLD so it isn't re-braked.
        if SRTCoupled and action == "stopengines" then
            _svhThrInputT = DUSystem.getArkTime()
            if _svhMyThr ~= nil then
                local p = (PlayerThrottle or 0) - _svhMyThr; if math.abs(p) < 0.03 then p = 0 end
                PlayerThrottle = math.max(-1, math.min(1, p)); _svhMyThr = nil
            end
        end
        return origStart(action)
    end
    CONTROL.stopControl = function(action)
        if action == "forward"  and _svhAltFwd then _svhAltFwd = nil; return end
        if action == "backward" and _svhAltBwd then _svhAltBwd = nil; return end
        if action == "yawleft"  and _svhLinYawL    then _svhLinYawL    = nil; return end   -- Linear yaw release
        if action == "yawright" and _svhLinYawR    then _svhLinYawR    = nil; return end
        -- Linear strafe release: clear LeftAmount so CPLD stops reading our last strafe value as pilot input
        -- (that's what left it coasting sideways) and brakes the drift to a stop.
        if action == "left"     and _svhLinStrafeL then _svhLinStrafeL = nil; LeftAmount = 0; return end
        if action == "right"    and _svhLinStrafeR then _svhLinStrafeR = nil; LeftAmount = 0; return end
        -- Release the Alt+Space/Alt+C VTOL-altitude nudge (setpoint is left where it reached -> held there).
        if action == "up"   and _svhAltRaise then _svhAltRaise = nil; return end
        if action == "down" and _svhAltLower then _svhAltLower = nil; return end
        -- Release the hover ramp; swallow so ArchHUD's AP.vertical(stop) can't re-run and deactivate.
        if _svhHoverUp and action == "up"   then _svhHoverUp = nil; return end
        if _svhHoverDn and action == "down" then _svhHoverDn = nil; return end
        return origStop(action)
    end
end

-- Detect available thrust per ship axis (engine layout is static, so we cache on engage). Vertical is
-- required for VTOL at all; lateral is required for the sideways coast-brake (without it, just coast).
function _svhCheckEngines()
    local function axisThrust(tags, axisLocal)
        local total = 0
        for _, tag in ipairs(tags) do
            pcall(function()
                local t = DUConstruct.getMaxThrustAlongAxis(tag, axisLocal)
                if type(t) == "table" then total = total + math.max(math.abs(t[1] or 0), math.abs(t[2] or 0)) end
            end)
        end
        return total
    end
    local upL    = {0,0,1}; pcall(function() upL    = DUConstruct.getOrientationUp()    end)
    local rightL = {1,0,0}; pcall(function() rightL = DUConstruct.getOrientationRight() end)
    _svhHasVert  = axisThrust({"thrust analog vertical fueled ","vertical airfoil , vertical ground ","hover","vertical ground","thrust analog vertical"}, upL) > 1
    _svhHasLat   = axisThrust({"thrust analog lateral fueled ","lateral airfoil , lateral ground ","thrust analog lateral"}, rightL) > 1
    -- hover/ground engines specifically (they do DU's ground-altitude stabilization). If present + GRD on,
    -- VTOL lets THEM hold the vertical (with the target pinned to the current height), instead of upAmount.
    _svhHasHover = axisThrust({"hover","vertical ground","ground"}, upL) > 1
    -- Real vertical BOOSTERS (space/atmo thrusters) - distinct from hover engines. Without these the ship can
    -- only hover within hover-engine range; it can't climb freely at altitude, so we inform the pilot.
    local boostN = axisThrust({"thrust analog vertical fueled ","thrust analog vertical"}, upL)
    _svhHasVertBoost = boostN > 1
    -- Longitudinal (fore/aft) thrust, and lateral ASYMMETRY: a ship can have rear thrust but no sideways thrust,
    -- or strafe only one way (a single lateral axis). Both matter for CPLD/Linear, so we warn about them.
    local fwdL = {1,0,0}; pcall(function() fwdL = DUConstruct.getOrientationForward() end)
    _svhHasLon = axisThrust({"thrust analog longitudinal fueled ","thrust analog longitudinal"}, fwdL) > 1
    local latPos, latNeg = 0, 0
    for _, tag in ipairs({"thrust analog lateral fueled ","lateral airfoil , lateral ground ","thrust analog lateral"}) do
        pcall(function() local t = DUConstruct.getMaxThrustAlongAxis(tag, rightL); if type(t) == "table" then latPos = latPos + math.abs(t[1] or 0); latNeg = latNeg + math.abs(t[2] or 0) end end)
    end
    _svhLatAsym = _svhHasLat and (math.min(latPos, latNeg) < 1)   -- one side has thrust, the other essentially none
    -- Can the vertical engines HOLD the ship up in the CURRENT gravity well? Sustained vertical lift (hover +
    -- vertical boosters; airfoils excluded - they need airspeed) vs weight = mass*g. Zero-g (space) = nothing to
    -- hold, so no check (_svhTWR = nil). Engage-time snapshot of the ship in its current environment.
    local vertN = axisThrust({"hover","vertical ground","ground","thrust analog vertical fueled ","thrust analog vertical"}, upL)
    local m = 1; pcall(function() m = DUConstruct.getMass() end)
    local g = 0; pcall(function() g = DUConstruct.getGravityIntensity() or 0 end)
    if g < 0.05 then pcall(function()   -- fallback: magnitude of the gravity vector, any table/vec format
        local gv = DUConstruct.getWorldGravity()
        if type(gv) == "table" then
            local x = gv[1] or gv.x or 0; local y = gv[2] or gv.y or 0; local z = gv[3] or gv.z or 0
            g = math.sqrt(x*x + y*y + z*z)
        end
    end) end
    _svhTWR = (g > 0.05 and m > 0) and (vertN / (m * g)) or nil
    -- Booster-only TWR: above the hover-engine altitude range ONLY the vertical boosters lift (hover engines
    -- cut out). If boosters alone can't beat gravity, the ship stalls at the hover ceiling and won't climb.
    _svhBoostTWR = (g > 0.05 and m > 0) and (boostN / (m * g)) or nil
end

-- VTOL is NOT refused for missing thrust (e.g. a ship with space-only vertical engines reads zero in atmo
-- but is fine in space). We just INFORM which axes have no thrust in the CURRENT environment.
function _svhThrustInfo()
    local notes = {}
    -- No vertical at all -> can't hold; only hover engines (no boosters) -> limited to hover range.
    if not _svhHasVert then
        notes[#notes+1] = "no vertical thrust"
    elseif _svhHasHover and not _svhHasVertBoost then
        notes[#notes+1] = "vertical limited to hover range"
    end
    -- Vertical thrust present but too weak to counter gravity here -> it cannot hold the ship up.
    if _svhHasVert and _svhTWR and _svhTWR < 1.0 then
        notes[#notes+1] = string.format("thrust %.0f%% of weight - can't hover", _svhTWR * 100)
    end
    -- Can hover (hover engines) but the boosters ALONE can't beat gravity -> stalls at the hover ceiling, won't
    -- climb higher (exactly the "can't get above ~100m" case). Only meaningful if it can hover at all.
    if _svhHasHover and _svhHasVertBoost and _svhBoostTWR and _svhBoostTWR < 1.0 and (not _svhTWR or _svhTWR >= 1.0) then
        notes[#notes+1] = string.format("above hover range only %.0f%% weight", _svhBoostTWR * 100)
    end
    if not _svhHasLat then notes[#notes+1] = "no lateral thrust"        -- rear thrust but no sideways thrust
    elseif _svhLatAsym then notes[#notes+1] = "lateral thrust one-sided" end
    if #notes > 0 then
        local joined = table.concat(notes, "; ")
        msgText = "\u{24D8} VTOL: " .. joined
        msgTimer = 7
        -- Also surface it on the SRT_controls screen: screenMessage rides the "HUD" payload's msg field
        -- (PB -> screen), capped at 60 chars.
        screenMessage = ("VTOL: " .. joined):sub(1, 60)
        DUSystem.print("[SRT-A] VTOL info: " .. joined)
    end
end

function cmdToggleFreeze()
	_dbg("[SRT-A] Calling cmdToggleFreeze")
    if isRemote() then
        if DUPlayer.isFrozen() then
            DUPlayer.freeze(false)
            _dbg("[SRT-A] Remote freeze: OFF")
        else
            DUPlayer.freeze(true)
            _dbg("[SRT-A] Remote freeze: ON (pitch/yaw/roll enabled)")
        end
    else
        _dbg("[SRT-A] Remote freeze only works while using a Remote Controller.")
    end
end

function cmdToggleFollowMode()
    if isRemote() then
        followMode = not followMode
        if followMode then
            Autopilot       = false
            RetrogradeIsOn  = false
            ProgradeIsOn    = false
            AltitudeHold    = true
            Reentry         = false
            BrakeLanding    = false
            AutoTakeoff     = false
            OldGearExtended = GearExtended
            GearExtended    = false
            if CONTROL and CONTROL.landingGear then
                CONTROL.landingGear(false)
            elseif ELL and ELL.gearDown then
                ELL.gearDown(false)
            end
            if ELL and ELL.setTargetGroundAltitude then
                local h = TargetHoverHeight or 10
                ELL.setTargetGroundAltitude(h)
                _dbg("[SRT-A] FollowMode: target hover height set to " .. tostring(h))
            else
                _dbg("[SRT-A] FollowMode: using AltitudeHold only (no navCom)")
            end
        else
            BrakeIsOn    = "Follow Off"
            autoRoll     = autoRollPreference
            GearExtended = OldGearExtended
            if CONTROL and CONTROL.landingGear then
                CONTROL.landingGear(true)
            elseif ELL and ELL.gearDown then
                ELL.gearDown(true)
            end
        end
    else
        msg("Follow Mode only works with Remote controller")
        followMode = false
    end
end

function turningToTarget(targetPos, tolerance)
    if not targetPos or not worldPos then return nil end
    local tol = tolerance or 0.002
    local targetDir = (targetPos - worldPos):normalize()
    local fwd = vec3(DUConstruct.getWorldOrientationForward())
    local dot = math.max(-1, math.min(1, fwd:dot(targetDir)))
    return math.acos(dot) < tol
end


--------------------------------------------------
--  WRECK HUNT FUNCTIONS
--------------------------------------------------

function wreckFlightHandler()
    if not flagWreckHunting then return end
    local nextCheck    = 2
    local shipSpeedKMH = currentSpeedKmh()

    local targetSpeed = (string.sub(string.lower(AutopilotTargetName or ""), 1, #wreckPrefix) == wreckPrefix)
                        and wreckSpeedApproach
                        or  wreckSpeed

    if lastTargetSpeed == nil then lastTargetSpeed = targetSpeed end
    if targetSpeed ~= lastTargetSpeed then
        if targetSpeed > lastTargetSpeed then
            -- Cap was raised: clear thrust kill so AP can accelerate to new limit
            flagThrustKilled = false
            AP.cmdThrottle(1)
            screenMessage = "Speed cap raised to " .. targetSpeed .. " km/h - accelerating"
        else
            -- Cap was lowered below current speed: brake down to new limit
            if shipSpeedKMH > targetSpeed then
				AP.cmdThrottle(0)
                AP.BrakeToggle("On")
                flagThrustKilled = true
                screenMessage = "Speed cap lowered - braking to " .. targetSpeed .. " km/h"
				nextCheck = 0.2
            else
                flagThrustKilled = false
            end
        end
        lastTargetSpeed = targetSpeed
    end

-- Release brakes once we've slowed below the cap
    if flagThrustKilled and shipSpeedKMH < targetSpeed then
        AP.BrakeToggle("Off")
        flagThrustKilled = false
        nextCheck = 2
        screenMessage = "Speed cap reached - resuming AP"
        _sendDirty = true
    elseif flagThrustKilled and shipSpeedKMH >= targetSpeed then
        -- Still braking - keep refresh fast to catch the threshold precisely
        nextCheck = 0.2
    end

    if not (Autopilot or spaceLaunch or IntoOrbit or AP.braking) then
        if shipSpeedKMH < 1 then
            flagThrustKilled = false
            flagAligned      = false

            if CustomTarget ~= nil then
                local destName = CustomTarget.name
                if destName == "0-Temp" then
                    local dOk, d = pcall(function() return (CustomTarget.position - worldPos):len() end)
                    if not dOk then
                        screenMessage = "Wreck hunt vicinity waypoint invalid, stopping wreck hunt"
                        flagWreckLaunchFailed = true
                        wreckFailSeq          = wreckFailSeq + 1
                        stopWreck()
                        return
                    end
                    if d < 5000 then
                        ATLAS.ClearCurrentPosition()
                        screenMessage = "[Stage 1] Arrived at vicinity. Scanning for wrecks..."
                        wreckHunter(SRTSpaceRadar)
                    else
                        screenMessage = "[Stage 1] Headed to wreck vicinity"
                        engageAP("0-Temp")
                        return
                    end
                end
            elseif targetCoords == nil then
                screenMessage = "No wrecks nor '0-Temp' waypoint found, stopping wreck hunt"
                flagWreckLaunchFailed = true
                wreckFailSeq          = wreckFailSeq + 1
                stopWreck()
                return
            end

            if targetCoords ~= nil then
                local d = (targetCoords - worldPos):len()
                if d < zDist * 2 then
                    screenMessage = "[Stage 3] Arrived at wreck: " .. wreckName
                    stopWreck()
                elseif d < 5 * AutopilotSpaceDistance then
                    flagThrustKilled = false
                    screenMessage    = "[Stage 3] Final approach: " .. wreckName
                    nextCheck        = 0.2
                    movedCoords      = wreckCoordMover(targetCoords, true)
                    engageAP(movedCoords)
                    AP.cmdThrottle(0.05)
                else
                    screenMessage = "[Stage 2] Flying to wreck: " .. wreckName
					flagApproachingWreck = true
                    nextCheck     = 2
                    movedCoords   = wreckCoordMover(targetCoords, false)
                    engageAP(movedCoords)
                end
            else
                screenMessage = "Scanning for wrecks..."
                wreckHunter(SRTSpaceRadar)
            end
        else
            screenMessage = "Ship moving. Please stop to run WreckHunter"
        end
    else
        local d = (AutopilotTargetCoords - worldPos):len()
        if     d < 5000  then nextCheck = 0.5
        elseif d < 50000 then nextCheck = 2
        else                   nextCheck = 10
        end

        if flagAligned ~= true then
            if turningToTarget(AutopilotTargetCoords, 0.08) ~= true and not flagThrustKilled then
                screenMessage = "Aligning - thrust limited"
                _sendDirty = true
                AP.cmdThrottle(0.01)
            elseif d < 5000 and AutopilotAccelerating and not flagThrustKilled then
                screenMessage    = "Aligned - partial throttle engaged"
                AP.cmdThrottle(0.2)
                flagAligned      = true
                flagThrustKilled = true
            else
                screenMessage = "Aligned - full throttle engaged"
                AP.cmdThrottle(1)
                flagAligned   = true
            end
        else
            screenMessage = "Accelerating to target"
        end

        if shipSpeedKMH > targetSpeed and AutopilotAccelerating and not flagThrustKilled then
            AP.cmdThrottle(0)
            flagThrustKilled = true
            screenMessage = "Cruising at limit: " .. targetSpeed .. " km/h"
        end
    end

    sTimer("waitAP", nextCheck)
end

function wreckCoordMover(tCoords, finalBool)
    if tCoords == nil then return false end
    local normDir       = (tCoords - worldPos):normalize()
    local spaceDistVect = normDir * AutopilotSpaceDistance
    local up = vec3(DUConstruct.getWorldUp())
    if finalBool == true then
        return tCoords + spaceDistVect - 50 - zDist * up
    else
        return tCoords - 4 * spaceDistVect
    end
end

function stopWreck()
	flagApproachingWreck = false
    sStopTimer("waitAP")
    resetAP()
    flagWreckHunting = false
    _sendDirty = true
end

function scanByName(radar, needle)
    needle = string.lower(tostring(needle or ""))
    local out = {}
    local ids = radar.getConstructIds() or {}
    for _, id in ipairs(ids) do
        local name = radar.getConstructName(id) or ""
        if string.find(string.lower(name), needle, 1, true) then
            local identified = (radar.isConstructIdentified(id) == 1)
            local distance   = radar.getConstructDistance(id)
            local wPos       = identified and radar.getConstructWorldPos(id) or nil
            table.insert(out, { id=id, name=name, distance=distance, identified=identified, worldPos=wPos })
        end
    end
    table.sort(out, function(a, b) return (a.distance or math.huge) < (b.distance or math.huge) end)
    return out
end

--------------------------------------------------
--  WRECK LOG  (DB key "wreckLog" = array of {sz,pos,t})
--             (DB key "wreckStats" = {XS,S,M,L,XL,total})
--------------------------------------------------

function wreckLogEntry(radar, id)
    local db = SRTDB
    if not db then 
		srtLog("Userclass: No DB found!", 2)
		return 
	end

    -- Dedup by construct ID within this session
    if loggedWreckIds[id] then return end
    loggedWreckIds[id] = true

    local sz  = radar.getConstructCoreSize(id) or "?"
    local wp  = radar.getConstructWorldPos(id)
    local pos = wp and {x=wp[1], y=wp[2], z=wp[3]} or nil

    local wrecklog = {}
    if db.hasKey("wreckLog") then
        local ok, decoded = pcall(json.decode, db.getStringValue("wreckLog"))
        if ok and type(decoded) == "table" then wrecklog = decoded end
    end
    table.insert(wrecklog, {sz=sz, pos=pos, t=math.floor(DUSystem.getArkTime())})
    db.setStringValue("wreckLog", json.encode(wrecklog))

    local stats = {XS=0, S=0, M=0, L=0, XL=0, total=0}
    if db.hasKey("wreckStats") then
        local ok, decoded = pcall(json.decode, db.getStringValue("wreckStats"))
        if ok and type(decoded) == "table" then stats = decoded end
    end
    stats[sz]    = (stats[sz] or 0) + 1
    stats.total  = (stats.total or 0) + 1
    db.setStringValue("wreckStats", json.encode(stats))
	screenMessage = "Saved wreck stats to DB"
    srtLog("Logged " .. sz .. " wreck (total=" .. stats.total .. ")")
end

function wreckHunter(radar)
    local Radar = radar or SRTSpaceRadar
    if inAtmo or Radar == nil then
        flagWreckHunting      = false
        flagWreckLaunchFailed = true
        wreckFailSeq          = wreckFailSeq + 1
        screenMessage = inAtmo and "Wreck hunting unavailable in atmosphere"
                               or  "Wreck hunting unavailable: no space radar"
        _sendDirty = true
        return
    end
    flagWreckHunting = true
    flagWreckLaunchFailed = false
    targetCoords     = nil
    local matches = scanByName(Radar, wreckPrefix)
    for _, m in ipairs(matches) do
        if Radar.isConstructAbandoned(m.id) then
            local tId     = m.id
            wreckLogEntry(Radar, tId)
            wreckName     = Radar.getConstructName(tId) .. " | " .. Radar.getConstructCoreSize(tId)
            screenMessage = "Found wreck: " .. wreckName
            targetCoords  = vec3(Radar.getConstructWorldPos(tId))
        end
    end
    if targetCoords == nil then
        screenMessage = "No Wrecks found here"
    end
    sTimer("waitAP", 0.1)
end

--------------------------------------------------
--  MAIN COMMUNICATION FUNCTIONS
--------------------------------------------------

-- Declared here (rather than next to _applyHudCycleState below) so
-- sendUpdate() - defined immediately below - can see it as an upvalue.
local _hudCycleState = 0  -- 0=archhud (native), 1=SRTHUD (userclass navball/fuel), 2=no HUD

-- Declared before sendUpdate() (not at its later use site) so sendUpdate() captures it as an
-- upvalue; a later `local` here would shadow it and leave sendUpdate() reading a nil global.
local _corrEnabled = false  -- persisted to DB; default off

function sendUpdate()
    -- VTOL AP (the hop) disables ArchHUD's Autopilot each tick, so include SRTHopAP here or the AP-active
    -- markers/indicators would read "off" during a VTOL AP flight. vtolAP (below) distinguishes it from normal AP.
    local APIsActive = (Autopilot or VectorToTarget or spaceLaunch or IntoOrbit or SRTHopAP) and true or false
    local _speedKmh    = currentSpeedKmh()
    local _maxSpeedKmh = currentMaxSpeedKmh()

    local sendData = {
        fPP            = flagPilotPresent and not (ECU or false),
        APIsActive     = APIsActive,
        sDN            = (AutopilotTargetName or ""):sub(1, 40),
        speedKmh       = _speedKmh,
        maxSpeedKmh    = _maxSpeedKmh,
        followMode     = followMode,
        isFrozen       = DUPlayer.isFrozen(),
        grdMode        = stablized,
        corrEnabled    = _corrEnabled and 1 or 0,
        vHold          = SRTVertHold and 1 or 0,
        vtolAP         = SRTHopAP and 1 or 0,   -- VTOL AP hop active (distinguishes it from a normal AP flight)
        collisionOn    = CollisionSystem and 1 or 0,
        cpldOn         = SRTCoupled and 1 or 0,
        linearOn       = SRTLinear and 1 or 0,
        hoverH         = TargetHoverHeight or 50,
        -- In VTOL the right flight-ctrl slider is "VTOL Hold" - carry the live VTOL setpoint (_svhSet, or the
        -- current altitude before it's captured) so the slider shows/edits it. Falls back to the AP's alt-hold
        -- target when VTOL is off.
        altHoldTgt     = (SRTVertHold and math.floor(((_svhSet or coreAltitude) or 0) + 0.5)) or (AutoTakeoffAltitude or 1000),
        blActive       = BrakeLanding and 1 or 0,
        fWH            = flagWreckHunting or false,
        wrkFailSeq     = wreckFailSeq or 0,
        thrustPct      = math.floor((PlayerThrottle or 0) * 100 + 0.5),
        brakeOn        = (BrakeIsOn and true) or false,
        latDir         = (LeftAmount and LeftAmount ~= 0) and (LeftAmount > 0 and 1 or -1) or 0,
        vertDir        = (upAmount and upAmount ~= 0) and (upAmount > 0 and 1 or -1) or 0,
        msg            = (screenMessage or ""):sub(1, 60),
        ETA            = math.floor((travelTime or 0) + 0.5),
        wrkCapTransit  = wreckSpeed,
        wrkCapApproach = wreckSpeedApproach,
        wrkApproaching = flagApproachingWreck,
        has0Temp       = CustomTarget ~= nil and CustomTarget.name == "0-Temp",
        calibRunning   = _calib ~= nil,
        noCalibHint    = _noCalibHintExpiry and DUSystem.getArkTime() < _noCalibHintExpiry or nil,
    }
    -- Keep the payload under DU's 512-char EMITTER limit. AP-active fills in sDN (target name) + msg (status),
    -- which tips the ~30-field HUD payload over -> DU truncates and spams "Emitter message truncated". Trim the
    -- two variable-length strings only when we're actually over, so normal sends keep the full text.
    local payload = json.encode({"HUD", sendData})
    if #payload > 500 then
        sendData.msg = (screenMessage or ""):sub(1, 20); sendData.sDN = (AutopilotTargetName or ""):sub(1, 18)
        payload = json.encode({"HUD", sendData})
        if #payload > 500 then sendData.msg = ""; payload = json.encode({"HUD", sendData}) end
    end
    local _sendOK = pcall(SRTEmitter.send, emitterChannel, payload)
    if not _sendOK then _sendDirty = true end
end

function sendHudModeChanged()
    local hm = ({[0]="ARCH",[1]="SRT",[2]="NONE"})[_hudCycleState or 0] or "ARCH"
    pcall(SRTEmitter.send, emitterChannel, json.encode({"HudModeChanged", {hudMode = hm}}))
end

-- Whitelist of ArchHUD globals the SRTHUD settings panel (held HUD button) may read/write.
-- Written live to the same plain globals + dbHud_1 keys ArchHUD's own LoadVariables() uses.
local HUD_SETTABLE_VARS = {
    SafeR=true, SafeG=true, SafeB=true,
    PvPR=true, PvPG=true, PvPB=true,
    hudTickRate=true,
    centerX=true, centerY=true, circleRad=true,
    fuelX=true, fuelY=true,
    TargetHoverHeight=true, AutoTakeoffAltitude=true,
}

-- These feed stock ArchHUD's %d-formatted draw code (DrawRollLines/DrawTanks), which errors on
-- a non-integer float ("number has no integer representation") - round them here defensively.
local INTEGER_HUD_VARS = { centerX=true, centerY=true, circleRad=true, fuelX=true, fuelY=true, TargetHoverHeight=true, AutoTakeoffAltitude=true }

local function setHudVar(name, value)
    -- Virtual "VTOL Hold" slider: in VTOL the flight-ctrl panel's right slider sets the altitude VTOL stabilizes
    -- at (its captured setpoint _svhSet), NOT the AP's AutoTakeoffAltitude. Write the setpoint in the reference the
    -- controller is currently using (so _svhControl doesn't immediately recapture it) and clear any manual Space/C
    -- hold so the new target engages right away. Not an ArchHUD global -> handled and returned here.
    if name == "VTOLHold" then
        if value and SRTVertHold then
            _svhHoverUp = nil; _svhHoverDn = nil
            if stablized and (abvGndDet or -1) ~= -1 then _svhSet = value; _svhRef = "agl"
            else _svhSet = value; _svhRef = "alt" end
            _sendDirty = true
        end
        return true
    end
    if not HUD_SETTABLE_VARS[name] or value == nil then return false end
    if INTEGER_HUD_VARS[name] then value = math.floor(value + 0.5) end
    -- Live alt-hold on a NORMAL ArchHUD AP flight: ArchHUD bakes HoldAltitude = floor + AutoTakeoffAltitude once
    -- at engage and never re-reads the slider, so dragging it in flight did nothing. Shift HoldAltitude by the
    -- slider delta here (plain global write, no nav call) so the ship actually climbs/descends. A normal AP flight
    -- runs as Autopilot or VectorToTarget - NOT AltitudeHold - which is why gating only on AltitudeHold missed it;
    -- apclass's altitude control (the HoldAltitude term) is driven by any of these. VTOL is excluded (in VTOL the
    -- slider is the separate "VTOLHold" var handled above; VTOL AP tracks AutoTakeoffAltitude directly).
    if name == "AutoTakeoffAltitude" and (AltitudeHold or Autopilot or VectorToTarget) and type(HoldAltitude) == "number" then
        HoldAltitude = HoldAltitude + (value - (_G[name] or value))
    end
    _G[name] = value
    -- TargetHoverHeight only reaches ArchHUD's ground-altitude target when hover/AutoTakeoff
    -- engages (navCom:setTargetGroundAltitude), so a live slider drag had no effect. Calling
    -- navCom from this network-message thread logs "wrong thread" warnings (and crashed), so
    -- defer it to ExtraOnUpdate (the per-tick Update context) via a pending value.
    if name == "TargetHoverHeight" then
        _pendingHoverHeightApply = value
    end
    if dbHud_1 then
        pcall(dbHud_1.setStringValue, name, json.encode(value))
    end
    -- Navball/fuel rebuild is epsilon-gated (pitch/roll/heading/speed) and won't trip while the
    -- ship sits still, so flag a rebuild here or a slider change stays invisible until next move.
    _hudVarsDirty = true
    return true
end

function sendHudSettings()
    local snap = {}
    for name in pairs(HUD_SETTABLE_VARS) do
        snap[name] = _G[name]
    end
    -- Read-only context (not in the settable whitelist, not writable via
    -- setHudVar): the panel needs the SEAT's own HUD resolution to cap the
    -- centerX/centerY sliders correctly - this is a different screen than
    -- the one the settings panel itself is drawn on.
    snap.ResolutionX = ResolutionX
    snap.ResolutionY = ResolutionY
    local payload = json.encode({"HudSettings", snap})
    local ok, err = pcall(SRTEmitter.send, emitterChannel, payload)
    _dbg("[HudSettings] sent, ok="..tostring(ok)..
        " len="..tostring(#payload)..(ok and "" or (" err="..tostring(err))))
end

function receiverHandler(message)
    local ok, inputData = pcall(json.decode, message)
    if not ok or type(inputData) ~= "table" then return end
    local tag, data = inputData[1], inputData[2]
    if tag == "HUD" then
        receivedMsgHandler(data)
    end
end

function resetAP()
    AP.ResetAutopilots()
    AP.clearAll()
    -- Also stop the VTOL AP hop. It tracks its OWN target (_svhHopTarget) and disables ArchHUD's Autopilot each
    -- tick, so clearing ArchHUD's AP alone leaves the hop flying to the stale target - "reset dest" looked ignored
    -- and a fresh destination couldn't re-engage (SRTHopAP still true blocks the auto-engage). Wipe hop state here.
    if SRTHopAP then
        SRTHopAP = false; yawInput = 0; PlayerThrottle = 0
        -- Mid-climb in VTOL: capture & HOLD the current altitude now. Otherwise VTOL drops into its brake-the-
        -- climb-to-zero path, whose PID overshoots downward when braking a fast climb, so the ship dips well below
        -- where the reset happened. Capturing here returns to it gently (+/-SVH_HOLD_VMAX) instead of sinking.
        if SRTVertHold then
            _svhHoverUp = nil; _svhHoverDn = nil
            if stablized and (abvGndDet or -1) ~= -1 then _svhSet = abvGndDet; _svhRef = "agl"
            else _svhSet = coreAltitude or 0; _svhRef = "alt" end
        end
        if SRTDB then pcall(SRTDB.setStringValue, "srtHopAP", "false") end
    end
    _svhHopTarget = nil; _svhHopLanding = nil; _svhHopStopping = nil
    _sendDirty = true
end

function tacticalAP(message)
    local tId = tonumber(message.constructId)
    if not (tId and tId > 0) then return end

    local STATE_MSG = {[0]="broken", [-1]="wrong environment", [-2]="obstructed", [-3]="already in use"}

    -- Walk candidates in priority order (space first - longer range); pick first operational one.
    local radar, radarTag
    for _, pair in ipairs({{SRTSpaceRadar, "space radar"}, {SRTAtmoRadar, "atmo radar"}}) do
        local r, tag = pair[1], pair[2]
        if r ~= nil then
            local s = r.getOperationalState()
            if s == 1 then
                radar, radarTag = r, tag
                break
            else
                screenMessage = "AP: " .. tag .. " " .. (STATE_MSG[s] or ("state "..s))
                srtLog("TacticalAP: " .. tag .. " not operational: " .. (STATE_MSG[s] or tostring(s)), 1)
            end
        end
    end

    if not radar then
        if SRTSpaceRadar == nil and SRTAtmoRadar == nil then
            screenMessage = "AP: no radar on this ship"
        end
        srtLog("TacticalAP: no operational radar for id=" .. tId)
        return
    end

    local ok, wp = pcall(function() return radar.getConstructWorldPos(tId) end)
    local wpOk = ok and wp and ((wp[1] or 0)^2 + (wp[2] or 0)^2 + (wp[3] or 0)^2 > 0)
    if wpOk then
        local ok2, nm = pcall(function() return radar.getConstructName(tId) end)
        local tName = (ok2 and nm and nm ~= "") and nm or ("Target #" .. tId)
        wreckName = tName
        engageAP(vec3(wp))
        screenMessage = "AP -> " .. tName
        srtLog("TacticalAP: engaging " .. tName .. " [" .. radarTag .. "]")
    else
        screenMessage = "AP: contact not positioned"
        srtLog("TacticalAP: id=" .. tId .. " has no position")
    end
end

-- Applies whatever showHud/userScreen state corresponds to the CURRENT
-- _hudCycleState - shared by the HUDMode cycle handler and by ExtraOnStart
-- restoring a persisted state, so both stay in sync with the same logic.
local function _applyHudCycleState()
    if     _hudCycleState == 0 then showHud = true;  userScreen = nil  -- archhud
    elseif _hudCycleState == 1 then showHud = false                    -- SRTHUD
    else                             showHud = false; userScreen = nil  -- no HUD
    end
    -- Global mirror for _svhWrapControls (defined earlier, can't see this local upvalue): true whenever the
    -- native ArchHUD renderer must stay OFF (SRT HUD or no-HUD modes), so the "3"/widget hotkey can be blocked.
    _srtSuppressArchWidgets = (_hudCycleState ~= 0)
end

function receivedMsgHandler(message)
    if message.mwBlock ~= nil then
        local okRC, rcState = pcall(isRemote)
        srtLog("mwBlock recv="..tostring(message.mwBlock).." isRemote="..(okRC and tostring(rcState) or "err"), 0)
        flagPilotScreenMWBlock = message.mwBlock
        if message.mwBlock then _mwBlockExpiry = DUSystem.getArkTime() + 5.0 end
    end
    if message.APDest ~= nil then
        engageAP(message.APDest)
    elseif message.APCommand ~= nil then
        local cmd = message.APCommand
        if     cmd == "Toggle AP"  then AP.ToggleAutopilot(); _sendDirty = true
        elseif cmd == "APBL"       then APStartBrakeLanding(90,10)
        elseif cmd == "Manual"     then cmdToggleFreeze()
        elseif cmd == "VertHold"   then cmdToggleVertHold()
        elseif cmd == "CPLD"       then cmdToggleCoupled()
        elseif cmd == "Linear"     then cmdToggleLinear()
        elseif cmd == "HopAP"      then cmdToggleHopAP()
        elseif cmd == "Collision"  then CollisionSystem = not CollisionSystem
        elseif cmd == "Follow"     then cmdToggleFollowMode()
        elseif cmd == "OrbitalHop" then AP.ToggleAutopilot(); sTimer("OrbitHop",0.2)
        elseif cmd == "Grd. Mode"  then CONTROL.startControl("option8")
        elseif cmd == "Orbit Map"  then ToggleOrbitMap()
        elseif cmd == "Tact. Map"  then ToggleScopeMap()
        elseif cmd == "HUDMode"    then
            _hudCycleState = ((_hudCycleState or 0) + 1) % 3
            _applyHudCycleState()
            if SRTDB then SRTDB.setStringValue("hudCycleState", tostring(_hudCycleState)) end
            _pendingHudModeSend = true
        elseif cmd == "APReset"    then resetAP()
        elseif cmd == "huntWreck"  then wreckHunter(SRTSpaceRadar)
        elseif cmd == "TacticalAP" then
            tacticalAP(message)
        elseif cmd == "TacticalMarker" then
            local mid = tonumber(message.constructId)
            _tacticalMarkerId = (message.on and mid and mid > 0) and mid or nil
        elseif cmd == "stopWreck"  then stopWreck()
        elseif cmd == "getWrkSt"   then sendWreckStats()
        elseif cmd == "setWreckCap" then setWreckCap(message)

		elseif cmd == "treasureMap" then adjustTreasureMapCount(message.delta)
        elseif cmd == "TorqueToggle" then toggleTorqueCorrection(); _sendDirty = true
        elseif cmd == "TorqueCalib"  then startTorqueCalibration()
        elseif cmd == "CancelCalib"  then
            if _calib then
                _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil
                _sendDirty = true
                cPrint("Calibration cancelled.")
            end
        elseif cmd == "GetHudSettings" then
            _pendingHudSettingsRequest = true
            -- Force the free-look HUD override on the instant the panel-open request arrives,
            -- rather than waiting for the full GetHudSettings round-trip to re-enable it.
            _forceHudFreeLook = true
            _dbg("[FreeLookOverride] GetHudSettings received, forced on")
        elseif cmd == "SetHudVar"    then
            if setHudVar(message.varName, message.varValue) then
                -- Request a real HudSettings resend: the plain heartbeat never carries the
                -- HUD_SETTABLE_VARS snapshot, so the panel would otherwise show stale values.
                _pendingHudSettingsRequest = true
            end
        elseif cmd == "SetFreeLookOverride" then
            -- Transient, per-session only (never persisted): the panel resets it off on close,
            -- so a seat exit or panel bug can't strand the HUD visible during free look.
            _forceHudFreeLook = (message.varValue == true)
            _dbg("[FreeLookOverride] received, now="..tostring(_forceHudFreeLook))
        end
    end
end

function engageAP(target)
    local idx = nil
    local isWreckTarget = false

    if isDUPosString(target) then
        CONTROL.inputTextControl(target)
        idx = 1
    elseif type(target) == "number" then
        -- PB/screen may send a 1-based index directly into AtlasOrdered
        local i = math.floor(target)
        if AtlasOrdered and AtlasOrdered[i] then
            idx = i
        else
            srtLog("AP: Index out of range: " .. tostring(i), 1)
            return false
        end
    elseif type(target) == "table" and next(target) ~= nil then
        if type(target.name) == "string" then
            -- {name="DestName"} reference table from PB - look up by name
            for i, v in ipairs(AtlasOrdered or {}) do
                if v.name == target.name then idx = i; break end
            end
            if not idx then
                srtLog("AP: Target not found: " .. tostring(target.name), 1)
                return false
            end
        else
            -- vec3-like position table from wreck hunt
            local wName = wreckName or "Wreck"
            ATLAS.AddNewLocation(wName, target, true)
            idx = findOrderedIndexByName(wName)
            if not idx then
                srtLog("AP: Could not find location: " .. wName, 1)
                return false
            end
            isWreckTarget = true
        end
    elseif type(target) == "string" then
        for i, v in ipairs(AtlasOrdered or {}) do
            if v.name == target then idx = i; break end
        end
        if not idx then
            srtLog("AP: Target not found: " .. tostring(target), 1)
            return false
        end
    end

    AutopilotTargetIndex = idx
    ATLAS.UpdateAutopilotTarget()

    if not disable and not (Autopilot or VectorToTarget or spaceLaunch or IntoOrbit) then
        AP.ToggleAutopilot()
    end

    -- Set cruise speed via ArchHUD's own mechanism (AP.cmdThrottle is overridden
    -- every apTick and doesn't persist; AP.cmdCruise sets the navCom target speed).
    -- wreckSpeeds/wreckSpeed are in km/h - convert to m/s for cmdCruise.
    if flagWreckHunting then
        local targetMS = (isWreckTarget and (wreckSpeedApproach / 3.6)) or (wreckSpeed / 3.6)
        AP.cmdCruise(math.floor(targetMS))
        srtLog("AP: cruise set to " .. math.floor(targetMS) .. " m/s")
    end

    -- Delay the status update so ArchHUD has time to flip Autopilot=true
    -- before we read it in sendUpdate(). Without this delay the screen
    -- shows "Autopilot offline" for 2 seconds after engagement.
    sTimer("SendUpd", 0.23)
    return true
end


--[[==================================================
--  MOON LANDING (disabled - uncomment block to re-enable)
--  ArchHUD's AP never initiates BrakeLanding for no-atmosphere bodies
--  (moons) - it loops at orbital speed until the ship crashes.
--  This state machine intercepts that loop and safely descends.
--
--  Flow:
--    ML_IDLE  - poll until Autopilot active for a no-atmo surface target
--    ML_ACTV  - override AutopilotTargetOrbit; detect near-moon loop
--    ML_WP1   - fly to safe equatorial waypoint (far-side only)
--    ML_HOVR  - fly to hover waypoint above target (Space target)
--    ML_FNLD  - final descent at capped speed; trigger BrakeLanding
--------------------------------------------------
local ML_IDLE = "IDLE"
local ML_ACTV = "ACTV"
local ML_WP1  = "WP1"
local ML_HOVR = "HOVR"
local ML_FNLD = "FNLD"

local mlState    = ML_IDLE
local mlTarget   = nil   -- {position=vec3, name=string}
local mlPlanet   = nil   -- autopilotTargetPlanet snapshot
local mlNearSide = nil   -- bool: target on near hemisphere at detection time
local mlIntDir   = nil   -- vec3: equatorial approach unit-vector (far-side only)
local mlSinAlpha = nil   -- number: sin of shipÃ¢â‚¬â€œmoonÃ¢â‚¬â€œtarget angle at detection
local mlWP1pos   = nil   -- vec3: intermediate waypoint (far-side)
local mlWP2pos   = nil   -- vec3: hover waypoint (all cases)
local mlPeakAlt  = 0    -- peak AGL seen in ML_ACTV; confirms ship lifted off surface
local mlFPos     = nil  -- final descent target; saved so ML_FNLD can re-engage if AP stops early

local function mlReset()
    mlState = ML_IDLE; mlTarget = nil; mlPlanet = nil
    mlNearSide = nil; mlIntDir = nil; mlSinAlpha = nil
    mlWP1pos = nil; mlWP2pos = nil; mlPeakAlt = 0; mlFPos = nil
    sStopTimer("moonLand")
end

local function mlIsMoon()
    return CustomTarget ~= nil
        and autopilotTargetPlanet ~= nil
        and not autopilotTargetPlanet.hasAtmosphere
        and (autopilotTargetPlanet.radius or 0) > 0
        and CustomTarget.planetname ~= "Space"
end

-- Offset a target position radially outward to compensate for gravitational deflection
-- during the approach.  Uses 0.5*g*tÃ‚Â² where t Ã¢â€°Ë† 2*dist/speed (round-trip estimate).
-- Capped at moonLandHoverHeight to avoid absurd offsets on slow / close approaches.
local function mlGravCorr(targetPos)
    if not mlPlanet or not mlPlanet.GM then return targetPos end
    local mc     = mlPlanet.center
    local r      = (worldPos - mc):len()
    if r < 1 then return targetPos end
    local gMag   = mlPlanet.GM / (r * r)
    local outDir = (worldPos - mc) / r
    local dist   = (targetPos - worldPos):len()
    local speed  = math.max(velMag, 30)
    local tFly   = 2 * dist / speed
    local corr   = math.min(0.5 * gMag * tFly * tFly, moonLandHoverHeight)
    return targetPos + outDir * corr
end

local function mlGoto(pos, label)
    local saved = wreckName; wreckName = label
    engageAP(vec3(mlGravCorr(pos))); wreckName = saved
end

function moonLandTick()
    if flagWreckHunting then
        if mlState ~= ML_IDLE then
            srtLog("ML: aborted (wreck hunt active)", 1); mlReset()
        end
        return
    end

    -- Emergency: dangerously close to surface while active.
    -- Excluded in ML_FNLD (descent is intentional there).
    -- mlPeakAlt guard prevents false trigger during initial surface takeoff.
    if mlState ~= ML_IDLE and mlState ~= ML_FNLD and mlPlanet then
        local altAGL = (worldPos - mlPlanet.center):len() - mlPlanet.radius
        if mlPeakAlt > 2000 and altAGL > 0 and altAGL < 2000 then
            srtLog("ML: emergency BrakeLand at " .. math.floor(altAGL) .. "m AGL", 2)
            APStartBrakeLanding()
            screenMessage = "[Moon Land] Emergency brake landing!"
            mlReset(); return
        end
    end

    local nextT = 2

    if mlState == ML_IDLE then
        if Autopilot and mlIsMoon() then
            local mc     = autopilotTargetPlanet.center
            local R      = autopilotTargetPlanet.radius
            local tDir   = (CustomTarget.position - mc):normalize()
            local sDir   = (worldPos - mc):normalize()
            local cosA   = tDir:dot(sDir)
            local spd    = AutopilotSpaceDistance or 5000
            local altAGL = (worldPos - mc):len() - R

            mlTarget   = { position = CustomTarget.position, name = CustomTarget.name or "?" }
            mlPlanet   = autopilotTargetPlanet
            mlNearSide = (cosA > 0)
            mlWP2pos   = mc + tDir * (R + moonLandHoverHeight + spd)

            if not mlNearSide then
                local sinA  = math.sqrt(math.max(1e-6, 1 - cosA * cosA))
                local tProj = tDir - cosA * sDir
                local tLen  = tProj:len()
                if tLen < 1e-6 then
                    -- Target is directly opposite - pick arbitrary equatorial perp
                    local up = vec3(0, 0, 1)
                    if math.abs(sDir:dot(up)) > 0.9 then up = vec3(1, 0, 0) end
                    tProj = sDir:cross(up); tLen = tProj:len()
                end
                mlIntDir   = tProj / tLen
                mlSinAlpha = sinA
                mlWP1pos   = mc + mlIntDir * ((R + moonLandHoverHeight) / sinA + spd)
            end

            srtLog("ML: " .. (mlPlanet.name or "?") .. " - "
                   .. (mlNearSide and "near" or "far") .. " side"
                   .. " altAGL=" .. math.floor(altAGL), 0)

            -- If the ship is already airborne near the moon (surface hop from
            -- low altitude, or stopped mid-air), seed mlPeakAlt so that ML_ACTV's
            -- detection threshold is satisfied immediately on the first tick -
            -- rather than waiting for the ship to climb to hoverThresh from scratch.
            if altAGL > 500 then mlPeakAlt = altAGL end

            mlState = ML_ACTV
            screenMessage = "[Moon Land] Intercepted"
            nextT = 1
        else
            sTimer("moonLand", 3); return
        end

    elseif mlState == ML_ACTV then
        -- Abort if the user changed the AP target to a different body.
        -- Compare by name, not reference, because UpdateAutopilotTarget() may
        -- recreate the planet table on every aptoggle re-engagement.
        if not autopilotTargetPlanet or not mlPlanet
           or autopilotTargetPlanet.name ~= mlPlanet.name
           or not CustomTarget or CustomTarget.planetname == "Space" then
            srtLog("ML: target changed, aborting", 1); mlReset(); return
        end

        -- ExtraOnFlush also does this every game tick; belt-and-suspenders here.
        AutopilotTargetOrbit = moonLandHoverHeight

        if Autopilot and mlPlanet then
            local R      = mlPlanet.radius
            local altAGL = (worldPos - mlPlanet.center):len() - R

            if altAGL > mlPeakAlt then mlPeakAlt = altAGL end

            -- 500 m threshold: just enough to confirm the ship has left the surface.
            -- The old 60%-of-hoverHeight threshold was unreachable when
            -- UpdateAutopilotTarget() kept resetting AutopilotTargetOrbit to ~2500 m.
            if altAGL > 0 and altAGL < moonLandHoverHeight * 2
               and velMag < 250 and mlPeakAlt > 500 then
                srtLog("ML: near moon " .. math.floor(altAGL) .. "m, "
                       .. math.floor(velMag) .. "m/s", 0)

                if mlNearSide then
                    srtLog("ML: near-side - hover approach", 0)
                    screenMessage = "[Moon Land] Hover approach"
                    mlState = ML_HOVR
                    mlGoto(mlWP2pos, "_mlHovr")
                    nextT = 1
                else
                    -- Only commit to WP1 when ship is on the intDir side
                    local sDir = (worldPos - mlPlanet.center):normalize()
                    if mlIntDir and mlIntDir:dot(sDir) > 0 then
                        srtLog("ML: far-side - intermediate waypoint", 0)
                        screenMessage = "[Moon Land] Intermediate waypoint"
                        mlState = ML_WP1
                        mlGoto(mlWP1pos, "_mlWP1")
                        nextT = 1
                    else
                        screenMessage = "[Moon Land] Waiting for orbit..."
                        nextT = 0.3
                    end
                end
            else
                local d = AutopilotTargetCoords
                    and (vec3(AutopilotTargetCoords) - worldPos):len() or 999999
                nextT = (d < 200000) and 2 or 5
            end
        else
            nextT = 1
        end

    elseif mlState == ML_WP1 then
        if not Autopilot and not IntoOrbit then
            srtLog("ML: WP1 reached - hover approach", 0)
            screenMessage = "[Moon Land] Hover approach"
            mlState = ML_HOVR
            mlGoto(mlWP2pos, "_mlHovr")
            nextT = 1
        else
            nextT = 1
        end

    elseif mlState == ML_HOVR then
        if not Autopilot and not IntoOrbit then
            local mc   = mlPlanet.center
            local R    = mlPlanet.radius
            local tDir = (mlTarget.position - mc):normalize()
            local spd  = AutopilotSpaceDistance or 5000
            local fPos = mc + tDir * (R + moonLandBrakeAlt + spd)
            srtLog("ML: hover reached - final descent at "
                   .. moonLandApproachSpeedKmh .. " km/h", 0)
            screenMessage = "[Moon Land] Final descent"
            mlState = ML_FNLD
            mlFPos = fPos
            mlGoto(fPos, "_mlFnld")
            -- dontSwitch=true: update cruise speed target without calling
            -- cancelCurrentControlMasterMode(), which would kill the AP's
            -- thrust axis control and leave the ship in an unsteered cruise.
            AP.cmdCruise(moonLandApproachSpeedKmh / 3.6, true)
            nextT = 0.5
        else
            nextT = 1
        end

    elseif mlState == ML_FNLD then
        -- Trigger BrakeLanding by altitude rather than by AP state.
        -- ArchHUD's BeginReentry loop (no atmosphere -> aptoggle) can keep
        -- re-engaging AP so "not Autopilot" never stays true long enough.
        local altAGL = mlPlanet and ((worldPos - mlPlanet.center):len() - mlPlanet.radius) or 999999
        if altAGL <= moonLandBrakeAlt * 3 then
            srtLog("ML: BrakeLand at " .. math.floor(altAGL) .. "m AGL", 0)
            screenMessage = "[Moon Land] Brake landing!"
            APStartBrakeLanding()
            mlReset(); return
        elseif not Autopilot and not IntoOrbit then
            -- AP stopped while still too high - re-engage descent waypoint
            srtLog("ML: FNLD AP stopped at " .. math.floor(altAGL) .. "m - re-engaging", 1)
            if mlFPos then mlGoto(mlFPos, "_mlFnld") end
        end
        nextT = 0.5
    end

    sTimer("moonLand", nextT)
end
--]]  -- end of disabled moon landing block


--------------------------------------------------
--  ArchHUD HOOKS
--  All Extra* functions run at runtime - all globals available.
--  All four must be defined to prevent nil call errors.
--------------------------------------------------
function setWreckCap(message)
    local stage = message.stage
    local val   = tonumber(message.value)
    if not (val and val > 0) then return end
    if stage == "approach" then
        wreckSpeedApproach = val
        srtLog("wreckSpeedApproach overridden to " .. val .. " km/h")
    else
        wreckSpeed = val
        srtLog("wreckSpeed overridden to " .. val .. " km/h")
    end
    if SRTDB then
        SRTDB.setStringValue("wreckSpeedApproach", tostring(wreckSpeedApproach))
        SRTDB.setStringValue("wreckSpeed",         tostring(wreckSpeed))
    end
    if flagWreckHunting then
        sStopTimer("waitAP")
        sTimer("waitAP", 0.1)
    end
    _sendDirty = true
end

function adjustTreasureMapCount(delta)
    local db = SRTDB
    if not db then return end
    local stats = {XS=0, S=0, M=0, L=0, XL=0, total=0, treasureMaps=0}
    if db.hasKey("wreckStats") then
        local ok, decoded = pcall(json.decode, db.getStringValue("wreckStats"))
        if ok and type(decoded) == "table" then stats = decoded end
    end
    local total = stats.total or 0
    local current = stats.treasureMaps or 0
    local newVal = math.max(0, math.min(total, current + delta))
    stats.treasureMaps = newVal
    db.setStringValue("wreckStats", json.encode(stats))
    srtLog("treasureMaps updated: " .. newVal .. " / " .. total)
    sendWreckStats()
end

function sendWreckStats()
    local db = SRTDB
    if not db then
        srtLog("sendWreckStats: no DB found", 2)
        return
    end
    local stats = {XS=0, S=0, M=0, L=0, XL=0, total=0}
    pendingWreckLog = {}
    if db.hasKey("wreckStats") then
        local ok, decoded = pcall(json.decode, db.getStringValue("wreckStats"))
        if ok and type(decoded) == "table" then
            stats = decoded
        else
            srtLog("ERROR decoding wreckStats", 2)
        end
    else
        srtLog("No wreckStats on DB", 1)
    end
    if db.hasKey("wreckLog") then
        local ok, decoded = pcall(json.decode, db.getStringValue("wreckLog"))
        if ok and type(decoded) == "table" then
            pendingWreckLog = decoded
        end
    else
        srtLog("No wreckLog on DB", 1)
    end
    srtLog("Sending wreckStats to PB")
    _emitterQueue = _emitterQueue or {}
    if #_emitterQueue < 40 then
        _emitterQueue[#_emitterQueue+1] = json.encode({"wrkSt", {stats=stats}})
    end
    if pendingWreckLog and #pendingWreckLog > 0 then
        -- Log chunks sent on next tick to respect 1-message-per-run limit
        pendingWreckLogIndex = 1
        sStopTimer("SendUpd")
        sTimer("sendWrkLog", 0.1)
    else
        -- Empty/absent wreck log: clear it so the ExtraOnUpdate heartbeat gate
        -- (pendingWreckLog == nil) reopens instead of staying stuck forever.
        pendingWreckLog = nil
    end
end

-- Set non-zero during calibration measurement runs to auto-command yaw.
-- Declared here (before ExtraOnStart) so the AP.onFlush closure can capture it.
local _calibForceYaw    = 0
local _calibSavePending = nil   -- {yr, yp, corrEnabled} set by finalizeCalib(); timer armed from ExtraOnUpdate
local _calibTimerArmed  = false -- prevents re-arming every onUpdate frame
-- _corrEnabled itself now declared earlier (before sendUpdate()) - see
-- comment there. Redeclaring it here with `local` would shadow that one,
-- splitting every reference below this point onto a second, disconnected
-- variable that sendUpdate() could never see.
local _savedYRF    = yawRollFactor
local _savedYPF    = yawPitchFactor
local _noCalibHintExpiry = nil  -- set on boot when no calib data; hint shown for 10s

function userBase.ExtraOnStart()
    DUSystem.print(SRT_USERCLASS_VERSION)
    -- ArchHUD's notPvPZone defaults to false ("assume PvP") at boot and is corrected only several
    -- frames later by its own timer - after LoadVariables() has already picked HUD colors, so the
    -- HUD briefly shows PvP colors in a safe zone. Correct it synchronously here to close that gap.
    local okPvP, isPvP = pcall(DUConstruct.isInPvPZone)
    if okPvP then notPvPZone = not isPvP end

    -- Stock ArchHUD's LoadVariables() reads centerX/centerY/circleRad from dbHud_1 before any
    -- rounding, so a stale fractional value there crashes hudclass DrawRollLines - sanitize once here.


    for _, hv in ipairs({"centerX", "centerY", "circleRad"}) do
        local v = _G[hv]
        if type(v) == "number" and v ~= math.floor(v) then
            v = math.floor(v + 0.5)
            _G[hv] = v
            if dbHud_1 then pcall(dbHud_1.setStringValue, hv, json.encode(v)) end
        end
    end

    flagPilotPresent = true  -- seat script running -> a real pilot (or RC/RPU) is at controls
    -- Tactical panel's AR marker is per-session, not persisted: a fresh
    -- seat entry should never inherit a marker toggled on by a previous
    -- occupant (or a previous sit in the same seat).
    _tacticalMarkerId = nil
    -- Migrate old DB keys from previous naming convention (one-time, harmless if absent)
    if SRTDB then
        if not SRTDB.hasKey("wreckSpeedApproach") and SRTDB.hasKey("wreckSpeedApproachOverride") then
            SRTDB.setStringValue("wreckSpeedApproach", SRTDB.getStringValue("wreckSpeedApproachOverride"))
        end
        if not SRTDB.hasKey("wreckSpeed") and SRTDB.hasKey("wreckSpeedTransitOverride") then
            SRTDB.setStringValue("wreckSpeed", SRTDB.getStringValue("wreckSpeedTransitOverride"))
        end
    end

    zDist              = dbLoadOrSave("zDist",              zDist,              DB_DEFAULT.zDist)
    wreckPrefix        = dbLoadOrSave("wreckPrefix",        wreckPrefix,        DB_DEFAULT.wreckPrefix)
    wreckSpeedApproach = dbLoadOrSave("wreckSpeedApproach", wreckSpeedApproach, DB_DEFAULT.wreckSpeedApproach)
    wreckSpeed         = dbLoadOrSave("wreckSpeed",         wreckSpeed,         DB_DEFAULT.wreckSpeed)
    yawRollFactor  = dbLoadOrSave("yawRollFactor",  yawRollFactor,  DB_DEFAULT.yawRollFactor)
    yawPitchFactor = dbLoadOrSave("yawPitchFactor", yawPitchFactor, DB_DEFAULT.yawPitchFactor)
    if SRTDB and SRTDB.hasKey("corrEnabled") then
        _corrEnabled = (SRTDB.getStringValue("corrEnabled") == "true")
    else
        _corrEnabled = false
    end
    if SRTDB and SRTDB.hasKey("hudCycleState") then
        _hudCycleState = tonumber(SRTDB.getStringValue("hudCycleState")) or 0
    end
    -- restore VTOL / Vertical Hold across reboots (persisted in cmdToggleVertHold) - only if the ship
    -- actually has vertical thrust; otherwise leave it off with an info line.
    if SRTDB and SRTDB.hasKey("srtVertHold") and SRTDB.getStringValue("srtVertHold") == "true" then
        SRTVertHold = true
        _svhRef=nil; _svhPrevT=nil; _svhMyThr=nil; _svhMyLeft=nil
        _dbg("[SRT-A] Vertical Hold restored ON (from databank)")
        _svhCheckEngines(); _svhThrustInfo()   -- inform (don't refuse) if an axis lacks thrust here
    end
    if SRTDB and SRTDB.hasKey("srtCoupled") and SRTDB.getStringValue("srtCoupled") == "true" then
        SRTCoupled = true
        _dbg("[SRT-A] Coupled (coast-brake) restored ON (from databank)")
    end
    if SRTDB and SRTDB.hasKey("srtLinear") and SRTDB.getStringValue("srtLinear") == "true" then
        SRTLinear = true
        _dbg("[SRT-A] LINEAR mode restored ON (from databank)")
    end
    if SRTDB and SRTDB.hasKey("srtHopAP") and SRTDB.getStringValue("srtHopAP") == "true" then
        SRTHopAP = true
        _dbg("[SRT-A] VTOL AP HOP restored ON (from databank)")
    end
    -- (AutoTakeoffAltitude - which the hop lifts to - already persists via the HUD-var databank when the
    --  alt-hold slider is dragged, and is restored with the other HUD settings, so no extra handling here.)
    _svhWrapControls()   -- enable Alt+W/Alt+S longitudinal strafe + Linear remap
    _applyHudCycleState()
    -- hudMode is only sent on change now, so send once at boot or the PB shows the default "ARCH"
    -- label until the user clicks the HUD button, even when SRT/NONE was the restored mode.
    _pendingHudModeSend = true
    _savedYRF = yawRollFactor
    _savedYPF = yawPitchFactor
    if not _corrEnabled then
        yawRollFactor  = 0.0
        yawPitchFactor = 0.0
    end
    if _savedYRF == 0.0 and _savedYPF == 0.0 then
        _noCalibHintExpiry = DUSystem.getArkTime() + 10
    end

    -- Yaw torque coupling compensation - input-based (no velocity feedback loop).
    -- Uses only the player's commanded yaw (keyboard + gamepad) so the correction
    -- never compounds with auto-roll or gyroscopic effects between ticks.
    -- rollInput and pitchInput are globals; we add correction before AP reads them
    -- and restore afterward so key-up handlers see the unmodified value.
    local _origAPFlush = AP.onFlush
    AP.onFlush = function()
        -- Fast-path: no correction active and no calibration running -> zero overhead.
        if yawRollFactor == 0 and yawPitchFactor == 0 and _calibForceYaw == 0 then
            return _origAPFlush()
        end
        -- During calibration runs _calibForceYaw is set; override yawInput so
        -- the ship yaws automatically at a fixed commanded rate regardless of
        -- what the player is or isn't pressing.
        local _priorYaw
        if _calibForceYaw ~= 0 then
            _priorYaw = yawInput
            yawInput  = _calibForceYaw
        end
        local yci = DUSystem.getAxisValue(2)
        if yci == 0 then yci = DUSystem.getControlDeviceLeftRightInput() end
        local yawCmd = math.max(-1, math.min(1, (yawInput or 0) - yci))
        local rCorr = -(yawRollFactor  or 0) * yawCmd
        local pCorr = -(yawPitchFactor or 0) * yawCmd
        rollInput  = rollInput  + rCorr
        pitchInput = pitchInput + pCorr
        _origAPFlush()
        rollInput  = rollInput  - rCorr
        pitchInput = pitchInput - pCorr
        if _priorYaw ~= nil then yawInput = _priorYaw end
    end

    -- Chat command hook: /torquecalibration  /torquecorrection
    local _origInputText = CONTROL.inputTextControl
    CONTROL.inputTextControl = function(text)
        local lc = text:lower()
        if     lc:match("^/torquecalib") then startTorqueCalibration()
        elseif lc:match("^/torquecorr")  then toggleTorqueCorrection()
        else   _origInputText(text)
        end
    end

    -- Bug fix: shieldclass.lua constructor auto-activates shields on every seat entry.
    -- If the pilot manually turned shields off before leaving, restore that state.
    -- _shieldWasActive is nil on first entry (no saved state) -> constructor allowed to run.
    if _capturedShieldEl and _shieldWasActive == false and _capturedShieldEl.isActive() then
        _capturedShieldEl.toggle()
    end
    _shieldWasActive = nil

    -- Bug fix: baseclass.lua onUpdate fires CONTROL.landingGear() every tick when
    -- ECU+atmo+abvGndDet==-1, oscillating GearExtended each tick (missing "and GearExtended"
    -- guard). Suppress the call when gear is already retracted so it fires at most once.
    if CONTROL and CONTROL.landingGear then
        local _origLandingGear = CONTROL.landingGear
        CONTROL.landingGear = function(eLL, ...)
            -- A user G-press (eLL==nil) while a brake landing is already in progress CANCELS it. The native path
            -- can't: once BrakeLanding engages in hover range it sets GearExtended=false on every press
            -- (controlclass:29), so further presses re-enter the same true-branch and only toggle apBrk (strong/weak
            -- brakes) - never the else-branch that clears BrakeLanding. So it sticks (and never auto-completes on
            -- airless bodies, leaving two stuck "Brake Landing" / "Brake Engaged" lines). Give G an explicit escape
            -- and re-arm VTOL if it was on when the landing began. eLL-passing internal callers are unaffected; the
            -- only eLL==nil callers are the user's own gear/up action presses, so no automated tick can trip this.
            if eLL == nil and BrakeLanding then
                BrakeLanding = false; apBrk = false
                if type(BrakeIsOn) == "string" then BrakeIsOn = false end   -- clear the stuck "BL Strong/Complete" line
                allowedHorizontalDrift = nil   -- back to ArchHUD's own default drift gate
                if _svhRestoreVTOL then
                    _svhRestoreVTOL = false
                    if not SRTVertHold then pcall(cmdToggleVertHold) end   -- reset VTOL back on (owns C/Space again)
                end
                pcall(function() Nav.control.retractLandingGears() end); GearExtended = false   -- gear up on cancel
                _dbg("[SVH] G -> brake landing cancelled")
                return
            end
            if eLL == nil and not GearExtended
               and ECU and not ECUHud
               and type(atmosDensity) == "number" and atmosDensity > 0
               and abvGndDet == -1 then
                return
            end
            return _origLandingGear(eLL, ...)
        end
    end
    -- Let the flight-ctrl "Toggle AP" button and Alt+4 (controlclass option4) STOP a VTOL AP hop. Both route
    -- through AP.ToggleAutopilot, but the hop runs on its OWN flag (SRTHopAP) and clears ArchHUD's Autopilot every
    -- tick, so a plain toggle just flickers Autopilot (and the ExtraOnFlush auto-engage re-fires) instead of ending
    -- the flight - that's why neither control stopped it. When a hop is active, intercept: end the hop (captures &
    -- holds the current altitude), zero any stray throttle, and drop Autopilot/VectorToTarget so the auto-engage
    -- can't immediately re-fire. The destination stays set, so pressing Toggle AP again re-engages it (true toggle).
    if AP and AP.ToggleAutopilot then
        local _origToggleAP = AP.ToggleAutopilot
        AP.ToggleAutopilot = function(...)
            if SRTHopAP then
                cmdToggleHopAP()                             -- SRTHopAP=false; capture & hold current altitude
                Autopilot = false; VectorToTarget = false    -- so the flush auto-engage won't re-fire next tick
                PlayerThrottle = 0
                pcall(function() Nav.axisCommandManager:setThrottleCommand(axisCommandId.longitudinal, 0) end)
                _sendDirty = true
                _dbg("[SRT-A] VTOL AP HOP stopped (Toggle AP / Alt+4)")
                return
            end
            return _origToggleAP(...)
        end
    end
    -- Wrap SaveDataBank so speedChangeLarge is never written as 0 to the databank.
    -- baseclass.lua calls SaveDataBank() BEFORE ExtraOnStop(), so without this wrap
    -- the mwBlock-zeroed value would be flushed to DB on seat exit.
    -- We temporarily restore the real value, let ArchHUD save, then put 0 back so
    -- the mwBlock suppression remains active for the remainder of the seat session.
    local _origSaveDataBank = SaveDataBank
    SaveDataBank = function(...)
        if _origSpeedChangeLarge ~= nil then
            local _sSCL = speedChangeLarge
            speedChangeLarge = _origSpeedChangeLarge
            local r = _origSaveDataBank(...)
            speedChangeLarge = _sSCL
            return r
        end
        return _origSaveDataBank(...)
    end


    _sendDirty = true  -- send an initial heartbeat as soon as ExtraOnUpdate starts ticking
    -- sTimer("moonLand", 3)  -- moon landing disabled
end

function userBase.ExtraOnStop()
    flagPilotPresent = false
    if _origSpeedChangeLarge ~= nil then
        speedChangeLarge = _origSpeedChangeLarge
        _origSpeedChangeLarge = nil
    end
    flagPilotScreenMWBlock = false
    _mwBlockExpiry = nil
    -- Save shield active state so ExtraOnStart can restore it after ShieldClass
    -- constructor auto-toggles it on (shieldclass.lua bug: toggles ON if off).
    if _capturedShieldEl then
        _shieldWasActive = _capturedShieldEl.isActive()
    end
    -- On seat exit, 0-Temp is cleared by ArchHUD; notify the PB. Queued
    -- like everything else now, but this is the last ExtraOnUpdate tick
    -- before the script tears down, so send it directly here (one-shot,
    -- no more ticks left to drain a queue on).
    if SRTEmitter then
        pcall(SRTEmitter.send, emitterChannel, json.encode({"HUD", {fPP=false, has0Temp=false}}))
    end
end






-- Needed early by _buildFuelWheel() below (also redefined further down,
-- ahead of the navball code, which is harmless - both are identical).
local function rnd(x) return math.floor(x + 0.5) end
local function _lerp3(f, r1,g1,b1, r2,g2,b2)
    f = math.max(0, math.min(1, f))
    return string.format("rgb(%d,%d,%d)", rnd(r1+(r2-r1)*f), rnd(g1+(g2-g1)*f), rnd(b1+(b2-b1)*f))
end
local function crx(v) return (ResolutionX and ResolutionX ~= 1920) and (ResolutionX * v / 1920) or v end
local function cry(v) return (ResolutionY and ResolutionY ~= 1080) and (ResolutionY * v / 1080) or v end

--[[ SUPERSEDED - old horizontal fuel-bar list, kept for reference only.
     Replaced by _buildFuelWheel() below (pizza-slice/sector fuel gauges).
local function _buildFuelElements()
    local x = fuelX or 30
    local y = (fuelY or 700) + 5
    local parts = {}

    local function drawEntry(label, idx, pct, timeLeft, strokeColor)
        pct = math.max(0, math.min(100, pct))
        local cm      = math.floor(pct * 2.55)
        local fillClr = string.format("rgb(%d,%d,0)", 255 - cm, cm)
        local backClr = string.format("rgb(%d,%d,50)",
            math.max(50, math.min(100, math.floor((255 - cm) / 2.55))),
            math.max(0,  math.min(50,  math.floor(cm / 2.55))))
        local timeStr = ""
        if timeLeft and timeLeft > 0 and timeLeft < 31536000 then
            if     timeLeft >= 3600 then timeStr = string.format("%.1fh", timeLeft / 3600)
            elseif timeLeft >= 60   then timeStr = string.format("%dm",   math.floor(timeLeft / 60))
            else                         timeStr = string.format("%ds",   math.floor(timeLeft))
            end
        end
        local barW = math.max(1, math.floor(pct * 1.7 + 0.5) - 2)
        local pctInt = math.floor(pct + 0.5)
        -- note: no % in text - use pct directly to avoid gsub replacement issues
        local pctStr = tostring(pctInt) .. string.char(37)
        local txt = label .. " " .. idx .. " " .. pctStr ..
            (timeStr ~= "" and ("  " .. timeStr) or "")
        y = y - 22
        parts[#parts + 1] = string.format(
            '<rect fill="%s" stroke="%s" stroke-width="1" x="%d" y="%d" width="170" height="20"/>'..
            '<rect fill="%s" x="%d" y="%d" width="%d" height="18"/>'..
            '<text text-anchor="start" fill="white" stroke="black" stroke-width="8"'..
            ' paint-order="stroke" x="%d" y="%d" style="font-family:Play;font-size:14px">%s</text>',
            backClr, strokeColor, x, y,
            fillClr, x + 1, y + 1, barW,
            x + 5, y + 14, txt)
    end

    local function drawType(tankTable, label, strokeColor, slotType)
        if not tankTable then return end
        for i = 1, #tankTable do
            local t       = tankTable[i]
            local id      = t[1]
            local maxFuel = t[3]
            local emptyM  = t[4]
            local slotIdx = t[7]
            local pct, timeLeft

            if slotIdx and slotIdx > 0 then
                local ok, raw = pcall(function()
                    return Nav.control[slotType .. "_" .. slotIdx].getWidgetData()
                end)
                if ok and raw then
                    local ok2, data = pcall(json.decode, raw)
                    if ok2 and data then
                        pct      = tonumber(data.percentage)
                        timeLeft = tonumber(data.timeLeft)
                    end
                end
            end

            -- Fallback: use ArchHUD's pre-computed fuel mass (t[5] = tankLastMass, kg)
            if pct == nil and maxFuel and maxFuel > 0 then
                pct = (t[5] or 0) * 100 / maxFuel
            end

            if pct then drawEntry(label, i, pct, timeLeft, strokeColor) end
        end
    end

    drawType(atmoTanks,   "ATMO",   "rgb(0,188,255)", "atmofueltank")
    drawType(spaceTanks,  "SPACE",  "rgb(239,255,0)",  "spacefueltank")
    drawType(rocketTanks, "ROCKET", "rgb(196,0,255)", "rocketfueltank")

    return table.concat(parts)
end
]]--

-- Fuel wheel: each tank is a pizza-slice/sector, grouped contiguously by
-- category (atmo/space/rocket) around one shared circle. Slice angle =
-- 360/(total tank count across all categories) - e.g. 3 atmo tanks and
-- nothing else means each gets a full 1/3 of the circle. Slice RADIUS is
-- proportional to that tank's volume (capacity), independent of current
-- fill - bigger tanks are visibly bigger wedges, producing a jagged/gear-
-- like outer silhouette when tank sizes differ. Slice COLOR is a gradient
-- from red (empty) to the category's own color (full).
local function _fetchTankPct(t)
    local maxFuel = t[3]
    if maxFuel and maxFuel > 0 then
        return (t[5] or 0) * 100 / maxFuel
    end
    return 0
end

-- Fuel wheel v2: one circle PER CATEGORY (not one shared circle), radius
-- log-scaled and normalized so each category's own largest tank always
-- renders at the same fixed size, split into multiple circles if a
-- category has more than 10 tanks. Sets _fuelWheelHalfSpan as a side
-- channel so _buildBottomStatusBar (called after this, same tick) can
-- widen itself to frame however many circles ended up on screen.
-- Static category colors, built once - these table objects are reused as-is
-- every tick (not reallocated), since they never change at runtime.
local FUEL_COL_ATMO   = {140, 210, 255}  -- light blue
local FUEL_COL_SPACE  = {255, 165, 40}   -- yellow, pushed more orange
local FUEL_COL_ROCKET = {180, 100, 220} -- purple

local function _addFuelCategory(circles, tanks, color, label, maxSectors)
    if not tanks or #tanks == 0 then return end
    local catEntries, maxVol = {}, 0
    for i = 1, #tanks do
        local t = tanks[i]
        local vol = t[3] or 0
        if vol > 0 then
            catEntries[#catEntries+1] = {vol = vol, pct = _fetchTankPct(t)}
            if vol > maxVol then maxVol = vol end
        end
    end
    local n = #catEntries
    if n == 0 then return end
    local numCircles = math.ceil(n / maxSectors)
    local base = math.floor(n / numCircles)
    local rem  = n % numCircles
    local idx = 1
    for c = 1, numCircles do
        local count = base + ((c <= rem) and 1 or 0)
        local circleEntries = {}
        for k = 1, count do
            circleEntries[#circleEntries+1] = catEntries[idx]
            idx = idx + 1
        end
        circles[#circles+1] = {entries = circleEntries, color = color, maxVol = maxVol, label = label}
    end
end

-- Wedge path, subdivided into <=45deg arc segments: a single ~180deg SVG arc is a degenerate case
-- (near-antipodal endpoints render as a flat line), which was clipping the 2-tanks-per-circle case.
local function _wedgeD(cx2, cy2, r, a0, a1)
    local span = a1 - a0
    local segs = math.max(1, math.ceil(span / 45))
    local step = span / segs
    local d = {string.format("M %d %d L %d %d", rnd(cx2), rnd(cy2),
        rnd(cx2 + r*math.cos(math.rad(a0))), rnd(cy2 + r*math.sin(math.rad(a0))))}
    for s = 1, segs do
        local aEnd = a0 + step*s
        d[#d+1] = string.format("A %d %d 0 0 1 %d %d", rnd(r), rnd(r),
            rnd(cx2 + r*math.cos(math.rad(aEnd))), rnd(cy2 + r*math.sin(math.rad(aEnd))))
    end
    d[#d+1] = "Z"
    return table.concat(d, " ")
end

local FUEL_EMPTY_COL = "rgb(45,48,52)"

-- Draws one category circle's tank wedges at (cx,cy) into parts - shared
-- by both the horizontal (side-by-side) and vertical (stacked) fuel-
-- wheel layouts below, so the wedge math only lives in one place.
local function _fuelWheelDrawCircle(parts, circle, cx, cy, MINR, CATEGORY_MAXR)
    local n = #circle.entries
    local angPerSlice = 360 / n
    local curAngle = -90  -- start at 12 o'clock, sweep clockwise
    local logMax = math.log(circle.maxVol)
    for _, e in ipairs(circle.entries) do
        local r = (logMax > 0) and (MINR + (math.log(e.vol) / logMax) * (CATEGORY_MAXR - MINR)) or CATEGORY_MAXR
        local pctFrac = math.max(0, math.min(1, e.pct/100))
        local innerR = r * pctFrac
        local catCol = string.format("rgb(%d,%d,%d)", circle.color[1], circle.color[2], circle.color[3])
        local a0, a1 = curAngle, curAngle + angPerSlice
        -- Gas-gauge effect: full-radius wedge in the empty color first,
        -- then the actual fill level (radius scaled by pct) drawn on
        -- top in the category color - leaves the outer ring (innerR..r)
        -- showing the empty color underneath, so the fill level reads
        -- spatially instead of only through a color gradient.
        parts[#parts+1] = string.format('<path d="%s" fill="%s" stroke="rgb(10,12,16)" stroke-width="1.5"/>',
            _wedgeD(cx, cy, r, a0, a1), FUEL_EMPTY_COL)
        if pctFrac > 0.001 then
            parts[#parts+1] = string.format('<path d="%s" fill="%s"/>',
                _wedgeD(cx, cy, innerR, a0, a1), catCol)
        end
        curAngle = curAngle + angPerSlice
    end
end

local function _buildFuelWheel()
    local MAXR = 77  -- -15% (was 90)
    local MINR = 17  -- -15% (was 20)
    local MAX_SECTORS_PER_CIRCLE = 10

    local circles = {}
    _addFuelCategory(circles, atmoTanks,   FUEL_COL_ATMO,   "ATMO",   MAX_SECTORS_PER_CIRCLE)
    _addFuelCategory(circles, spaceTanks,  FUEL_COL_SPACE,  "SPACE",  MAX_SECTORS_PER_CIRCLE)
    _addFuelCategory(circles, rocketTanks, FUEL_COL_ROCKET, "ROCKET", MAX_SECTORS_PER_CIRCLE)

    if #circles == 0 then
        _fuelWheelHalfSpan = nil
        return ""
    end

    -- Anchored directly on ArchHUD's own fuelX/fuelY (the same settings
    -- stock ArchHUD's fuel-tank display and the HUD settings panel's
    -- sliders use) instead of a hardcoded bottom-center position.
    -- Orientation is derived from which screen edge fuelX/fuelY sits
    -- closest to: near the left/right edge, gauges stack top-to-bottom
    -- (more room that way); near the top/bottom edge, they stay side-by-
    -- side. The framing line+label always sit on the side of the gauges
    -- facing screen center, so they're never pushed off-screen.
    local BAR_GAP = 2.1  -- clearance between the bar's line and the nearest circle edge (-30% again, was 3)
    local FUELS_GAP = 22 -- clearance between the "Fuels" label and the line
    local resX = ResolutionX or 1920
    local resY = ResolutionY or 1080
    local effMaxR = MAXR
    local CATEGORY_MAXR = effMaxR * 0.5  -- each category's biggest tank renders at this size

    local circleSpacing = effMaxR * 2 + 24
    local totalSpan = #circles * circleSpacing
    _fuelWheelHalfSpan = totalSpan * 0.5 + 20

    local fx, fy = fuelX or 30, fuelY or 700
    local distL, distR = fx, resX - fx
    local distT, distB = fy, resY - fy
    local minSide = math.min(distL, distR, distT, distB)
    local vertical = (minSide == distL) or (minSide == distR)
    _fuelWheelOrientation = vertical and "vertical" or "horizontal"

    local parts

    if vertical then
        local colCx = fx
        local colCy0 = fy - totalSpan * 0.5 + circleSpacing * 0.5
        -- Circles hug the right edge -> line/label sit to their LEFT
        -- (toward center); hug the left edge -> line/label sit to their
        -- RIGHT. _fuelWheelLineOnNear is read by _buildBottomStatusBar
        -- (called after this, same tick) to match wing direction.
        local lineOnLeft = (minSide == distR)
        local lineX = lineOnLeft and (colCx - effMaxR - BAR_GAP) or (colCx + effMaxR + BAR_GAP)
        _fuelWheelLineX, _fuelWheelLineY = lineX, nil
        _fuelWheelLineOnNear = lineOnLeft
        local labelX = lineOnLeft and (lineX - FUELS_GAP) or (lineX + FUELS_GAP)
        parts = { string.format(
            '<text x="%d" y="%d" font-size="13" fill="rgb(180,190,196)" text-anchor="middle" transform="rotate(-90,%d,%d)">FUELS</text>',
            rnd(labelX), rnd(fy), rnd(labelX), rnd(fy)) }
        for ci, circle in ipairs(circles) do
            _fuelWheelDrawCircle(parts, circle, colCx, colCy0 + (ci-1) * circleSpacing, MINR, CATEGORY_MAXR)
        end
    else
        local rowCy = fy
        -- Circles hug the bottom edge -> line/label sit ABOVE them
        -- (toward center, matching the original bottom-anchored layout);
        -- hug the top edge -> line/label sit BELOW.
        local lineOnTop = (minSide == distB)
        local lineY = lineOnTop and (rowCy - effMaxR - BAR_GAP) or (rowCy + effMaxR + BAR_GAP)
        _fuelWheelLineY, _fuelWheelLineX = lineY, nil
        _fuelWheelLineOnNear = lineOnTop
        local labelY = lineOnTop and (lineY - FUELS_GAP) or (lineY + FUELS_GAP + 13)
        parts = { string.format('<text x="%d" y="%d" font-size="13" fill="rgb(180,190,196)" text-anchor="middle">FUELS</text>',
            rnd(fx), rnd(labelY)) }
        local startCx = fx - totalSpan * 0.5 + circleSpacing * 0.5
        for ci, circle in ipairs(circles) do
            _fuelWheelDrawCircle(parts, circle, startCx + (ci-1) * circleSpacing, rowCy, MINR, CATEGORY_MAXR)
        end
    end

    return table.concat(parts)
end



--------------------------------------------------------------------------
--  Fake Navball v2 - flat line-art pitch ladder + heading ribbon, no
--  spherical projection and no filled ball: just line-art drawn over the
--  real cockpit view, per reference screenshot. Also adds KSP-style
--  prograde/retrograde/normal/anti-normal/radial-in/radial-out markers.
--
--  All marker/ladder math shares one ship-frame basis (fwd/right/up) so
--  the heading ribbon, pitch ladder, and vector markers all agree with
--  each other. As with the old navball: if an axis comes out mirrored or
--  inverted once tested in-game, flip the sign of that one term rather
--  than re-deriving the whole thing.
--------------------------------------------------------------------------
local function rnd(x) return math.floor(x + 0.5) end

-- ArchHUD authors every coordinate in a fixed 1920x1080 reference canvas
-- and scales through these two helpers to the player's actual resolution
-- (see hudclass.lua's own crx/cry) - matching that convention here too so
-- new elements scale consistently with centerX/centerY/circleRad and with
-- everything else ArchHUD draws.
local function crx(v) return (ResolutionX and ResolutionX ~= 1920) and (ResolutionX * v / 1920) or v end
local function cry(v) return (ResolutionY and ResolutionY ~= 1080) and (ResolutionY * v / 1080) or v end

-- ArchHUD's own house palette: Safe/PvP primary color (globals, --export'd
-- from ArchHUD.conf) shaded into bright/dim/dimmer, same formula as
-- HUDPrologue's own bright/dim/dimmer (freelook extra-dimming intentionally
-- not reproduced here - IsInFreeLook() is a private hudclass.lua local with
-- no equivalent exposed to userclass.lua).
-- Returns bright/dim/dimmer as "rgb()" strings, plus dim's raw components
-- (dimR/dimG/dimB) for callers that need to lerp toward another color.
local function _houseColors()
    local pr = notPvPZone and (SafeR or 130) or (PvPR or 255)
    local pg = notPvPZone and (SafeG or 224) or (PvPG or 0)
    local pb = notPvPZone and (SafeB or 255) or (PvPB or 0)
    local function shade(m) return string.format("rgb(%d,%d,%d)", rnd(pr*m), rnd(pg*m), rnd(pb*m)) end
    return shade(1.0), shade(0.8), shade(0.4), pr*0.8, pg*0.8, pb*0.8
end

local function _lerp3(f, r1,g1,b1, r2,g2,b2)
    f = math.max(0, math.min(1, f))
    return string.format("rgb(%d,%d,%d)", rnd(r1+(r2-r1)*f), rnd(g1+(g2-g1)*f), rnd(b1+(b2-b1)*f))
end

-- Yellow at 0%, green at +100% (forward), red at -100% (reverse). t in [-1,1].
local function _throttleColor(t)
    if t >= 0 then
        return _lerp3(math.min(1,t), 230,210,40, 80,200,90)
    else
        return _lerp3(math.min(1,-t), 230,210,40, 210,60,60)
    end
end

-- ArchHUD's own IsInFreeLook() (hudclass.lua ~L56-58) is a private local
-- with no exposed equivalent, but system.isViewLocked() is a genuine DU
-- system API (not private) so this is reimplementable directly. The
-- isRemote() check from the original is skipped - low-stakes edge case
-- (remote-controlled seat) not worth chasing down an inaccessible local for.
local function _isFreeLook()
    local ok, locked = pcall(DUSystem.isViewLocked)
    return ok and (not locked) and userControlScheme ~= "keyboard"
end

-- Matches DrawArtificialHorizon's own hardcoded 5px/deg exactly (verified
-- in hudclass.lua ~L1688: `y = centerY + (-i*5 + originalPitch*5)`) - this
-- is a fixed pixel constant regardless of resolution, not crx-scaled, same
-- as centerX/centerY/circleRad below.
local NB_PITCH_PX_PER_DEG = 5
local NB_YAW_PX_PER_DEG   = 10
local NB_PITCH_RANGE_DEG  = 32        -- show rungs within +/- this many degrees of current pitch
local NB_HDG_SLOTS        = 2         -- heading ribbon: this many slots each side of current heading

-- Ship-frame basis: forward/right/up unit vectors, world space. Same
-- up-vector convention as the old navball (worldVertical points toward
-- the ground, so up = -worldVertical).
local function _navBasis()
    local up = (worldVertical and worldVertical:len() > 0.01) and -(worldVertical:normalize()) or vec3(0,0,1)
    local fwdRaw = constructForward or vec3(1,0,0)
    local fwd = fwdRaw - fwdRaw:project_on(up)
    if fwd:len() < 0.001 then fwd = vec3(1,0,0) end
    fwd = fwd:normalize()
    local right = fwd:cross(up)
    right = (right:len() > 0.001) and right:normalize() or vec3(0,1,0)
    return fwd, right, up
end

local function _navHeadingDeg(fwd, up)
    local north = vec3(0,0,1)
    north = north - north:project_on(up)
    if north:len() < 0.001 then return 0 end
    north = north:normalize()
    local east = north:cross(up)
    local cosA = math.max(-1, math.min(1, north:dot(fwd)))
    local angle = math.deg(math.acos(cosA))
    if fwd:dot(east) < 0 then angle = 360 - angle end
    return angle
end

-- Yaw/pitch offset (deg, relative to ship nose) of a world-space direction
-- vector, plus visible=false if it's more than ~90deg off nose (behind the
-- ship) - real HUDs clamp these to the edge with an arrow; hiding is a
-- simpler first pass and can be upgraded later if it feels wrong in-game.
local function _navVecAngles(V, fwd, right, up)
    if not V or V:len() < 0.001 then return 0, 0, false end
    V = V:normalize()
    local vf, vr, vu = V:dot(fwd), V:dot(right), V:dot(up)
    if vf <= 0.05 then return 0, 0, false end
    return math.deg(math.atan(vr, vf)), math.deg(math.atan(vu, vf)), true
end

-- Camera-frame basis: forward/right/up unit vectors, world space. Unlike
-- _navBasis() above (ship-only, and deliberately levels out pitch/roll for
-- the navball's stable yaw reference), this follows wherever the player is
-- actually LOOKING - falls back to the ship's own raw axes only while the
-- view is locked (camera == ship orientation then, so it's equivalent).
-- Ported from hudclass.lua's SCOPE tab (~L856-865), the only other place
-- in this addon that reads the camera instead of the ship:
--   local cameraPos = vec3(DUSystem.getCameraWorldPos())
--   local cameraRight = vec3(DUSystem.getCameraWorldRight())
--   local cameraForward = vec3(DUSystem.getCameraWorldForward())
--   if sysIsVwLock() then cameraPos = worldPos; cameraRight = constructRight; cameraForward = constructForward end
-- Without this, anything projected via _navBasis() stays glued to a fixed
-- screen position while free-looking, since the ship's own orientation
-- hasn't actually changed - only the camera has.
local function _cameraBasis()
    local okL, locked = pcall(DUSystem.isViewLocked)
    local pos, fwd, right
    if okL and locked then
        pos, fwd, right = worldPos, constructForward, constructRight
    else
        local okP, cp = pcall(DUSystem.getCameraWorldPos)
        local okR, cr = pcall(DUSystem.getCameraWorldRight)
        local okF, cf = pcall(DUSystem.getCameraWorldForward)
        if okP and okR and okF and cp and cr and cf then
            pos, fwd, right = vec3(cp), vec3(cf), vec3(cr)
        else
            pos, fwd, right = worldPos, constructForward, constructRight
        end
    end
    pos   = pos or vec3(0,0,0)
    fwd   = (fwd and fwd:len() > 0.001) and fwd:normalize() or vec3(1,0,0)
    right = (right and right:len() > 0.001) and right:normalize() or vec3(0,1,0)
    -- Solves right = fwd x up for up, given an orthonormal fwd/right pair
    -- (same derivation as _navBasis()'s own right = fwd:cross(up)).
    local up = right:cross(fwd)
    up = (up:len() > 0.001) and up:normalize() or vec3(0,0,1)
    return pos, fwd, right, up
end

-- Tactical panel's "AR marker" toggle (key27/tacticalRender): a world-locked
-- copy of that panel's drawSelCursor (three rotating arc ticks) projected
-- onto the live AR HUD at _tacticalMarkerId's current position.
--
-- Uses a true tan(angle)-based perspective projection, NOT the navball's
-- NB_YAW/PITCH_PX_PER_DEG linear ribbon scale (that's a compressed
-- instrument-tape convention, confirmed nowhere camera-accurate - it put
-- the marker close to the crosshair even for meaningfully off-axis
-- targets). Neither this addon nor stock ArchHUD encodes DU's actual
-- cockpit FOV anywhere, so AR_MARKER_HFOV_DEG below is a starting guess -
-- to calibrate in-game: look straight at the tracked target and adjust
-- it until the marker lands exactly on it (raise the value if the
-- marker sits too close to center, lower it if it overshoots past the
-- target).
-- _tacticalMarkerId is set/cleared by the "TacticalMarker" APCommand.
local AR_MARKER_HFOV_DEG = 90
local function _buildTacticalMarkerSVG()
    if not _tacticalMarkerId then return "" end
    -- Checked as two separate ifs, not ipairs over a {SRTSpaceRadar,
    -- SRTAtmoRadar} literal: if SRTSpaceRadar is nil (atmo-only ship),
    -- that literal's slot 1 is nil and ipairs stops dead before ever
    -- looking at slot 2, silently skipping SRTAtmoRadar too.
    local radar
    if SRTSpaceRadar ~= nil then
        local ok, state = pcall(SRTSpaceRadar.getOperationalState)
        if ok and state == 1 then radar = SRTSpaceRadar end
    end
    if not radar and SRTAtmoRadar ~= nil then
        local ok, state = pcall(SRTAtmoRadar.getOperationalState)
        if ok and state == 1 then radar = SRTAtmoRadar end
    end
    if not radar then return "" end
    local ok, wp = pcall(function() return radar.getConstructWorldPos(_tacticalMarkerId) end)
    if not (ok and wp) then return "" end
    local target = vec3(wp)
    if target:len() < 0.001 then return "" end

    local camPos, fwd, right, up = _cameraBasis()
    -- Computed directly (not via _navVecAngles' early-return) so the
    -- direction is available for the center-arrow below even when the
    -- target is out of the marker's own front/FOV cutoff - behind you,
    -- or just off past the edge of a sane tan() projection.
    local V = (target - camPos):normalize()
    local vf, vr, vu = V:dot(fwd), V:dot(right), V:dot(up)

    -- True center of the actual SVG canvas, NOT centerX/centerY - those
    -- are just the user's draggable navball widget position (loaded from
    -- saved HUD settings, per LoadVariables()/dbHud_1), independent of
    -- true screen center. The real canvas viewBox is sized to the actual
    -- ResolutionX/ResolutionY (confirmed in hudclass.lua's own
    -- `viewBox="0 0 %d %d"` built from those two), so true boresight
    -- projects to the middle of THAT, not wherever the navball sits.
    local bcx, bcy = (ResolutionX or 1920) / 2, (ResolutionY or 1080) / 2

    _tacticalMarkerTwist = (_tacticalMarkerTwist or 0) + 0.4
    local parts = {}

    -- Direction arrow, always shown (as long as the target isn't dead
    -- along boresight) right around the true HUD center - a compass-style
    -- cue for "which way to look", independent of whether the world-locked
    -- marker below is currently in view.
    local dirLen = math.sqrt(vr*vr + vu*vu)
    if dirLen > 0.001 then
        -- vr>0 (target right) -> +x; vu>0 (target up) -> -y (SVG y is down).
        local dirX, dirY = vr / dirLen, -vu / dirLen
        local angDeg = math.deg(math.atan(dirY, dirX))
        local ARROW_R, ARROW_LEN, ARROW_HALF_W = 55, 16, 8
        local tipX, tipY = bcx + ARROW_R, bcy
        local b1X, b1Y = bcx + ARROW_R - ARROW_LEN, bcy - ARROW_HALF_W
        local b2X, b2Y = bcx + ARROW_R - ARROW_LEN, bcy + ARROW_HALF_W
        parts[#parts+1] = string.format(
            '<g transform="rotate(%.2f %d %d)"><polygon points="%d,%d %d,%d %d,%d" fill="#FFFFFF" stroke="#FFFFFF"/></g>',
            angDeg, rnd(bcx), rnd(bcy), rnd(tipX), rnd(tipY), rnd(b1X), rnd(b1Y), rnd(b2X), rnd(b2Y))
    end

    -- World-locked marker itself - only while roughly in front and within
    -- a sane projection cutoff (tan() blows up approaching perpendicular,
    -- and nothing that far off nose is meaningfully "in view" through the
    -- glass anyway).
    if vf > 0.05 then
        local yawDeg, pitchDeg = math.deg(math.atan(vr, vf)), math.deg(math.atan(vu, vf))
        if math.abs(yawDeg) < 80 and math.abs(pitchDeg) < 80 then
            -- Single shared focal length for both axes (a real perspective
            -- camera uses one focal length; only the FOV/frustum extent
            -- differs per axis with aspect ratio) - derived from bcx (true
            -- screen half-width) and the assumed horizontal FOV above.
            local focalPx = bcx / math.tan(math.rad(AR_MARKER_HFOV_DEG / 2))
            local mx = bcx + math.tan(math.rad(yawDeg))   * focalPx
            local my = bcy - math.tan(math.rad(pitchDeg)) * focalPx

            -- Fixed screen-pixel radius, deliberately NOT distance-scaled -
            -- the marker stays a constant size regardless of range to target.
            local R = 50
            local M, S = R*0.32, R*0.20
            local alp, tht = 2*math.asin(S/(2*R)), math.asin(M/R)
            local angR, sR = math.rad(_tacticalMarkerTwist), 0.85*R
            for k = 0, 2 do
                local mA = -math.pi/2 + angR + k*(2*math.pi/3)
                local b1, b2 = mA - tht, mA + tht
                local x1, y1 = mx + R*math.cos(b1),  my + R*math.sin(b1)
                local x2, y2 = mx + R*math.cos(b2),  my + R*math.sin(b2)
                local s1x, s1y = mx + sR*math.cos(b1-alp), my + sR*math.sin(b1-alp)
                local s2x, s2y = mx + sR*math.cos(b2+alp), my + sR*math.sin(b2+alp)
                parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#FFFFFF" stroke-width="3.5"/>',
                    rnd(x1), rnd(y1), rnd(x2), rnd(y2))
                parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#FFFFFF" stroke-opacity="0.65" stroke-width="3.5"/>',
                    rnd(x1), rnd(y1), rnd(s1x), rnd(s1y))
                parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#FFFFFF" stroke-opacity="0.65" stroke-width="3.5"/>',
                    rnd(x2), rnd(y2), rnd(s2x), rnd(s2y))
            end

            -- Construct name, only while the marker itself is actually on
            -- screen (i.e. while you're looking roughly toward it) - the
            -- compass arrow above already covers the "off in the periphery"
            -- case, this is purely a "what am I looking at" label.
            local okName, cname = pcall(radar.getConstructName, _tacticalMarkerId)
            if okName and cname and cname ~= "" then
                parts[#parts+1] = string.format(
                    '<text x="%d" y="%d" font-size="18" fill="#FFFFFF" text-anchor="middle">%s</text>',
                    rnd(mx), rnd(my - R - 14), cname)
            end
        end
    end

    return table.concat(parts)
end

-- Exponential moving average on the raw accel/velocity vectors - damps the frame-to-frame noise
-- that made G-force and the prograde/retrograde markers jittery on small ships / low hover.
-- Lower alpha = smoother/laggier, higher = snappier/noisier; 0.2-0.25 damps within a few ticks.
local function _emaAccel(raw)
    _smoothAccel = _smoothAccel and (_smoothAccel + (raw - _smoothAccel) * 0.2) or raw
    return _smoothAccel
end
local function _emaVel(raw)
    _smoothVel = _smoothVel and (_smoothVel + (raw - _smoothVel) * 0.25) or raw
    return _smoothVel
end

-- Simple-line KSP-style vector marker icon, centered at (x,y). Each kind
-- gets a distinct "leg" arrangement around a small circle so they stay
-- readable at HUD scale even without color-coding alone; a short text tag
-- is added by the caller for extra clarity.
local function _navMarkerIcon(x, y, kind, color)
    x, y = rnd(x), rnd(y)
    local r = 8
    local parts = { string.format('<circle cx="%d" cy="%d" r="%d" fill="none" stroke="%s" stroke-width="2"/>', x, y, r, color) }
    local function leg(angDeg, len)
        len = len or 8
        local a = math.rad(angDeg)
        local x1, y1 = x + math.cos(a)*r,       y + math.sin(a)*r
        local x2, y2 = x + math.cos(a)*(r+len), y + math.sin(a)*(r+len)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="2"/>',
            rnd(x1), rnd(y1), rnd(x2), rnd(y2), color)
    end
    if     kind == "prograde"   then leg(-90); leg(150); leg(30)
    elseif kind == "retrograde" then leg(-45); leg(45); leg(135); leg(225)
    elseif kind == "normal"     then leg(-90, 11)
    elseif kind == "antinormal" then leg(90, 11)
    elseif kind == "radialin"   then leg(0, 11)
    elseif kind == "radialout"  then leg(180, 11)
    end
    return table.concat(parts)
end

local function _navballGaugeBar(x, y, h, w, pct, label, valueText, fillColor, houseColor)
    pct = math.max(0, math.min(1, pct))
    local fillH = math.floor(h * pct + 0.5)
    houseColor = houseColor or "rgb(120,128,136)"
    return string.format(
        '<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(20,22,26)" fill-opacity="0.5" stroke="%s" stroke-width="1.5"/>'..
        '<rect x="%d" y="%d" width="%d" height="%d" fill="%s"/>'..
        '<text x="%d" y="%d" font-size="11" fill="%s" text-anchor="middle">%s</text>'..
        '<text x="%d" y="%d" font-size="12" fill="%s" text-anchor="middle">%s</text>',
        rnd(x), rnd(y), rnd(w), rnd(h), houseColor,
        rnd(x), rnd(y + (h - fillH)), rnd(w), rnd(fillH), fillColor,
        rnd(x + w/2), rnd(y + h + 14), houseColor, label,
        rnd(x + w/2), rnd(y - 8), houseColor, valueText)
end

-- Readout box, matching the stock altitude odometer's visual style
-- (bordered box, small label above, big number) - style reference only,
-- this is a new independent element, not the altitude odometer itself.
local function _navReadoutBox(cx, y, w, h, label, valueText, color, borderColor, bgAlpha)
    bgAlpha = bgAlpha or 1
    return string.format(
        '<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(10,12,16)" fill-opacity="%.2f" stroke="%s" stroke-width="1.5"/>'..
        '<text x="%d" y="%d" font-size="11" fill="%s" text-anchor="middle">%s</text>'..
        '<text x="%d" y="%d" font-size="14" fill="%s" text-anchor="middle">%s</text>',
        rnd(cx - w/2), rnd(y), rnd(w), rnd(h), bgAlpha, borderColor or "rgb(120,128,136)",
        rnd(cx), rnd(y - 5), borderColor or "rgb(150,160,168)", label,
        rnd(cx), rnd(y + h*0.5 + 6), color, valueText)
end

local function _buildNavball(bright, dim, dimmer, dimR, dimG, dimB)
    -- hudclass.lua's own DrawArtificialHorizon/DrawRollLines can't be called from here (private
    -- locals), so this reimplements them using the SAME centerX/centerY/circleRad + house colors.
    -- Those are already raw actual-screen pixels - do NOT crx/cry them or the ladder mis-scales.
    local bcx, bcy = centerX or 960, centerY or 540
    local rad      = circleRad or 400
    -- Exact native formula (hudclass.lua ~L1672): half-gap each rung leaves
    -- open around the boresight for the pitch-number labels to sit in.
    local pitchX   = math.floor(rad * 3 / 5)
    local rungHalfW = pitchX + 30
    local pitch    = adjustedPitch or 0
    local fwd, right, up = _navBasis()
    local heading  = _navHeadingDeg(fwd, up)
    local HORIZON_COL = "#F5B800"  -- ArchHUD's own fixed (non-themed) horizon accent

    local velVec, accVec
    do
        local okv, rawVel = pcall(function()
            return inAtmo and vec3(DUConstruct.getWorldVelocity()) or vec3(DUConstruct.getWorldAbsoluteVelocity())
        end)
        if okv and rawVel then velVec = _emaVel(rawVel) end
        local oka, rawAcc = pcall(function() return vec3(DUConstruct.getWorldAcceleration()) end)
        if oka and rawAcc then accVec = _emaAccel(rawAcc) end
    end
    _navSpeedMS = velVec and velVec:len() or 0

    local parts = {}

    parts[#parts+1] = string.format(
        '<circle cx="%d" cy="%d" r="10" fill="none" stroke="%s" stroke-width="1.5"/>'..
        '<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>'..
        '<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
        rnd(bcx), rnd(bcy), bright,
        rnd(bcx-16), rnd(bcy), rnd(bcx-10), rnd(bcy), bright,
        rnd(bcx+10), rnd(bcy), rnd(bcx+16), rnd(bcy), bright)

    -- Roll/level reference: 2 thin fixed horizontal lines (the true screen
    -- horizontal, never move) plus a small gull-wing+diamond symbol that
    -- rotates with ship roll - comparing the tilted wings against the
    -- fixed lines gives an at-a-glance "am I level" cue, same idea as a
    -- real HUD waterline symbol. Untested sign convention (like the rest
    -- of this navball's roll/heading math) - if the wings tilt the wrong
    -- way relative to an actual bank, flip the sign on rollRad below.
    parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1"/>',
        rnd(bcx-50), rnd(bcy), rnd(bcx-22), rnd(bcy), dim)
    parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1"/>',
        rnd(bcx+22), rnd(bcy), rnd(bcx+50), rnd(bcy), dim)
    do
        local rollRad = math.rad(-(adjustedRoll or 0))
        local cosR, sinR = math.cos(rollRad), math.sin(rollRad)
        local function rot(dx, dy)
            return bcx + dx*cosR - dy*sinR, bcy + dx*sinR + dy*cosR
        end
        local dx1, dy1 = rot(0, -6); local dx2, dy2 = rot(6, 0)
        local dx3, dy3 = rot(0, 6);  local dx4, dy4 = rot(-6, 0)
        parts[#parts+1] = string.format('<polygon points="%d,%d %d,%d %d,%d %d,%d" fill="none" stroke="%s" stroke-width="2"/>',
            rnd(dx1), rnd(dy1), rnd(dx2), rnd(dy2), rnd(dx3), rnd(dy3), rnd(dx4), rnd(dy4), HORIZON_COL)
        local lw1x, lw1y = rot(-10, 0); local lw2x, lw2y = rot(-40, 0)
        local rw1x, rw1y = rot(10, 0);  local rw2x, rw2y = rot(40, 0)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="2.5"/>',
            rnd(lw1x), rnd(lw1y), rnd(lw2x), rnd(lw2y), HORIZON_COL)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="2.5"/>',
            rnd(rw1x), rnd(rw1y), rnd(rw2x), rnd(rw2y), HORIZON_COL)
    end

    -- Pitch ladder: rungs every 5deg near current pitch, split into left/right segments with a gap
    -- around the boresight (matches native DrawArtificialHorizon - a continuous line through center
    -- was the "going through" bug). Nose-up rungs hook down, nose-down hook up, horizon plain; rungs
    -- are successively inset further from the horizon, giving the whole stack an arched silhouette.
    local startLat = math.ceil((pitch - NB_PITCH_RANGE_DEG) / 5) * 5
    for lat = startLat, pitch + NB_PITCH_RANGE_DEG, 5 do
        local ry = bcy - (lat - pitch) * NB_PITCH_PX_PER_DEG
        local baseLen = (lat % 10 == 0) and 30 or 20  -- native: major (10deg) vs minor (5deg) tick length
        local angDist = math.min(math.abs(lat - pitch), NB_PITCH_RANGE_DEG)
        local distFrac = angDist / NB_PITCH_RANGE_DEG
        local taper = 1 - 0.22 * distFrac^2
        local len = baseLen * taper
        local rungPitchX = pitchX * (1 - 0.12 * distFrac^2)
        local capDir = (lat > 0) and 1 or ((lat < 0) and -1 or 0)
        local capLen = 6
        local llx1, llx2 = bcx - rungPitchX - len, bcx - rungPitchX
        local rlx1, rlx2 = bcx + rungPitchX,       bcx + rungPitchX + len
        local col = (lat == 0) and HORIZON_COL or dim
        local wid = (lat == 0) and 2.5 or 1.5
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="%.1f"/>',
            rnd(llx1), rnd(ry), rnd(llx2), rnd(ry), col, wid)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="%.1f"/>',
            rnd(rlx1), rnd(ry), rnd(rlx2), rnd(ry), col, wid)
        if capDir ~= 0 then
            parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="%.1f"/>',
                rnd(llx1), rnd(ry), rnd(llx1), rnd(ry + capDir*capLen), col, wid)
            parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="%.1f"/>',
                rnd(rlx2), rnd(ry), rnd(rlx2), rnd(ry + capDir*capLen), col, wid)
        end
        if lat ~= 0 and lat % 10 == 0 then
            parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="13" fill="%s" text-anchor="end">%d</text>',
                rnd(bcx - rungPitchX + 10), rnd(ry + 4), col, rnd(lat))
            parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="13" fill="%s" text-anchor="start">%d</text>',
                rnd(bcx + rungPitchX - 10), rnd(ry + 4), col, rnd(lat))
        end
    end

    -- Heading ribbon: simple vertical tick lines every 5deg either side of
    -- current heading (no bracket shapes). True north (000) is red, fading
    -- to the house dim color over the 15deg either side of it, so the
    -- ribbon gradients toward red only as north actually scrolls into view.
    local hdgY = bcy - NB_PITCH_RANGE_DEG * NB_PITCH_PX_PER_DEG - 40
    local baseHdg = rnd(heading / 5) * 5
    for i = -NB_HDG_SLOTS, NB_HDG_SLOTS do
        local slotHdg = (baseHdg + i*5) % 360
        local rel = ((baseHdg + i*5) - heading)
        local sx = bcx + rel * NB_YAW_PX_PER_DEG
        local dNorth = slotHdg > 180 and 360 - slotHdg or slotHdg
        local col
        if dNorth <= 15 then
            col = _lerp3(1 - dNorth/15, dimR, dimG, dimB, 210, 60, 60)
        else
            col = dim
        end
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(sx), rnd(hdgY), rnd(sx), rnd(hdgY+10), col)
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="13" fill="%s" text-anchor="middle">%03d</text>',
            rnd(sx), rnd(hdgY-6), col, rnd(slotHdg))
    end

    -- Fixed index carets so the centred (current) pitch/heading numbers read off cleanly: a pair pointing inward
    -- at each side of the ladder on the horizon line, plus a lubber caret above the heading ribbon centre.
    parts[#parts+1] = string.format(
        '<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>'..
        '<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>'..
        '<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>',
        rnd(bcx-rungHalfW-14), rnd(bcy-6), rnd(bcx-rungHalfW-14), rnd(bcy+6), rnd(bcx-rungHalfW-4), rnd(bcy), bright,
        rnd(bcx+rungHalfW+14), rnd(bcy-6), rnd(bcx+rungHalfW+14), rnd(bcy+6), rnd(bcx+rungHalfW+4), rnd(bcy), bright,
        rnd(bcx-6), rnd(hdgY-28), rnd(bcx+6), rnd(hdgY-28), rnd(bcx), rnd(hdgY-16), bright)

    -- KSP-style prograde/retrograde/normal/anti-normal/radial-in/out
    -- markers - kept in their own conventional colors (green/blue/purple)
    -- rather than the house palette, same reasoning as the speed fonts:
    -- their whole purpose is distinguishing 3 vector pairs at a glance.
    if velVec and velVec:len() > 0.5 then
        local radialOut = up
        local normal = velVec:normalize():cross(radialOut)
        local haveNormal = normal:len() > 0.05
        if haveNormal then normal = normal:normalize() end

        local function placeMarker(V, kind, color, tag)   -- tag no longer drawn: icon-only direction markers
            local yawOff, pitchOff, vis = _navVecAngles(V, fwd, right, up)
            if not vis then return end
            local mx = bcx + yawOff * NB_YAW_PX_PER_DEG
            local my = bcy - pitchOff * NB_PITCH_PX_PER_DEG
            parts[#parts+1] = _navMarkerIcon(mx, my, kind, color)
        end

        placeMarker(velVec,  "prograde",   "rgb(80,220,80)",   "PG")
        placeMarker(-velVec, "retrograde", "rgb(80,220,80)",   "RG")
        placeMarker(radialOut,  "radialout", "rgb(210,110,230)", "R+")
        placeMarker(-radialOut, "radialin",  "rgb(210,110,230)", "R-")
        if haveNormal then
            placeMarker(normal,  "normal",     "rgb(90,170,240)", "NM")
            placeMarker(-normal, "antinormal", "rgb(90,170,240)", "AN")
        end
    end

    -- Left gauge: throttle. Right gauge: G-force. Slimmer and moved up so the bottom label clears
    -- the lower ladder rung numbers.
    local barW, barH = 18, 120
    local barY = bcy - 120
    local barX = bcx - rungHalfW - 60

    -- Throttle: full-height bar (0% at bottom, 100% at top, same as before
    -- the bipolar split), colored yellow->green for forward thrust or
    -- yellow->red for reverse depending on sign - just the fill color
    -- changes with direction, not the bar's shape. PlayerThrottle is
    -- already -1..1 (negative = reverse), confirmed via apclass.lua's
    -- uclamp(...,-1,1) callers.
    local thr = math.max(-1, math.min(1, PlayerThrottle or 0))
    local thrCol = _throttleColor(thr)
    local fillH = math.abs(thr) * barH
    local fillY = barY + (barH - fillH)
    parts[#parts+1] = string.format(
        '<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(20,22,26)" fill-opacity="0.5" stroke="%s" stroke-width="1.5"/>'..
        '<rect x="%d" y="%d" width="%d" height="%d" fill="%s"/>'..
        '<text x="%d" y="%d" font-size="11" fill="%s" text-anchor="middle">THROTTLE</text>'..
        '<text x="%d" y="%d" font-size="12" fill="%s" text-anchor="middle">%d%%</text>',
        rnd(barX), rnd(barY), rnd(barW), rnd(barH), dim,
        rnd(barX), rnd(fillY), rnd(barW), rnd(fillH), thrCol,
        rnd(barX+barW*0.5), rnd(barY+barH+14), dim,
        rnd(barX+barW*0.5), rnd(barY-8), thrCol, rnd(thr*100))

    -- Directional thrust arrows around the throttle bar - lit only while
    -- measured (smoothed) acceleration along that ship-frame axis exceeds
    -- a small noise threshold. Reuses the same accVec as G-force below.
    if accVec then
        local aRight, aUp = accVec:dot(right), accVec:dot(up)
        local THRESH = 1.0  -- m/s^2, ignore small residual/noise accel
        local barCX = barX + barW*0.5
        local midY  = barY + barH*0.5
        local s = 8
        local function tri(cx2, cy2, dir)
            if dir == "left" then
                return string.format('<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>',
                    rnd(cx2-s), rnd(cy2), rnd(cx2+s), rnd(cy2-s), rnd(cx2+s), rnd(cy2+s), bright)
            elseif dir == "right" then
                return string.format('<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>',
                    rnd(cx2+s), rnd(cy2), rnd(cx2-s), rnd(cy2-s), rnd(cx2-s), rnd(cy2+s), bright)
            elseif dir == "up" then
                return string.format('<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>',
                    rnd(cx2), rnd(cy2-s), rnd(cx2-s), rnd(cy2+s), rnd(cx2+s), rnd(cy2+s), bright)
            else
                return string.format('<polygon points="%d,%d %d,%d %d,%d" fill="%s"/>',
                    rnd(cx2), rnd(cy2+s), rnd(cx2-s), rnd(cy2-s), rnd(cx2+s), rnd(cy2-s), bright)
            end
        end
        if aRight >  THRESH then parts[#parts+1] = tri(barX+barW+16, midY, "right") end
        if aRight < -THRESH then parts[#parts+1] = tri(barX-16,      midY, "left")  end
        -- Pushed further out than the label/value text above/below the bar
        -- (those sit at barY-8 and barY+barH+14) so they don't overlap.
        if aUp    >  THRESH then parts[#parts+1] = tri(barCX, barY-30,        "up")   end
        if aUp    < -THRESH then parts[#parts+1] = tri(barCX, barY+barH+34,   "down") end
    end

    local gForce = accVec and (accVec:len() / 9.81) or 0
    local gPct = math.min(1, gForce / 3)
    parts[#parts+1] = _navballGaugeBar(bcx+rungHalfW+42, barY, barH, barW, gPct, "G-FORCE",
        string.format("%.1fG", gForce), "rgb(220,160,60)", dim)

    -- Left box: total speed (km/h). Right box: vertical speed (m/s). Value text stays green (kept
    -- distinct from the house palette on purpose, same as the vector-marker colors above).
    local speedKmh, vSpeedMs = 0, 0
    if velVec then
        speedKmh = velVec:len() * 3.6
        vSpeedMs = velVec:dot(up)
    end
    local boxW, boxH = 78, 28
    parts[#parts+1] = _navReadoutBox(bcx-rungHalfW-60, bcy+90, boxW, boxH, "SPEED",
        string.format("%d km/h", rnd(speedKmh)), "rgb(80,220,80)", dim, 0.5)
    parts[#parts+1] = _navReadoutBox(bcx+rungHalfW+60, bcy+90, boxW, boxH, "V/S",
        string.format("%+d m/s", rnd(vSpeedMs)), "rgb(80,220,80)", dim, 0.5)

    return table.concat(parts)
end

--------------------------------------------------------------------------
--  Round navball instrument screen: ported from the spherical-projection _buildNavball() above,
--  pushed to screenHud_1.setHTML() as self-contained SVG/HTML (screens accept the same SVG DU
--  setScreen uses). Rotation math was never confirmed in-game - if an axis comes out mirrored or
--  inverted, flip the sign of that one term (pitch, heading, or roll) rather than re-deriving it.
--------------------------------------------------------------------------
local NAV_HTML_W, NAV_HTML_H = 700, 500
local NAV_HTML_BCX, NAV_HTML_BCY = NAV_HTML_W * 0.5, 260

-- Projects a fixed (latDeg,lonDeg) ball point into ball-local unit space
-- given the ship's current pitchDeg/headingDeg. Returns x,y in [-1,1] and
-- z (>0 = facing the camera / visible on the near side of the ball).
local function _navHtmlProject(latDeg, lonDeg, pitchDeg, headingDeg)
    local L, G = math.rad(latDeg), math.rad(lonDeg)
    local P, H = math.rad(pitchDeg), math.rad(headingDeg)
    local x0 =  math.cos(L) * math.sin(G)
    local y0 = -math.sin(L)
    local z0 =  math.cos(L) * math.cos(G)
    local cH, sH = math.cos(H), math.sin(H)
    local x1 = x0*cH - z0*sH
    local z1 = x0*sH + z0*cH
    local cP, sP = math.cos(P), math.sin(P)
    local y2 = y0*cP + z1*sP
    local z2 = -y0*sP + z1*cP
    return x1, y2, z2
end

local function _navHtmlGaugeBar(x, y, h, w, pct, label, valueText, fillColor)
    pct = math.max(0, math.min(1, pct))
    local fillH = math.floor(h * pct + 0.5)
    return string.format(
        '<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(20,22,26)" stroke="rgb(120,128,136)" stroke-width="1.5"/>'..
        '<rect x="%d" y="%d" width="%d" height="%d" fill="%s"/>'..
        '<text x="%d" y="%d" font-size="11" fill="white" text-anchor="middle">%s</text>'..
        '<text x="%d" y="%d" font-size="12" fill="white" text-anchor="middle">%s</text>',
        rnd(x), rnd(y), rnd(w), rnd(h),
        rnd(x), rnd(y + (h - fillH)), rnd(w), rnd(fillH), fillColor,
        rnd(x + w/2), rnd(y + h + 14), label,
        rnd(x + w/2), rnd(y - 8), valueText)
end

local function _buildRoundNavballHTML()
    local bcx, bcy, R = NAV_HTML_BCX, NAV_HTML_BCY, 95
    local pitch   = adjustedPitch or 0
    local roll    = adjustedRoll  or 0
    local fwd, _unusedRight, up = _navBasis()
    local heading = _navHeadingDeg(fwd, up)

    local parts = {}
    local clipId = "nbBallClip"

    parts[#parts+1] = string.format('<circle cx="%d" cy="%d" r="%d" fill="rgb(10,12,16)" stroke="rgb(120,128,136)" stroke-width="3"/>', rnd(bcx), rnd(bcy), rnd(R + 14))
    parts[#parts+1] = string.format('<clipPath id="%s"><circle cx="%d" cy="%d" r="%d"/></clipPath>', clipId, rnd(bcx), rnd(bcy), rnd(R))

    -- Sky/ground fill: simple straight horizon (not the curved ladder math
    -- below), rolled as a group. Nose-up (pitch>0) moves the horizon down
    -- the screen, matching ArchHUD's own attitude-tick convention.
    local horizonY = R * math.sin(math.rad(pitch))
    parts[#parts+1] = string.format('<g clip-path="url(#%s)">', clipId)
    parts[#parts+1] = string.format('<g transform="rotate(%.2f,%d,%d)">', -roll, rnd(bcx), rnd(bcy))
    parts[#parts+1] = string.format('<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(20,90,180)"/>',
        rnd(bcx - 2*R), rnd(bcy - 3*R), rnd(4*R), rnd(3*R + horizonY))
    parts[#parts+1] = string.format('<rect x="%d" y="%d" width="%d" height="%d" fill="rgb(110,74,38)"/>',
        rnd(bcx - 2*R), rnd(bcy + horizonY), rnd(4*R), rnd(3*R))
    parts[#parts+1] = "</g>"

    -- Pitch ladder / horizon / meridians: curved projected-sphere look,
    -- sampled via _navHtmlProject and drawn as polyline paths.
    parts[#parts+1] = string.format('<g transform="rotate(%.2f,%d,%d)" fill="none">', -roll, rnd(bcx), rnd(bcy))

    local function arcPath(latDeg, samples, halfSpan)
        local pts = {}
        for i = 0, samples do
            local g = -halfSpan + (2*halfSpan) * (i / samples)
            local x, y, z = _navHtmlProject(latDeg, g, pitch, heading)
            if z > 0.05 then
                pts[#pts+1] = string.format("%s%d,%d", (#pts == 0 and "M" or "L"), rnd(bcx + x*R), rnd(bcy + y*R))
            elseif #pts > 0 then
                break
            end
        end
        return #pts > 1 and table.concat(pts, " ") or nil
    end

    for _, lat in ipairs({-60,-45,-30,-15,15,30,45,60}) do
        local d = arcPath(lat, 10, 55)
        if d then
            parts[#parts+1] = string.format('<path d="%s" stroke="rgb(220,230,235)" stroke-width="1.5"/>', d)
            local lbl = tostring(math.abs(lat))
            for _, g in ipairs({-50, 50}) do
                local x, y, z = _navHtmlProject(lat, g, pitch, heading)
                if z > 0.1 then
                    parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="11" fill="rgb(220,230,235)" text-anchor="middle">%s</text>',
                        rnd(bcx + x*R), rnd(bcy + y*R + 4), lbl)
                end
            end
        end
    end

    local hd = arcPath(0, 14, 65)
    if hd then
        parts[#parts+1] = string.format('<path d="%s" stroke="rgb(255,210,60)" stroke-width="2.5"/>', hd)
    end

    for _, rel in ipairs({-60,-30,0,30,60}) do
        local pts = {}
        for i = 0, 12 do
            local lat = -65 + 130 * (i/12)
            local x, y, z = _navHtmlProject(lat, heading + rel, pitch, heading)
            if z > 0.05 then
                pts[#pts+1] = string.format("%s%d,%d", (#pts == 0 and "M" or "L"), rnd(bcx + x*R), rnd(bcy + y*R))
            end
        end
        if #pts > 1 then
            parts[#parts+1] = string.format('<path d="%s" stroke="rgb(180,195,205)" stroke-width="1" opacity="0.55"/>', table.concat(pts, " "))
        end
    end

    parts[#parts+1] = "</g>"
    parts[#parts+1] = "</g>"

    -- Fixed ship reference marker - screen-fixed, never rotates.
    parts[#parts+1] = string.format(
        '<polygon points="%d,%d %d,%d %d,%d %d,%d" fill="rgb(255,180,20)" stroke="black" stroke-width="1"/>',
        rnd(bcx-16), rnd(bcy-2), rnd(bcx), rnd(bcy+7), rnd(bcx+16), rnd(bcy-2), rnd(bcx), rnd(bcy-5))

    local vMS = 0
    local okv, v = pcall(function()
        return (inAtmo and vec3(DUConstruct.getWorldVelocity()) or vec3(DUConstruct.getWorldAbsoluteVelocity())):len()
    end)
    if okv and v then vMS = v end
    local modeLbl = inAtmo and "Surface" or "Orbit"
    parts[#parts+1] = string.format(
        '<rect x="%d" y="%d" width="150" height="42" fill="rgb(10,12,16)" stroke="rgb(120,128,136)" stroke-width="1.5"/>'..
        '<text x="%d" y="%d" font-size="14" fill="rgb(80,220,80)" text-anchor="middle">%s</text>'..
        '<text x="%d" y="%d" font-size="15" fill="rgb(80,220,80)" text-anchor="middle">%.1fm/s</text>',
        rnd(bcx-75), rnd(bcy-R-58),
        rnd(bcx), rnd(bcy-R-58+16), modeLbl,
        rnd(bcx), rnd(bcy-R-58+34), vMS)

    parts[#parts+1] = string.format(
        '<rect x="%d" y="%d" width="110" height="30" fill="rgb(10,12,16)" stroke="rgb(120,128,136)" stroke-width="1.5"/>'..
        '<text x="%d" y="%d" font-size="12" fill="rgb(150,160,168)" text-anchor="middle">HDG</text>'..
        '<text x="%d" y="%d" font-size="14" fill="rgb(80,220,80)" text-anchor="middle">%03d%s</text>',
        rnd(bcx-55), rnd(bcy+R+18),
        rnd(bcx-30), rnd(bcy+R+30),
        rnd(bcx+22), rnd(bcy+R+30), rnd(heading) % 360, string.char(176))

    local thr = PlayerThrottle or 0
    parts[#parts+1] = _navHtmlGaugeBar(bcx-R-60, bcy-70, 140, 26, thr, "THROTTLE",
        string.format("%d%%", rnd(thr*100)), "rgb(80,200,90)")

    local gForce = 0
    local okg, a = pcall(function() return vec3(DUConstruct.getWorldAcceleration()):len() / 9.81 end)
    if okg and a then gForce = a end
    local gPct = math.min(1, gForce / 3)  -- gauge scale: bar fills at 3G
    parts[#parts+1] = _navHtmlGaugeBar(bcx+R+34, bcy-70, 140, 26, gPct, "G-FORCE",
        string.format("%.1fG", gForce), "rgb(220,160,60)")

    return string.format(
        '<body style="background-color:rgb(6,5,26)"><svg width="100%%" height="100%%" viewBox="0 0 %d %d">%s</svg></body>',
        NAV_HTML_W, NAV_HTML_H, table.concat(parts))
end

-- Runs every tick regardless of _hudCycleState/_isFreeLook - a physical
-- cockpit gauge shouldn't blank out just because the pilot toggled their
-- own personal HUD overlay preference off. No-ops instantly if screenHud_1
-- isn't linked, or if not yet due per its own throttle (same hudRate
-- cadence _buildNavball() itself uses).
local function _sendRoundNavballHTML()
    if not screenHud_1 then return end

    local now = DUSystem.getArkTime()
    local rate = hudTickRate or 0.0666667
    if _lastNavScreenSendTime and (now - _lastNavScreenSendTime) < rate then return end
    _lastNavScreenSendTime = now

    local ok, html = pcall(_buildRoundNavballHTML)
    if not ok then
        if not _navDbgBuildErrLogged then
            _navDbgBuildErrLogged = true
            DUSystem.print("[Navball] build error: "..tostring(html))
        end
        return
    end
    _navDbgBuildErrLogged = false

    local ok2, err2 = pcall(screenHud_1.setHTML, html)
    if not ok2 then
        if not _navDbgSetHtmlErrLogged then
            _navDbgSetHtmlErrLogged = true
            DUSystem.print("[Navball] setHTML error: "..tostring(err2))
        end
    elseif not _navDbgFirstOkLogged then
        _navDbgFirstOkLogged = true
        _dbg("[Navball] setHTML OK, html length="..#html)
    end
end

--------------------------------------------------------------------------
--  Switch panel instrument screen: the flat interactive flip-switch panel (CPLD/VTOL/Linear/Grd),
--  byte-identical to SRT_controls/SwitchPanel_RenderScript.lua (that file is the source of truth;
--  copy changes back into this embedded copy). A genuine RenderScript (addBox/getInput/setOutput),
--  not SVG/setHTML - a flat panel of rectangles doesn't need the SVG the round ball did.
--------------------------------------------------------------------------
SWITCHPANEL_RENDER_SCRIPT = [==[

if not init then
    json = require("dkjson")
    rx, ry = getResolution()

    -- Four modes, matching userclass.lua's existing APCommand dispatch
    -- (VertHold/CPLD/Linear/"Grd. Mode" - all already wired, see
    -- receivedMsgHandler) and the seat heartbeat's field names.
    SWITCHES = {
        {label="CPLD",     cmd="CPLD",      key="cpld"},
        {label="VTOL",     cmd="VertHold",  key="vtol"},
        {label="LIN MODE", cmd="Linear",    key="linear"},
        {label="GRD MODE", cmd="Grd. Mode", key="grd"},
    }
    N = #SWITCHES

    _swAngle  = {0,0,0,0}  -- animated position, 0=off .. 1=on
    _swTarget = {0,0,0,0}
    _clickSeq = 0
    _pendingOut = ""

    OFF_URL = "https://du-front.thethirdverse.net/image/31c0484ad389bd7482867522df129755220ee176-FlipOffMod.png"
    ON_URL  = "https://du-front.thethirdverse.net/image/556911431e14d6f6bc19fe6afffad69288bb9b1c-FlipOnMod.png"
    MID_URL = "https://du-front.thethirdverse.net/image/7d5979abdbb7fee519c490fae8b497ef0c7d9565-FlipMidMod.png"

    init = true
end

-- Parse incoming live state (seat heartbeat, relayed by the PB)
local inp = getInput()
if inp ~= "" then
    local ok, d = pcall(json.decode, inp)
    if ok and d and d[1] == "state" and d[2] then
        local st = d[2]
        for i, sw in ipairs(SWITCHES) do
            local on = st[sw.key]
            if on ~= nil then _swTarget[i] = on and 1 or 0 end
        end
    end
end

local dt       = getDeltaTime()
local cx, cy   = getCursor()
local released = getCursorReleased()

-- Layers and fonts recreated fresh every single execution, unconditionally,
-- no init guard - exactly matching this codebase's own sharedBase (5
-- layers + 2 fonts, loaded completely unconditionally every frame with no
-- caching at all). Confirmed live: an engine resource handle carried over
-- from a previous execution doesn't behave as "still valid" here even when
-- it doesn't outright error.
local lMain  = createLayer()
local fLabel = loadFont("Oxanium-Bold", math.max(10, math.floor(ry*0.048*1.3*1.15)))
local fSmall = loadFont("Play", math.max(8, math.floor(ry*0.034)))

-- Background
setNextFillColor(lMain, 0.045, 0.05, 0.065, 1)
addBox(lMain, 0, 0, rx, ry)

-- Brushed-metal instrument panel plate
setNextFillColor(lMain, 0.16, 0.17, 0.19, 1)
setNextStrokeColor(lMain, 0.36, 0.38, 0.41, 1)
setNextStrokeWidth(lMain, 2)
addBoxRounded(lMain, rx*0.02, ry*0.06, rx*0.96, ry*0.88, 14)
-- subtle top-edge highlight to sell a rolled/brushed metal look
setNextStrokeColor(lMain, 0.5, 0.52, 0.55, 0.35)
setNextStrokeWidth(lMain, 1)
addLine(lMain, rx*0.03, ry*0.075, rx*0.97, ry*0.075)

-- Corner rivets
local rivetR = math.max(3, ry*0.012)
local rivetPos = {{rx*0.045,ry*0.10},{rx*0.955,ry*0.10},{rx*0.045,ry*0.90},{rx*0.955,ry*0.90}}
for _, rp in ipairs(rivetPos) do
    setNextFillColor(lMain, 0.35,0.36,0.38,1); addCircle(lMain, rp[1], rp[2], rivetR)
    setNextFillColor(lMain, 0.58,0.60,0.63,0.9); addCircle(lMain, rp[1]-rivetR*0.25, rp[2]-rivetR*0.25, rivetR*0.4)
end

-- Separate layer for the switch art, created AFTER lMain so it's
-- unambiguously on top regardless of any same-layer draw-order question -
-- also makes it trivial to prove/disprove a z-order issue independent of
-- everything else on lMain.
local lImg = createLayer()

local cellW  = rx / N
local hingeY = ry * 0.50
local EASE   = math.min(1, dt * 8)
-- Display height for the switch art; width is derived per-image from its
-- own aspect ratio (via getImageSize) so neither PNG ever looks stretched.
local baseH  = ry * 0.34 * 1.15

local pendingSet = nil  -- {idx, cmd} - apply after the loop so click handling doesn't disturb draw state mid-loop

for i, sw in ipairs(SWITCHES) do
    local hx, hy = cellW*(i-0.5), hingeY

    _swAngle[i] = _swAngle[i] + (_swTarget[i] - _swAngle[i]) * EASE

    -- Eased transition between off/on, with a narrow band right at the
    -- crossover showing the dedicated mid-flip pose instead of jumping
    -- straight from one to the other. MID_BAND is the tunable knob for how
    -- long that flash lasts (wider band = more frames shown).
    local aVal = _swAngle[i]
    local MID_BAND = 0.07
    local url
    if math.abs(aVal - 0.5) <= MID_BAND then
        url = MID_URL
    else
        url = (aVal >= 0.5) and ON_URL or OFF_URL
    end

    -- Loaded and checked fresh in the same breath every execution, exactly
    -- like tacticalRender's own bgImage/pilot-icon/offline-icon calls
    -- (e.g. "local _bgi = loadImage(url); if isImageLoaded(_bgi) then...") -
    -- loadImage() is cheap/idempotent to call repeatedly (dedupes
    -- internally by url rather than restarting the fetch), so there's no
    -- benefit to caching the id across frames - and doing so is what broke
    -- isImageLoaded() from ever reporting true.
    local img = loadImage(url)
    local iw, ih = getImageSize(img)
    local loaded = isImageLoaded(img)
    local aspect = (iw > 0 and ih > 0) and (iw/ih) or 0.6
    local baseW  = baseH * aspect

    if loaded then
        setNextFillColor(lImg, 1,1,1,1)
        addImage(lImg, img, hx-baseW/2, hy-baseH/2, baseW, baseH)
    else
        -- Placeholder while the texture streams in (usually brief) so the
        -- panel isn't blank/confusing during initial load.
        setNextFillColor(lMain, 0.12,0.13,0.14,1)
        addBoxRounded(lMain, hx-baseW/2, hy-baseH/2, baseW, baseH, 6)
        setNextTextAlign(lMain, AlignH_Center, AlignV_Middle)
        setNextFillColor(lMain, 0.5,0.55,0.6,0.8)
        addText(lMain, fSmall, "...", hx, hy)
    end

    -- Label below the switch
    setNextTextAlign(lMain, AlignH_Center, AlignV_Middle)
    setNextFillColor(lMain, 0.75,0.80,0.85,1)
    addText(lMain, fLabel, sw.label, hx, hy+baseH*0.62)

    -- Click hitbox: the switch's full display area
    local hbX1,hbY1,hbX2,hbY2 = hx-baseW/2, hy-baseH/2, hx+baseW/2, hy+baseH/2
    local hover = cx and cx>=hbX1 and cx<=hbX2 and cy>=hbY1 and cy<=hbY2
    if released and hover then
        pendingSet = {i, sw.cmd}
    end
end

if pendingSet then
    local i, cmd = pendingSet[1], pendingSet[2]
    _swTarget[i] = 1 - _swTarget[i]
    _clickSeq = _clickSeq + 1
    _pendingOut = "Flip|" .. cmd .. "|" .. tostring(_clickSeq)
end
setOutput(_pendingOut)

local animating = false
for i = 1, N do if math.abs(_swTarget[i]-_swAngle[i]) > 0.01 then animating = true end end
-- Re-render every frame whenever the cursor is actually on the screen (not
-- just while a lever is mid-flip) - matches this codebase's own established
-- setFrames() convention (mainRender). Without this, clicks/releases that
-- land between two idle-interval-apart executions are only ever checked
-- once per that whole interval, which reads as "the buttons don't
-- respond." Idle interval is 100 (was 10) for minimal compute while
-- untouched - safe for click DETECTION specifically, since cursor-over-
-- screen (checked fresh every execution regardless of rate) is what flips
-- this back to 1 the very next execution, well before an intentional
-- click - the tradeoff is state changes pushed while idling (e.g. CPLD
-- toggled via a hotkey while not looking at this screen) can take up to
-- ~100 frames (~1.6s) to visually catch up, since there's no way to wake
-- a render script early from the control-unit side - setScriptInput()
-- only ever writes into a buffer getInput() reads on that render script's
-- own next scheduled execution, it doesn't trigger one.
local overScreen = cx and cx >= 0 and cy and cy >= 0
requestAnimationFrame((overScreen or animating) and 1 or 100)
]==]

-- Live state push + click polling for the switch panel, via the SRTSign global (NOT signButtons_1
-- directly - only the .conf's onStart-assigned global is reliably visible here, like SRTEmitter).
-- Events aren't wired in this custom autoconf, so clicks are polled via getScriptOutput() and
-- deduped by comparing the whole "Flip|<cmd>|<seq>" string against the last-seen one.
local function _sendSwitchPanelState()
    if not SRTSign then return end

    -- One-time activate()/setRenderScript(), done lazily here (not
    -- ExtraOnStart - see the comment there) the first tick SRTSign is
    -- actually non-nil.
    if not _switchPanelScriptSet then
        _switchPanelScriptSet = true
        local okA, errA = pcall(SRTSign.activate)
        if not okA then DUSystem.print("[SwitchPanel] activate() error: "..tostring(errA)) end
        local okR, errR = pcall(SRTSign.setRenderScript, SWITCHPANEL_RENDER_SCRIPT)
        if okR then
            _dbg("[SwitchPanel] setRenderScript OK, script length="..#SWITCHPANEL_RENDER_SCRIPT)
        else
            DUSystem.print("[SwitchPanel] setRenderScript error: "..tostring(errR))
        end
    end

    local now = DUSystem.getArkTime()
    local rate = hudTickRate or 0.0666667
    if _lastSwitchScreenSendTime and (now - _lastSwitchScreenSendTime) < rate then return end
    _lastSwitchScreenSendTime = now

    -- Exact same source-of-truth booleans _buildTopStatusBar() lights up
    -- its VTOL/CPLD/LIN/GRD hexes from, so the switch panel can never show
    -- a different state than the HUD's own top bar.
    local ok, payload = pcall(json.encode, {"state", {
        cpld   = SRTCoupled  and true or false,
        vtol   = SRTVertHold and true or false,
        linear = SRTLinear   and true or false,
        grd    = stablized   and true or false,
    }})
    if ok then pcall(SRTSign.setScriptInput, payload) end

    local okOut, out = pcall(SRTSign.getScriptOutput)
    if okOut and out and out ~= "" and out ~= _lastSwitchOutput then
        _lastSwitchOutput = out
        local cmd = out:match("^Flip|([^|]+)|%d+$")
        -- Forwarded straight into the existing APCommand dispatch
        -- (receivedMsgHandler) instead of duplicating its cmd->function
        -- mapping here - same 4 cmd strings SRT_controls' own buttons and
        -- SWITCHPANEL_RENDER_SCRIPT's SWITCHES table already use.
        if cmd then receivedMsgHandler({APCommand = cmd}) end
    end
end

--[[ UNUSED - flat "fake navball" RenderScript port, kept for reference in
     case a flat instrument-panel style is wanted on a different screen
     later. See ArchHUD_Navball/NavballScreen_RenderScript.lua for the
     maintained standalone source of this same script. Superseded by the
     round navball above per explicit request (the flat ladder was only
     ever a RenderScript-drawable stand-in for the genuinely round ball,
     which SVG/setHTML can render directly with no such compromise).
NAVBALL_RENDER_SCRIPT = [==[

if not init then
    json = require("dkjson")
    rx, ry = getResolution()

    -- Same relative proportions as userclass.lua's own navball (fixed
    -- px/deg tuned around a ~1080p HUD), scaled to whatever resolution
    -- this physical screen actually has.
    NAVSCALE         = ry / 1080
    PITCH_PX_PER_DEG = 5  * NAVSCALE
    YAW_PX_PER_DEG   = 10 * NAVSCALE
    PITCH_RANGE_DEG  = 32
    HDG_SLOTS        = 2

    bcx, bcy  = rx * 0.5, ry * 0.5
    circleRad = 300 * NAVSCALE
    pitchX    = math.floor(circleRad * 3 / 5)
    rungHalfW = pitchX + 30 * NAVSCALE

    -- Live data pushed by userclass.lua (screenHud_1.setScriptInput). These
    -- defaults draw a sane level/north-facing ball before the first packet
    -- arrives (or if the seat script isn't running).
    D = {
        p = 0, r = 0, h = 0, t = 0, g = 0, s = 0, v = 0, ar = 0, au = 0,
        pr = 130, pg = 224, pb = 255, m = {},
    }

    init = true
end

local inp = getInput()
if inp ~= "" then
    local ok, d = pcall(json.decode, inp)
    if ok and type(d) == "table" then D = d end
end

-- Layer + fonts recreated fresh every single execution, unconditionally -
-- no render-script resource handle (createLayer/loadFont/loadImage)
-- survives across separate executions (confirmed the hard way building
-- SwitchPanelPB; see du_luac_gotchas memory).
local L      = createLayer()
local fBig   = loadFont("Play", math.max(9, math.floor(13 * NAVSCALE)))
local fSmall = loadFont("Play", math.max(8, math.floor(11 * NAVSCALE)))

local function rnd(x) return math.floor(x + 0.5) end

-- House color shades - exact match to userclass.lua's own _houseColors()
-- formula (shade(1.0)/0.8/0.4 off the Safe/PvP base color), just emitted
-- as 0-1 floats instead of "rgb(...)" strings.
local pr, pg, pb = D.pr or 130, D.pg or 224, D.pb or 255
local function shadeF(m) return pr * m / 255, pg * m / 255, pb * m / 255 end
local brR, brG, brB = shadeF(1.0)
local dmR, dmG, dmB = shadeF(0.8)
local dimR, dimG, dimB = pr * 0.8, pg * 0.8, pb * 0.8  -- 0-255, for the north-lerp below

local function lerp3(f, r1, g1, b1, r2, g2, b2)
    f = math.max(0, math.min(1, f))
    return (r1 + (r2 - r1) * f) / 255, (g1 + (g2 - g1) * f) / 255, (b1 + (b2 - b1) * f) / 255
end

local function line(x1, y1, x2, y2, w, r, g, b, a)
    setNextStrokeWidth(L, w)
    setNextStrokeColor(L, r, g, b, a or 1)
    addLine(L, x1, y1, x2, y2)
end

local HORIZON_R, HORIZON_G, HORIZON_B = 245/255, 184/255, 0/255  -- ArchHUD's own fixed horizon accent (#F5B800)

local pitch   = D.p or 0
local roll    = D.r or 0
local heading = D.h or 0

-- Fixed center reticle (ship boresight, never moves) -----------------------
setNextStrokeWidth(L, 1.5)
setNextStrokeColor(L, brR, brG, brB, 1)
addCircle(L, bcx, bcy, 10 * NAVSCALE)
line(bcx - 16*NAVSCALE, bcy, bcx - 10*NAVSCALE, bcy, 1.5, brR, brG, brB)
line(bcx + 10*NAVSCALE, bcy, bcx + 16*NAVSCALE, bcy, 1.5, brR, brG, brB)

-- Roll/level reference: fixed horizontal lines + rotating gull-wing+diamond
line(bcx - 50*NAVSCALE, bcy, bcx - 22*NAVSCALE, bcy, 1, dmR, dmG, dmB)
line(bcx + 22*NAVSCALE, bcy, bcx + 50*NAVSCALE, bcy, 1, dmR, dmG, dmB)
do
    local rollRad = math.rad(-roll)
    local cosR, sinR = math.cos(rollRad), math.sin(rollRad)
    local function rot(dx, dy) return bcx + dx*cosR - dy*sinR, bcy + dx*sinR + dy*cosR end
    local dx1, dy1 = rot(0, -6*NAVSCALE);  local dx2, dy2 = rot(6*NAVSCALE, 0)
    local dx3, dy3 = rot(0,  6*NAVSCALE);  local dx4, dy4 = rot(-6*NAVSCALE, 0)
    setNextFillColor(L, HORIZON_R, HORIZON_G, HORIZON_B, 1)
    addTriangle(L, dx1, dy1, dx2, dy2, dx3, dy3)
    setNextFillColor(L, HORIZON_R, HORIZON_G, HORIZON_B, 1)
    addTriangle(L, dx1, dy1, dx3, dy3, dx4, dy4)
    local lw1x, lw1y = rot(-10*NAVSCALE, 0); local lw2x, lw2y = rot(-40*NAVSCALE, 0)
    local rw1x, rw1y = rot( 10*NAVSCALE, 0); local rw2x, rw2y = rot( 40*NAVSCALE, 0)
    line(lw1x, lw1y, lw2x, lw2y, 2.5, HORIZON_R, HORIZON_G, HORIZON_B)
    line(rw1x, rw1y, rw2x, rw2y, 2.5, HORIZON_R, HORIZON_G, HORIZON_B)
end

-- Pitch ladder: rungs every 5deg within +/-PITCH_RANGE_DEG of current
-- pitch, split left/right with a gap around the boresight, tapering
-- (arched) toward the extremes, numbered every 10deg. Matches
-- userclass.lua's _buildNavball() rung math exactly.
local startLat = math.ceil((pitch - PITCH_RANGE_DEG) / 5) * 5
for lat = startLat, pitch + PITCH_RANGE_DEG, 5 do
    local yy = bcy - (lat - pitch) * PITCH_PX_PER_DEG
    local baseLen = ((lat % 10 == 0) and 30 or 20) * NAVSCALE
    local angDist = math.min(math.abs(lat - pitch), PITCH_RANGE_DEG)
    local distFrac = angDist / PITCH_RANGE_DEG
    local taper = 1 - 0.22 * distFrac^2
    local len = baseLen * taper
    local rungPitchX = pitchX * (1 - 0.12 * distFrac^2)
    local capDir = (lat > 0) and 1 or ((lat < 0) and -1 or 0)
    local capLen = 6 * NAVSCALE
    local llx1, llx2 = bcx - rungPitchX - len, bcx - rungPitchX
    local rlx1, rlx2 = bcx + rungPitchX,       bcx + rungPitchX + len
    local isHorizon = (lat == 0)
    local cR = isHorizon and HORIZON_R or dmR
    local cG = isHorizon and HORIZON_G or dmG
    local cB = isHorizon and HORIZON_B or dmB
    local wid = isHorizon and 2.5 or 1.5

    line(llx1, yy, llx2, yy, wid, cR, cG, cB)
    line(rlx1, yy, rlx2, yy, wid, cR, cG, cB)
    if capDir ~= 0 then
        line(llx1, yy, llx1, yy + capDir*capLen, wid, cR, cG, cB)
        line(rlx2, yy, rlx2, yy + capDir*capLen, wid, cR, cG, cB)
    end
    if lat ~= 0 and lat % 10 == 0 then
        setNextTextAlign(L, AlignH_Right, AlignV_Middle)
        setNextFillColor(L, cR, cG, cB, 1)
        addText(L, fSmall, tostring(rnd(lat)), bcx - rungPitchX + 10*NAVSCALE, yy + 4*NAVSCALE)
        setNextTextAlign(L, AlignH_Left, AlignV_Middle)
        setNextFillColor(L, cR, cG, cB, 1)
        addText(L, fSmall, tostring(rnd(lat)), bcx + rungPitchX - 10*NAVSCALE, yy + 4*NAVSCALE)
    end
end

-- Heading ribbon: vertical ticks + 3-digit labels every 5deg either side of
-- current heading. True north gradients from house-dim to red as it scrolls
-- within 15deg of center.
local hdgY = bcy - PITCH_RANGE_DEG * PITCH_PX_PER_DEG - 40 * NAVSCALE
local baseHdg = rnd(heading / 5) * 5
for i = -HDG_SLOTS, HDG_SLOTS do
    local slotHdg = (baseHdg + i*5) % 360
    local rel = (baseHdg + i*5) - heading
    local sx = bcx + rel * YAW_PX_PER_DEG
    local dNorth = slotHdg > 180 and 360 - slotHdg or slotHdg
    local cR, cG, cB
    if dNorth <= 15 then
        cR, cG, cB = lerp3(1 - dNorth/15, dimR, dimG, dimB, 210, 60, 60)
    else
        cR, cG, cB = dmR, dmG, dmB
    end
    line(sx, hdgY, sx, hdgY + 10*NAVSCALE, 1.5, cR, cG, cB)
    setNextTextAlign(L, AlignH_Center, AlignV_Middle)
    setNextFillColor(L, cR, cG, cB, 1)
    addText(L, fSmall, string.format("%03d", rnd(slotHdg)), sx, hdgY - 6*NAVSCALE)
end

-- KSP-style prograde/retrograde/normal/anti-normal/radial-in/out markers.
-- userclass.lua precomputes each marker's {yaw,pitch} offset (nil if not
-- visible, i.e. >90deg off nose) and sends it as D.m.<key>.
local function marker(off, r, g, b, kind)
    if not off then return end
    local mx = bcx + off[1] * YAW_PX_PER_DEG
    local my = bcy - off[2] * PITCH_PX_PER_DEG
    local rad = 8 * NAVSCALE
    setNextStrokeWidth(L, 2)
    setNextStrokeColor(L, r, g, b, 1)
    addCircle(L, mx, my, rad)
    local function leg(angDeg, len)
        len = (len or 8) * NAVSCALE
        local a = math.rad(angDeg)
        local x1, y1 = mx + math.cos(a)*rad,       my + math.sin(a)*rad
        local x2, y2 = mx + math.cos(a)*(rad+len), my + math.sin(a)*(rad+len)
        line(x1, y1, x2, y2, 2, r, g, b)
    end
    if     kind == "prograde"   then leg(-90); leg(150); leg(30)
    elseif kind == "retrograde" then leg(-45); leg(45); leg(135); leg(225)
    elseif kind == "normal"     then leg(-90, 11)
    elseif kind == "antinormal" then leg(90, 11)
    elseif kind == "radialin"   then leg(0, 11)
    elseif kind == "radialout"  then leg(180, 11)
    end
end
local M = D.m or {}
marker(M.pg, 80/255, 220/255, 80/255,  "prograde")
marker(M.rg, 80/255, 220/255, 80/255,  "retrograde")
marker(M.ro, 210/255,110/255,230/255,  "radialout")
marker(M.ri, 210/255,110/255,230/255,  "radialin")
marker(M.no, 90/255, 170/255,240/255,  "normal")
marker(M.an, 90/255, 170/255,240/255,  "antinormal")

-- Left gauge: throttle (yellow->green fwd / yellow->red reverse). Right
-- gauge: G-force. Directional thrust arrows lit around the throttle bar
-- while measured acceleration on that ship-frame axis exceeds a small
-- noise threshold.
local barW, barH = 18*NAVSCALE, 120*NAVSCALE
local barY = bcy - 120*NAVSCALE
local barX = bcx - rungHalfW - 60*NAVSCALE

local function gaugeBar(x, y, w, h, pct, label, valueText, fR, fG, fB, hR, hG, hB)
    pct = math.max(0, math.min(1, pct))
    local fillH = rnd(h * pct)
    setNextFillColor(L, 20/255, 22/255, 26/255, 0.5)
    setNextStrokeColor(L, hR, hG, hB, 1); setNextStrokeWidth(L, 1.5)
    addBox(L, x, y, w, h)
    setNextFillColor(L, fR, fG, fB, 1)
    addBox(L, x, y + (h - fillH), w, fillH)
    setNextTextAlign(L, AlignH_Center, AlignV_Middle)
    setNextFillColor(L, hR, hG, hB, 1)
    addText(L, fSmall, label, x + w*0.5, y + h + 14*NAVSCALE)
    setNextTextAlign(L, AlignH_Center, AlignV_Middle)
    setNextFillColor(L, fR, fG, fB, 1)
    addText(L, fBig, valueText, x + w*0.5, y - 8*NAVSCALE)
end

local thr = math.max(-1, math.min(1, D.t or 0))
local thrR, thrG, thrB
if thr >= 0 then thrR, thrG, thrB = lerp3(math.min(1,thr), 230,210,40, 80,200,90)
else             thrR, thrG, thrB = lerp3(math.min(1,-thr), 230,210,40, 210,60,60) end
gaugeBar(barX, barY, barW, barH, math.abs(thr), "THROTTLE",
    string.format("%d%%", rnd(thr*100)), thrR, thrG, thrB, dmR, dmG, dmB)

do
    local aRight, aUp = D.ar or 0, D.au or 0
    local THRESH = 1.0
    local barCX = barX + barW*0.5
    local midY  = barY + barH*0.5
    local s = 8 * NAVSCALE
    local function tri(cx2, cy2, dir)
        setNextFillColor(L, brR, brG, brB, 1)
        if dir == "left" then
            addTriangle(L, cx2-s,cy2, cx2+s,cy2-s, cx2+s,cy2+s)
        elseif dir == "right" then
            addTriangle(L, cx2+s,cy2, cx2-s,cy2-s, cx2-s,cy2+s)
        elseif dir == "up" then
            addTriangle(L, cx2,cy2-s, cx2-s,cy2+s, cx2+s,cy2+s)
        else
            addTriangle(L, cx2,cy2+s, cx2-s,cy2-s, cx2+s,cy2-s)
        end
    end
    if aRight >  THRESH then tri(barX+barW+16*NAVSCALE, midY, "right") end
    if aRight < -THRESH then tri(barX-16*NAVSCALE,       midY, "left")  end
    if aUp    >  THRESH then tri(barCX, barY-30*NAVSCALE,      "up")   end
    if aUp    < -THRESH then tri(barCX, barY+barH+34*NAVSCALE, "down") end
end

local gForce = D.g or 0
local gPct = math.min(1, gForce / 3)
gaugeBar(bcx + rungHalfW + 42*NAVSCALE, barY, barW, barH, gPct, "G-FORCE",
    string.format("%.1fG", gForce), 220/255,160/255,60/255, dmR, dmG, dmB)

-- Speed / V-S readout boxes
local function readoutBox(cx, y, w, h, label, valueText, vR, vG, vB, hR, hG, hB)
    setNextFillColor(L, 10/255, 12/255, 16/255, 0.5)
    setNextStrokeColor(L, hR, hG, hB, 1); setNextStrokeWidth(L, 1.5)
    addBox(L, cx - w*0.5, y, w, h)
    setNextTextAlign(L, AlignH_Center, AlignV_Middle)
    setNextFillColor(L, hR, hG, hB, 1)
    addText(L, fSmall, label, cx, y - 5*NAVSCALE)
    setNextTextAlign(L, AlignH_Center, AlignV_Middle)
    setNextFillColor(L, vR, vG, vB, 1)
    addText(L, fBig, valueText, cx, y + h*0.5 + 6*NAVSCALE)
end
local boxW, boxH = 78*NAVSCALE, 28*NAVSCALE
readoutBox(bcx - rungHalfW - 60*NAVSCALE, bcy + 90*NAVSCALE, boxW, boxH, "SPEED",
    string.format("%d km/h", rnd(D.s or 0)), 80/255,220/255,80/255, dmR, dmG, dmB)
readoutBox(bcx + rungHalfW + 60*NAVSCALE, bcy + 90*NAVSCALE, boxW, boxH, "V/S",
    string.format("%+d m/s", rnd(D.v or 0)), 80/255,220/255,80/255, dmR, dmG, dmB)

-- Continuously live flight instrument - no idle throttling (unlike
-- SwitchPanel's click-driven cursor gate), refresh every frame.
requestAnimationFrame(1)
]==]

-- Own EMA/throttle state, deliberately separate from _buildNavball()'s
-- _smoothVel/_smoothAccel/_navSpeedMS - this runs on its own independent
-- cadence (not gated by _hudCycleState/_isFreeLook), so sharing state would
-- let both consumers apply the same exponential filter twice in one tick.
local function _navR1(x) return math.floor((x or 0) * 10 + 0.5) / 10 end
local function _navR2(x) return math.floor((x or 0) * 100 + 0.5) / 100 end

local function _sendNavballData()
    if not screenHud_1 then return end
    local now = DUSystem.getArkTime()
    local rate = hudTickRate or 0.0666667
    if _lastNavScreenSendTime and (now - _lastNavScreenSendTime) < rate then return end
    _lastNavScreenSendTime = now

    local pitch = adjustedPitch or 0
    local roll  = adjustedRoll or 0
    local fwd, right, up = _navBasis()
    local heading = _navHeadingDeg(fwd, up)

    local velVec, accVec
    do
        local okv, rawVel = pcall(function()
            return inAtmo and vec3(DUConstruct.getWorldVelocity()) or vec3(DUConstruct.getWorldAbsoluteVelocity())
        end)
        if okv and rawVel then
            _navScreenVel = _navScreenVel and (_navScreenVel + (rawVel - _navScreenVel) * 0.25) or rawVel
            velVec = _navScreenVel
        end
        local oka, rawAcc = pcall(function() return vec3(DUConstruct.getWorldAcceleration()) end)
        if oka and rawAcc then
            _navScreenAcc = _navScreenAcc and (_navScreenAcc + (rawAcc - _navScreenAcc) * 0.2) or rawAcc
            accVec = _navScreenAcc
        end
    end

    local m = {}
    if velVec and velVec:len() > 0.5 then
        local radialOut = up
        local normal = velVec:normalize():cross(radialOut)
        local haveNormal = normal:len() > 0.05
        if haveNormal then normal = normal:normalize() end
        local function addMarker(key, V)
            local yaw, ptch, vis = _navVecAngles(V, fwd, right, up)
            if vis then m[key] = { _navR1(yaw), _navR1(ptch) } end
        end
        addMarker("pg", velVec)
        addMarker("rg", -velVec)
        addMarker("ro", radialOut)
        addMarker("ri", -radialOut)
        if haveNormal then
            addMarker("no", normal)
            addMarker("an", -normal)
        end
    end

    local gForce   = accVec and (accVec:len() / 9.81) or 0
    local speedKmh = velVec and (velVec:len() * 3.6) or 0
    local vSpeedMs = velVec and velVec:dot(up) or 0
    local aRight   = accVec and accVec:dot(right) or 0
    local aUp      = accVec and accVec:dot(up) or 0

    local pr = notPvPZone and (SafeR or 130) or (PvPR or 255)
    local pg = notPvPZone and (SafeG or 224) or (PvPG or 0)
    local pb = notPvPZone and (SafeB or 255) or (PvPB or 0)

    local d = {
        p = _navR1(pitch), r = _navR1(roll), h = rnd(heading),
        t = _navR2(PlayerThrottle or 0), g = _navR2(gForce),
        s = rnd(speedKmh), v = _navR1(vSpeedMs), ar = _navR1(aRight), au = _navR1(aUp),
        pr = rnd(pr), pg = rnd(pg), pb = rnd(pb), m = m,
    }
    local ok, payload = pcall(json.encode, d)
    if ok then pcall(screenHud_1.setScriptInput, payload) end
end
]]--

--------------------------------------------------------------------------
--  Top status bar - VTOL/vertical mode, Torque Correction, Coupled Mode
--  indicator lights, plus ship mass and brake distance. Independent of
--  the navball above; drawn near the top of the screen.
--------------------------------------------------------------------------
-- Regular (equilateral) hexagon centred at (cx,cy) with radius r - vertices every 60 deg, matching the
-- SRT_controls buttons' getHexagonPoints so the HUD mode indicators and the GUI buttons share the same shape.
local function _hexPoints(cx, cy, r)
    return string.format("%d,%d %d,%d %d,%d %d,%d %d,%d %d,%d",
        rnd(cx+r),      rnd(cy),
        rnd(cx+r*0.5),  rnd(cy+r*0.866),
        rnd(cx-r*0.5),  rnd(cy+r*0.866),
        rnd(cx-r),      rnd(cy),
        rnd(cx-r*0.5),  rnd(cy-r*0.866),
        rnd(cx+r*0.5),  rnd(cy-r*0.866))
end

-- Elongated hexagon (top-left anchored, w x h box with angled ends) for the wider numeric value tabs.
local function _hexWide(x, y, w, h)
    local cut, yMid = h * 0.35, y + h*0.5
    return string.format("%d,%d %d,%d %d,%d %d,%d %d,%d %d,%d",
        rnd(x+cut), rnd(y), rnd(x+w-cut), rnd(y), rnd(x+w), rnd(yMid),
        rnd(x+w-cut), rnd(y+h), rnd(x+cut), rnd(y+h), rnd(x), rnd(yMid))
end

local function _buildTopStatusBar(bright, dim, dimmer)
    local cx = crx(960)
    local tabY  = cry(20)   -- tabs/buttons sit at the top
    local lineY = cry(64)   -- connecting line runs below them (no stems between)
    local parts = {}

    local LINE_HALF = 355
    parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
        rnd(cx-LINE_HALF), rnd(lineY), rnd(cx+LINE_HALF), rnd(lineY), dim)
    parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
        rnd(cx-LINE_HALF), rnd(lineY), rnd(cx-LINE_HALF-40), rnd(lineY-18), dim)
    parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
        rnd(cx+LINE_HALF), rnd(lineY), rnd(cx+LINE_HALF+40), rnd(lineY-18), dim)

    -- HONEYCOMB row: regular mode hexes alternate up/down and sit flush along a shared slanted edge (horizontal
    -- step 1.5R, vertical offset 0.866R), like the SRT_controls buttons; elongated numeric value tabs flank it.
    local HEX_R  = 28                 -- mode-hexagon radius (regular) - +20%
    local HEX_OY = HEX_R * 0.866      -- up/down offset so neighbours share a slanted edge
    local HEX_SX = HEX_R * 1.5 + 3    -- horizontal step (1.5R = flush, +small gap)
    local VW, VH = 202, 46            -- value-tab box (elongated) - +20%
    local cyHex  = tabY + 16          -- vertical centre of the row
    local yUp, yDn = cyHex - HEX_OY/2, cyHex + HEX_OY/2
    local function lightTab(x, y, label, on)
        local col = on and bright or "rgb(60,66,72)"
        local txtCol = on and "rgb(10,20,24)" or dim
        parts[#parts+1] = string.format('<polygon points="%s" fill="%s" fill-opacity="0.5" stroke="%s" stroke-width="1.5"/>',
            _hexPoints(x, y, HEX_R), col, dim)
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="14" fill="%s" text-anchor="middle">%s</text>',
            rnd(x), rnd(y+5), txtCol, label)
    end

    local function valueTab(x, label, valueText)
        parts[#parts+1] = string.format('<polygon points="%s" fill="rgb(14,18,22)" fill-opacity="0.5" stroke="%s" stroke-width="1.5"/>',
            _hexWide(x-VW/2, cyHex-VH/2, VW, VH), dim)
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="13" fill="%s" text-anchor="middle">%s</text>',
            rnd(x), rnd(cyHex-5), dim, label)
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="18" fill="%s" text-anchor="middle">%s</text>',
            rnd(x), rnd(cyHex+15), bright, valueText)
    end

    -- Brake-distance recompute throttled to 5Hz (stock ArchHUD refreshes its own at ~10Hz), reusing
    -- _buildNavball()'s already-smoothed speed from this same tick.
    local BRAKE_DIST_INTERVAL = 0.2  -- 5Hz
    local now = DUSystem.getArkTime()
    if not _lastBrakeCalcTime or (now - _lastBrakeCalcTime) >= BRAKE_DIST_INTERVAL then
        _lastBrakeCalcTime = now
        _lastBrakeDist = 0
        local speedMS = _navSpeedMS or 0
        if AP and AP.GetAutopilotBrakeDistanceAndTime then
            local okb, bd = pcall(AP.GetAutopilotBrakeDistanceAndTime, speedMS)
            if okb and bd then _lastBrakeDist = bd end
        end
    end
    local brakeDist = _lastBrakeDist or 0

    -- Five mode hexes alternating up/down (honeycomb), flanked by the elongated value tabs. LIN = Linear mode.
    lightTab(cx - 2*HEX_SX, yUp, "VTOL",   SRTVertHold and true or false)
    lightTab(cx - 1*HEX_SX, yDn, "CPLD",   SRTCoupled and true or false)
    lightTab(cx,            yUp, "LIN",    SRTLinear  and true or false)
    lightTab(cx + 1*HEX_SX, yDn, "GRD",    stablized  and true or false)
    lightTab(cx + 2*HEX_SX, yUp, "TRQ CR", _corrEnabled and true or false)
    -- Record each hex's click hitbox (screen-pixel centre + radius) so the AR
    -- cursor test in ExtraOnUpdate can fire the matching toggle. Same source
    -- coordinates as the lightTab draws above, so the boxes never drift from
    -- what's on screen. GRD is ArchHUD's own ground/altitude hold (option8),
    -- the others are our SRT mode toggles.
    _arModeBtns = {
        {x = cx - 2*HEX_SX, y = yUp, r = HEX_R, fn = cmdToggleVertHold},
        {x = cx - 1*HEX_SX, y = yDn, r = HEX_R, fn = cmdToggleCoupled},
        {x = cx,            y = yUp, r = HEX_R, fn = cmdToggleLinear},
        {x = cx + 1*HEX_SX, y = yDn, r = HEX_R, fn = function() CONTROL.startControl("option8") end},
        {x = cx + 2*HEX_SX, y = yUp, r = HEX_R, fn = toggleTorqueCorrection},
    }
    local vx = 2*HEX_SX + HEX_R + VW/2 + 6   -- value tabs just outside the honeycomb group
    valueTab(cx - vx, "BRAKE DIST", string.format("%d m", rnd(brakeDist)))
    local massT = (coreMass or 0) / 1000
    valueTab(cx + vx, "MASS", string.format("%.1f t", massT))

    -- VTOL heights: with Vertical Hold on, show the hover-engine height AND the VTOL stabilization altitude side by
    -- side, so the pilot sees the target they're holding/flying to. VTOL alt is _svhSet (the setpoint the flight-ctrl
    -- "VTOL Hold" slider and Alt+Space / Alt+C move); it falls back to the live altitude before the first capture.
    -- Tagged AGL or ALT to match whichever reference VTOL is currently holding.
    local infoY = lineY + 20
    if SRTVertHold then
        local hov  = math.floor((TargetHoverHeight or 0) + 0.5)
        local vAlt = math.floor((_svhSet or coreAltitude or 0) + 0.5)
        local vLbl = (_svhRef == "agl") and "AGL" or "ALT"
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="14" fill="%s" text-anchor="middle">HOVER %dm   |   VTOL %dm %s</text>',
            cx, rnd(infoY), bright, hov, vAlt, vLbl)
        infoY = infoY + 18
    end
    -- AP-active status marker (mirrors the SRT screen's "Autopilot online" / "VTOL AP online" line): a green
    -- label centred below the mode row whenever a flight is engaged. VTOL AP is called out distinctly.
    local apLabel = SRTHopAP and "VTOL AP ACTIVE"
        or ((Autopilot or VectorToTarget or spaceLaunch or IntoOrbit) and "AUTOPILOT ACTIVE" or nil)
    if apLabel then
        parts[#parts+1] = string.format('<text x="%d" y="%d" font-size="15" fill="rgb(60,230,120)" text-anchor="middle">%s</text>',
            cx, rnd(infoY), apLabel)
    end

    return table.concat(parts)
end

-- Mirror of the top bar's line/end-cap shell only - the top bar already
-- owns brake dist/VTOL/torque/coupled/mass, so this doesn't repeat them.
-- Orientation-aware: matches whichever layout _buildFuelWheel() (called
-- earlier this tick) chose based on fuelX/fuelY's position on screen -
-- a horizontal line under/over a side-by-side row, or a vertical line
-- beside a stacked column.
local function _buildBottomStatusBar(dim)
    -- Sized to frame however many fuel-wheel circles _buildFuelWheel() reported via
    -- _fuelWheelHalfSpan; this bar carries no buttons of its own, it just frames the wheel.
    local halfSpan = _fuelWheelHalfSpan or 100
    local parts = {}

    if _fuelWheelOrientation == "vertical" then
        local lineX = _fuelWheelLineX or crx(960)
        local cy = fuelY or 700
        -- Wing offset points toward the circles (away from center) on
        -- the perpendicular axis - mirrors the horizontal case's "down
        -- and outward" wings, just rotated 90 degrees.
        local perp = _fuelWheelLineOnNear and 18 or -18
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(lineX), rnd(cy-halfSpan), rnd(lineX), rnd(cy+halfSpan), dim)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(lineX), rnd(cy-halfSpan), rnd(lineX+perp), rnd(cy-halfSpan-40), dim)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(lineX), rnd(cy+halfSpan), rnd(lineX+perp), rnd(cy+halfSpan+40), dim)
    else
        local resY = ResolutionY or 1080
        local cx = fuelX or crx(960)
        -- Reads the exact lineY _buildFuelWheel() computed, so the bar
        -- and circles never drift out of sync. Falls back to a
        -- reasonable position if the fuel wheel hasn't run yet this
        -- session (e.g. still in free look, where it's skipped).
        local lineY = _fuelWheelLineY or (resY - resY*0.0045 - 77*2 - 3)
        local perp = _fuelWheelLineOnNear and 18 or -18
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(cx-halfSpan), rnd(lineY), rnd(cx+halfSpan), rnd(lineY), dim)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(cx-halfSpan), rnd(lineY), rnd(cx-halfSpan-40), rnd(lineY+perp), dim)
        parts[#parts+1] = string.format('<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="%s" stroke-width="1.5"/>',
            rnd(cx+halfSpan), rnd(lineY), rnd(cx+halfSpan+40), rnd(lineY+perp), dim)
    end

    return table.concat(parts)
end



-- Clickable top-bar mode hexes in the AR: hit-tests the ArchHUD cursor (simulatedX/simulatedY, the
-- same globals ArchHUD's own AR buttons use) against the _arModeBtns hexboxes and fires the toggle
-- on leftmouseclick. The hexes sit at the very top, so only a deliberately-raised free cursor can
-- reach them - that self-gates against accidental toggles without a free-look check.
function _arModeButtonClick()
    if not SRT_AR_MODEBTNS then return end
    if _hudCycleState ~= 1 then return end   -- custom SRT HUD (where the bar is drawn) only
    if not leftmouseclick then return end
    local btns = _arModeBtns
    if not btns or #btns == 0 then return end
    local curX = (simulatedX or 0) + (ResolutionX or 1920) / 2
    local curY = (simulatedY or 0) + (ResolutionY or 1080) / 2
    for _, b in ipairs(btns) do
        local dx, dy = curX - b.x, curY - b.y
        if (dx*dx + dy*dy) <= (b.r * b.r) then
            leftmouseclick = false          -- consume so hudclass CheckButtons doesn't double-act
            if b.fn then pcall(b.fn) end
            _sendDirty = true               -- push the new mode state to the PB/screens promptly
            return
        end
    end
end

function userBase.ExtraOnUpdate()
    _sendRoundNavballHTML()
    _sendSwitchPanelState()
    _arModeButtonClick()

    -- Radar widget in SRT HUD: ArchHUD opens the DU radar panel only from radarclass GetRadarHud, gated on
    -- `showHud`, and GetRadarHud itself only runs during the native hud render - both are OFF in SRT HUD, so the
    -- panel never opens. Drive it here (update thread - widgets are update-thread). GetRadarHud refreshes the
    -- contact count and handles the periscope + auto-close regardless of showHud; we then perform the OPEN it skips
    -- (toggleRadarPanel only actually opens when radarContacts>0, so this is a no-op when the sky is clear).
    -- Throttled ~2Hz. Only in the non-native HUD modes (in native mode ArchHUD's own render handles it).
    if RADAR and _hudCycleState ~= 0 then
        local nowR = DUSystem.getArkTime()
        if not _svhRadarT or nowR - _svhRadarT > 0.5 then
            _svhRadarT = nowR
            pcall(function() RADAR.GetRadarHud(0, 0, 0, 0) end)
            if radarPanelId == nil then pcall(function() RADAR.ToggleRadarPanel() end) end
        end
    end

    if _calibSavePending and not _calibTimerArmed then
        _calibTimerArmed = true
        sTimer("calibSave", 0.5)
    end
    -- Apply a pending Hover Height slider change here (per-tick Update
    -- context) rather than from setHudVar() (a receivedMsgHandler/network
    -- callback) - see the comment at setHudVar's TargetHoverHeight branch.
    if _pendingHoverHeightApply ~= nil then
        local v = _pendingHoverHeightApply
        _pendingHoverHeightApply = nil
        pcall(function() Nav.axisCommandManager:setTargetGroundAltitude(v) end)
    end
    -- Zero the mousewheel step size while a pilot screen's scrollable list is
    -- focused, so AP.changeSpd() (called from AP.APTick(), its own 0.0167s
    -- timer) computes a no-op change regardless of dispatch order - no race
    -- with onUpdate needed, since it's already zero before any scroll event
    -- fires. Also silences the keyboard speed-up/down hotkeys while active,
    -- since they share the same multiplier.
    if flagPilotScreenMWBlock and _mwBlockExpiry and DUSystem.getArkTime() > _mwBlockExpiry then
        flagPilotScreenMWBlock = false
        _mwBlockExpiry = nil
    end
    if flagPilotScreenMWBlock then
        if _origSpeedChangeLarge == nil then
            _origSpeedChangeLarge = speedChangeLarge
            local okRC, rcState = pcall(isRemote)
            srtLog("mwBlock suppress ON isRemote="..(okRC and tostring(rcState) or "err"), 0)
        end
        speedChangeLarge = 0
    elseif _origSpeedChangeLarge ~= nil then
        speedChangeLarge = _origSpeedChangeLarge
        _origSpeedChangeLarge = nil
    end

    -- Fast seat->PB heartbeat. Gated so we never emitter.send() twice in one tick (DU allows only
    -- one per tick): the wreck-log transfer and the deferred HudSettings resend are arbitrated as
    -- elseif branches below so neither competes with sendUpdate() for the same tick.
    if _pendingHudSettingsRequest and (not SRTEmitter or pendingWreckLog ~= nil) then
        if not _hsBlockedLogged then
            _hsBlockedLogged = true
            _dbg("[HudSettings] blocked: SRTEmitter="..tostring(SRTEmitter ~= nil)..
                " pendingWreckLog="..tostring(pendingWreckLog ~= nil))
        end
    else
        _hsBlockedLogged = false
    end
    if SRTEmitter and pendingWreckLog == nil then
        local now = DUSystem.getArkTime()
        if _pendingHudSettingsRequest then
            sendHudSettings()
            _pendingHudSettingsRequest = false
        elseif _pendingHudModeSend then
            sendHudModeChanged()
            _pendingHudModeSend = false
        elseif _sendDirty or (now - _lastSendTime >= SEND_INTERVAL) then
            sendUpdate()
            _lastSendTime = now
            _sendDirty = false
        elseif _emitterQueue and #_emitterQueue > 0 then
            -- Catch-all drain for srtLog()/sendWreckStats() etc - at most
            -- one send per tick, only when nothing higher-priority above
            -- needed to send this tick. Confirmed via live "Emitter can
            -- only send 1 message per run" errors that these previously
            -- uncoordinated direct sends were colliding with the
            -- heartbeat/settings/mode-change sends above.
            local _item = table.remove(_emitterQueue, 1)
            local _ok, _err = pcall(SRTEmitter.send, emitterChannel, _item)
            if not _ok then
                -- Put it back at the front so it isn't lost, retry next tick.
                table.insert(_emitterQueue, 1, _item)
            end
        end
    end
    if _hudCycleState == 1 then  -- SRTHUD
        -- hudtick() rebuilds `content` from scratch almost every tick, wiping our injection, so the
        -- inject+push below can't be skipped. What CAN be throttled is the expensive SVG rebuild,
        -- tied to hudTickRate (the same --export cadence stock ArchHUD's own hudTick timer uses).
        local hudRate = hudTickRate or 0.0666667
        local nowHud = DUSystem.getArkTime()
        local timeDue = not _lastHudRebuildTime or (nowHud - _lastHudRebuildTime) >= hudRate

        -- Change-detection gate (only checked once already due by time): skip the ~100+ trig/
        -- string.format calls in the full rebuild whenever pitch/roll/heading/speed are unchanged
        -- (ship holding still). Does NOT cover throttle/G-force, so those can lag until real motion.
        local dueForRebuild = false
        if timeDue then
            local EPS_SPEED = 0.03   -- m/s (~0.1 km/h)
            local EPS_ANGLE = 0.05   -- degrees
            local pitchNow = adjustedPitch or 0
            local rollNow  = adjustedRoll or 0
            local fwdChk, rightChk, upChk = _navBasis()
            local hdgNow = _navHeadingDeg(fwdChk, upChk)
            local okSpd, rawSpd = pcall(function()
                return inAtmo and vec3(DUConstruct.getWorldVelocity()) or vec3(DUConstruct.getWorldAbsoluteVelocity())
            end)
            local speedNow = (okSpd and rawSpd) and rawSpd:len() or (_navSpeedMS or 0)
            -- Entering/exiting free look must force a rebuild on its own, or the stale cached
            -- content keeps re-injecting while sitting still looking around. _forceHudFreeLook
            -- (the "Show HUD in Free Look" checkbox) makes this read as NOT in free look.
            local freeLookNow = _isFreeLook() and not _forceHudFreeLook

            dueForRebuild = not _lastRebuildSpeed
                or math.abs(speedNow - _lastRebuildSpeed) > EPS_SPEED
                or math.abs(pitchNow - _lastRebuildPitch) > EPS_ANGLE
                or math.abs(rollNow  - _lastRebuildRoll)  > EPS_ANGLE
                or math.abs(hdgNow   - _lastRebuildHdg)   > EPS_ANGLE
                or freeLookNow ~= _lastRebuildFreeLook
                or _hudVarsDirty

            if dueForRebuild then
                _lastRebuildSpeed, _lastRebuildPitch, _lastRebuildRoll, _lastRebuildHdg, _lastRebuildFreeLook =
                    speedNow, pitchNow, rollNow, hdgNow, freeLookNow
                _hudVarsDirty = false
            end
        end

        local FHUD = "<!--fhud-->"
        if content and not content:find(FHUD, 1, true) then
            if timeDue then
                _lastHudRebuildTime = nowHud

                local bright, dim, dimmer, dimR, dimG, dimB = _houseColors()

                -- Bars rebuild every hudRate tick (not epsilon-gated like the navball): they show
                -- state - torque/VTOL/coupled/mass/brake dist - that pitch/roll/speed can't detect.
                _cachedTopEl    = _buildTopStatusBar(bright, dim, dimmer)
                _cachedBottomEl = _buildBottomStatusBar(dim)
                -- Also every tick, not epsilon-gated: the marker's own rotation
                -- animates continuously, and a tracked contact can be moving
                -- even while the ship itself holds still.
                _cachedMarkerEl = _buildTacticalMarkerSVG()

                if dueForRebuild then
                    -- In free look, the central HUD (navball + fuel bars)
                    -- vanishes - only the top/bottom bars stay up - unless
                    -- _forceHudFreeLook (HUD settings panel's "Show HUD in
                    -- Free Look" checkbox) is set, in which case it stays
                    -- visible exactly as if not in free look at all.
                    _cachedFuelEl, _cachedNavEl = "", ""
                    if (not _isFreeLook()) or _forceHudFreeLook then
                        -- Fuel wheel kept on its own separate ~1Hz throttle
                        -- (tank fill % only actually changes on ArchHUD's
                        -- own slow refresh cadence anyway, see
                        -- _fetchTankPct) - can be much slower than hudRate,
                        -- so it isn't merged into it.
                        local FUEL_WHEEL_INTERVAL = 1.0
                        local nowFuel = DUSystem.getArkTime()
                        if not _lastFuelWheelTime or (nowFuel - _lastFuelWheelTime) >= FUEL_WHEEL_INTERVAL then
                            _lastFuelWheelTime = nowFuel
                            _lastFuelWheelSVG = _buildFuelWheel()
                        end
                        _cachedFuelEl = _lastFuelWheelSVG or ""
                        _cachedNavEl  = _buildNavball(bright, dim, dimmer, dimR, dimG, dimB)
                    end
                end
            end
            local repl = FHUD .. (_cachedFuelEl or "") .. (_cachedNavEl or "") ..
                         (_cachedTopEl or "") .. (_cachedBottomEl or "") .. (_cachedMarkerEl or "") .. "</svg></body>"
            content = content:gsub("</svg></body>", function() return repl end, 1)
        end
        -- baseclass.lua's onUpdate() already compared content to LastContent and
        -- called s.setScreen() for this tick BEFORE calling us, so our injection
        -- above is always one step too late for that comparison. Push it
        -- ourselves every tick so the (possibly cached) custom elements are
        -- always what's actually on screen, regardless of ArchHUD's own stale
        -- LastContent bookkeeping this tick.
        if content then DUSystem.setScreen(content) end
    elseif userScreen ~= nil then
        userScreen = nil
    end
end

-- Four-step empirical calibration. The ship yaws automatically during each
-- measurement run - no user input required once the countdown ends.
--   Step 1 - level+still wait -> 3s countdown -> auto-yaw baseline run  (K=0)
--   Step 2 - level+still wait -> 3s countdown -> auto-yaw test run      (K=KTEST)
--            -> linear interpolation gives initial f_opt
--   Step 3 - level+still wait -> 3s countdown -> auto-yaw verify run    (K=f_opt*0.5)
--            -> refined zero-crossing from (K=0,C0) and (K_probe,C2)
--   Step 4 - final values printed and saved
--
-- /torquecorrection toggles the correction on/off without losing saved values.

local _calib          = nil    -- nil = idle
local CALIB_PREP      = 3.0    -- countdown seconds once alignment achieved
local CALIB_YAW_CMD   = -1.0   -- yaw command injected during runs; negative = yaw right in DU convention
local CALIB_INIT_PROBE = 0.04  -- first secant probe K (applied to both axes simultaneously)
local CALIB_MAX_ITER   = 7     -- max refinement passes after verify (baseline+probe+verify+refines)
local CALIB_ROLL_THRESH   = 2.0   -- alignment: max roll from horizon (degrees)
local CALIB_ANGVEL_THRESH = 0.015 -- alignment: max angular velocity (rad/s)
local CALIB_TRIVIAL_THRESH = 0.001 -- trivial: below this at baseline -> no correction needed (rad/rad)
local CALIB_CONV_THRESH   = 0.020 -- convergence: residual below this -> calibration done (rad/rad)
local CALIB_ALIGN_PRINT   = 2.0  -- feedback interval while waiting (seconds)
local CALIB_LAND_THRESH   = 15.0 -- AGL below which we consider the ship landed (m)
local CALIB_TILT_ABORT    = 75.0 -- abort a run if total tilt from level exceeds this (degrees)


local function cPrint(msg) DUSystem.print("[TorqueCalib] " .. tostring(msg)) end

-- Returns roll angle from horizon in degrees (0 = level).
-- Uses worldVertical - the ArchHUD global set by apclass.onFlush (points DOWN).
local function horizonRollDeg()
    if not worldVertical or worldVertical:len() < 0.01 then return 0 end
    local worldUp = -(worldVertical:normalize())
    local shipUp  = vec3(DUConstruct.getWorldOrientationUp())
    local shipFwd = vec3(DUConstruct.getWorldOrientationForward())
    local suPerp  = shipUp  - shipFwd * shipUp:dot(shipFwd)
    local wuPerp  = worldUp - shipFwd * worldUp:dot(shipFwd)
    local ls = suPerp:len(); local lw = wuPerp:len()
    if ls < 0.001 or lw < 0.001 then return 0 end
    local cosA = math.max(-1, math.min(1, (suPerp/ls):dot(wuPerp/lw)))
    return math.deg(math.acos(cosA))
end

-- Total tilt from level in degrees regardless of direction (roll+pitch combined).
local function totalTiltDeg()
    if not worldVertical or worldVertical:len() < 0.01 then return 0 end
    local worldUp = -(worldVertical:normalize())
    local shipUp  = vec3(DUConstruct.getWorldOrientationUp())
    local cosA = math.max(-1, math.min(1, worldUp:dot(shipUp)))
    return math.deg(math.acos(cosA))
end

-- True if ship appears to be sitting on the ground (AGL low + nearly motionless).
local function isLanded()
    local agl   = abvGndDet or 9999
    local speed = velMag    or 0
    local omega = vec3(DUConstruct.getWorldAngularVelocity()):len()
    return agl >= 0 and agl < CALIB_LAND_THRESH and speed < 1.0 and omega < 0.05
end

function toggleTorqueCorrection()
    if _corrEnabled then
        _savedYRF = yawRollFactor
        _savedYPF = yawPitchFactor
        yawRollFactor  = 0.0
        yawPitchFactor = 0.0
        _corrEnabled   = false
        if SRTDB then SRTDB.setStringValue("corrEnabled", "false") end
        cPrint("Correction: OFF  (saved: roll=" ..
            string.format("%+.4f", _savedYRF) .. "  pitch=" ..
            string.format("%+.4f", _savedYPF) .. ")")
    elseif _savedYRF == 0.0 and _savedYPF == 0.0 then
        cPrint("Correction: no saved values - calibrate first (hold button 2s).")
    else
        yawRollFactor  = _savedYRF
        yawPitchFactor = _savedYPF
        _corrEnabled   = true
        if SRTDB then SRTDB.setStringValue("corrEnabled", "true") end
        cPrint("Correction: ON   roll=" ..
            string.format("%+.4f", yawRollFactor) .. "  pitch=" ..
            string.format("%+.4f", yawPitchFactor))
    end
end

function startTorqueCalibration()
    -- Clear a leftover brake-landing (e.g. after a VTOL/G landing test): the executor aborts instantly on
    -- BrakeLanding, so without this the calibration "starts" then dies before it ever runs.
    if BrakeLanding then BrakeLanding = false; cPrint("(cleared leftover brake-landing)") end
    if isLanded() then
        cPrint("ERROR: Ship appears to be landed (AGL=" ..
            string.format("%.1f", abvGndDet or 0) .. "m).")
        cPrint("Hover above flat ground or go to space, then try again.")
        return
    end
    if (Autopilot or VectorToTarget or spaceLaunch or IntoOrbit) then
        cPrint("ERROR: Cannot calibrate while AP is active.")
        return
    end
    if currentSpeedKmh() >= 200 then
        cPrint(string.format("ERROR: Speed %.0f km/h exceeds 200 limit - hover or stop first.", currentSpeedKmh()))
        return
    end
    yawRollFactor  = 0.0
    yawPitchFactor = 0.0
    _corrEnabled   = true
    _calib = {
        state      = "align_baseline",
        prevTime   = DUSystem.getArkTime(),
        phaseStart = DUSystem.getArkTime(),
        lastPrint  = -CALIB_ALIGN_PRINT,
        lastSec    = -99,
        sumYaw=0, sumRoll=0, sumPitch=0,
        baseRoll=nil, basePitch=nil,
        -- secant state (sequential: roll axis probed first, pitch axis second)
        C0_yr=nil, C0_yp=nil,              -- baseline residuals at K=0
        K_probe_yr=CALIB_INIT_PROBE, K_probe_yp=CALIB_INIT_PROBE,
        C1_yr=nil, C1_yp=nil,              -- probe residuals (per-axis)
        K_est_yr=nil, K_est_yp=nil,        -- secant K* estimates
        yr_trivial=false, yp_trivial=false,
        iteration=0,
        prevSpinupYaw=nil, prevYawRate=nil, prevRollRate=nil, prevPitchRate=nil, earlyEnd=false,
    }
    _sendDirty = true
    cPrint("=== Yaw Torque Coupling Calibration ===")
    cPrint("WARNING: Fly over flat, open terrain - ship will yaw hard and may bank up to 45 deg.")
    cPrint("Auto-yaw runs, ArchHUD holds attitude. No pilot input needed during runs.")
    cPrint("Baseline (K=0): fly level and settle.")
    cPrint(string.format("Waiting for: roll/pitch < %.0f deg  |  w < %.2f rad/s",
        CALIB_ROLL_THRESH, CALIB_ANGVEL_THRESH))
end

-- Shared transition tables for align->prep and prep->run states.
local _alignNext = {
    align_baseline="prep_baseline",
    align_probe_yr="prep_probe_yr",  -- roll probe: K_yr=INIT, K_yp=0
    align_probe_yp="prep_probe_yp",  -- pitch probe: K_yr=K*_yr, K_yp=INIT
    align_verify  ="prep_verify",
    align_refine  ="prep_refine",
}
local _prepNext = {
    prep_baseline="run_baseline",
    prep_probe_yr="run_probe_yr",
    prep_probe_yp="run_probe_yp",
    prep_verify  ="run_verify",
    prep_refine  ="run_refine",
}
-- Run time per phase (seconds).
local _phaseRunTime = {
    run_baseline=2.0, run_probe_yr=2.0, run_probe_yp=2.0,
    run_verify=3.0, run_refine=4.0,
}

function userBase.ExtraOnFlush()
    local _hb = time or DUSystem.getArkTime()
    if not _svhHbT or _hb - _svhHbT > 2 then _svhHbT = _hb
        _dbgV("[SVH] flush-heartbeat  VertHold=" .. tostring(SRTVertHold)) end
    -- Backstop: never let ArchHUD's native renderer run while an autonomous SRT HUD / no-HUD mode is selected.
    -- A stray showHud=true (widget key, settings menu, ...) double-renders over the SRT HUD and blows the CPU
    -- budget -> shutdown. Enforce it every tick regardless of how it got set.
    if _hudCycleState ~= 0 and showHud then showHud = false end
    -- (No "stop the hop when Autopilot/VectorToTarget is true" check here: the hop clears those every tick and the
    -- tactical-map/AP re-asserts them, so such a check misfires every tick - it stopped the hop and zeroed the pilot
    -- throttle continuously. The hop is stopped by Toggle AP / Alt+4 - both intercepted in the AP.ToggleAutopilot
    -- wrap in ExtraOnStart - or by its own toggle (cmdToggleHopAP) / Reset Dest instead.)
    -- Auto-engage the VTOL AP hop: if you're in VTOL and ArchHUD's AP gets engaged to a destination (Set AP /
    -- Toggle AP), take over with turn-to-face + fly instead of its aero circling. Rising edge only (the hop
    -- clears Autopilot after this, so it fires once); flags only here, no nav calls from the flush thread.
    if SRTVertHold and not SRTHopAP and (Autopilot or VectorToTarget)
       and (AutopilotTargetCoords or (CustomTarget and CustomTarget.position)) then
        SRTHopAP = true; CollisionSystem = true; stablized = true   -- GRD on for the flight (indicators reflect it)
        _svhHopTarget = nil; _svhHopLanding = nil; _svhHopStopping = nil
        _dbg("[SRT-A] VTOL AP HOP auto-engaged (destination set in VTOL)")
    end
    -- SRT Vertical Hold override (gated; inert unless the pilot toggled it on). Runs after AP.onFlush.
    if SRTVertHold then
        local ok, err = pcall(_svhControl)
        if not ok then DUSystem.print("[SVH] ERROR: " .. tostring(err)); SRTVertHold = false; upAmount = 0 end
        if SRTLinear then pcall(_svhLevel) end   -- Linear: yaw from A/D + hold the ship level (after _svhControl)
        if SRTHopAP then pcall(_svhHopControl) end   -- VTOL AP hop: turn-to-face + fly to the target (after _svhControl)
    elseif SRTCoupled and not inAtmo then
        -- CPLD in SPACE with VTOL off: coast-brake to a full stop in any flight mode (no vertical hold).
        pcall(_svhHorizBrake)
    end
    -- After a VTOL AP hop lands, ArchHUD finishes BrakeLanding and leaves BrakeIsOn = "BL Complete" (which the HUD
    -- renders as a stuck "Brake Engaged BL Complete" line). Return to VTOL so the pilot can take straight back off,
    -- and clear that leftover brake state/message. Fires once, on the tick BrakeLanding drops back to false.
    if _svhRestoreVTOL and not BrakeLanding then
        _svhRestoreVTOL = false
        if type(BrakeIsOn) == "string" then BrakeIsOn = false end
        if not SRTVertHold then cmdToggleVertHold() end
    end
    -- After a brake landing the gear is down, so apclass:1337 keeps commanding the vertical DOWN to plant the ship
    -- on its gear (its gate: GearExtended and (abvGndDet-3) < LandingGearGroundHeight) - which runs the downward
    -- thrusters indefinitely. Once the ship is at REST there (velMag<1) and the pilot isn't taking off, zero the
    -- vertical command so the thrusters shut off; gravity + the gear hold it. Runs after the mode dispatch (so it
    -- overrides VTOL's own hover) and after ap.onFlush (so it overrides 1337). The descent (velMag>1) is untouched,
    -- and NOT during BrakeLanding itself - in atmo upAmount=0 means HOVER (gravity-comp), which stalled the
    -- brake-landing descent; only cut the vertical once the landing is DONE (BrakeLanding cleared) and at rest.
    if not BrakeLanding and GearExtended and not _svhHoverUp and not _svhHoverDn
       and (abvGndDet or -1) >= 0 and ((abvGndDet or 9999) - 3) < (LandingGearGroundHeight or 5) and (velMag or 0) < 1 then
        upAmount = 0
        local nc = Nav and Nav.axisCommandManager
        if nc and axisCommandId then
            pcall(function() nc:updateCommandFromActionStart(axisCommandId.vertical, 0) end)
            pcall(function() nc:setThrottleCommand(axisCommandId.vertical, 0) end)
        end
    end
    if not _calib then return end

    -- Abort if the AP has entered brake-landing mode (G key or BL button).
    if BrakeLanding then
        _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil
        cPrint("Calibration aborted - brake landing active.")
        _sendDirty=true; return
    end
    if (Autopilot or VectorToTarget or spaceLaunch or IntoOrbit) then
        _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil
        cPrint("Calibration aborted - AP engaged.")
        _sendDirty=true; return
    end
    if currentSpeedKmh() >= 200 then
        _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil
        cPrint(string.format("Calibration aborted - speed %.0f km/h > 200 limit.", currentSpeedKmh()))
        _sendDirty=true; return
    end

    local now = DUSystem.getArkTime()
    local dt  = math.max(0, math.min(0.1, now - _calib.prevTime))
    _calib.prevTime = now

    if _alignNext[_calib.state] then
        if isLanded() then
            cPrint("ABORT: Ship has landed (AGL=" ..
                string.format("%.1f", abvGndDet or 0) .. "m). Calibration cancelled.")
            _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil; return
        end

        local rollDeg   = horizonRollDeg()
        local pitchDeg  = math.abs(adjustedPitch or 0)
        local angVelMag = vec3(DUConstruct.getWorldAngularVelocity()):len()
        local rollOK    = rollDeg   < CALIB_ROLL_THRESH
        local pitchOK   = pitchDeg  < CALIB_ROLL_THRESH
        local angVelOK  = angVelMag < CALIB_ANGVEL_THRESH

        if now - _calib.lastPrint >= CALIB_ALIGN_PRINT then
            _calib.lastPrint = now
            if rollOK and pitchOK and angVelOK then
                cPrint("Ship is level and settled - starting countdown!")
            else
                local issues = {}
                if not rollOK   then issues[#issues+1] = string.format("roll=%.1f deg (need <%.0f)",  rollDeg,  CALIB_ROLL_THRESH) end
                if not pitchOK  then issues[#issues+1] = string.format("pitch=%.1f deg (need <%.0f)", pitchDeg, CALIB_ROLL_THRESH) end
                if not angVelOK then issues[#issues+1] = string.format("w=%.3f rad/s (need <%.2f)",   angVelMag, CALIB_ANGVEL_THRESH) end
                cPrint("Waiting: " .. table.concat(issues, "  |  "))
            end
        end

        if rollOK and pitchOK and angVelOK then
            _calib.state      = _alignNext[_calib.state]
            _calib.phaseStart = now
            _calib.lastSec    = -99
        end
        return
    end

    if _prepNext[_calib.state] then
        local elapsed = now - _calib.phaseStart
        local secLeft = math.ceil(CALIB_PREP - elapsed)
        if secLeft ~= _calib.lastSec and secLeft > 0 then
            cPrint(secLeft .. "...")
            _calib.lastSec = secLeft
        end
        if elapsed >= CALIB_PREP then
            local nextState = _prepNext[_calib.state]
            _calib.state        = nextState
            _calib.phaseStart   = now
            _calib.measureStart = now
            _calib.prevTime     = now
            _calib.sumYaw=0; _calib.sumRoll=0; _calib.sumPitch=0
            _calib.baseRoll=nil; _calib.basePitch=nil
            _calib.lastSec      = -99
            _calibForceYaw      = CALIB_YAW_CMD
            _calib.prevSpinupYaw     = nil
            _calib.prevYawRate       = nil
            _calib.earlyEnd          = false
            _calib.runTime = _phaseRunTime[nextState] or 2.0
            if nextState == "run_probe_yr" then
                yawRollFactor  = _calib.K_probe_yr  -- CALIB_INIT_PROBE
                yawPitchFactor = 0                   -- no pitch correction during roll probe
                cPrint(string.format("Roll probe: K_yr=%.4f K_yp=0. %.0fs.", _calib.K_probe_yr, _calib.runTime))
            elseif nextState == "run_probe_yp" then
                yawRollFactor  = _calib.K_est_yr    -- roll corrected
                yawPitchFactor = _calib.K_probe_yp  -- CALIB_INIT_PROBE
                cPrint(string.format("Pitch probe: K_yr=%.4f K_yp=%.4f. %.0fs.", _calib.K_est_yr, _calib.K_probe_yp, _calib.runTime))
            elseif nextState == "run_verify" or nextState == "run_refine" then
                yawRollFactor  = _calib.K_est_yr
                yawPitchFactor = _calib.K_est_yp
                local label = nextState == "run_verify" and "Verify" or "Refine"
                cPrint(string.format("%s K=%.4f/%.4f. %.0fs measurement.",
                    label, _calib.K_est_yr, _calib.K_est_yp, _calib.runTime))
            else  -- run_baseline
                cPrint(string.format("Auto-yaw started - %.0fs measurement. Maintain altitude, no roll/pitch input needed.",
                    _calib.runTime))
            end
        end
        return
    end

    local runStates = { run_baseline=true, run_probe_yr=true, run_probe_yp=true, run_verify=true, run_refine=true }
    if runStates[_calib.state] then

        local angVel    = vec3(DUConstruct.getWorldAngularVelocity())
        local angVelMag = angVel:len()
        local yawRate   = angVel:dot(vec3(DUConstruct.getWorldOrientationUp()))
        local rollRate  = angVel:dot(vec3(DUConstruct.getWorldOrientationForward()))
        local pitchRate = angVel:dot(vec3(DUConstruct.getWorldOrientationRight()))
        local measuring = now >= _calib.measureStart

        -- Collision detection: sudden angular jerk on an unexpected axis.
        -- Yaw jerk in the commanded direction is the expected thrust response and is exempt.
        -- Only cross-axis (roll/pitch) jerks and counter-direction yaw jerks count.
        if _calib.prevYawRate ~= nil and dt > 0 then
            local dYaw   = (yawRate   - _calib.prevYawRate)   / dt
            local dRoll  = (rollRate  - _calib.prevRollRate)   / dt
            local dPitch = (pitchRate - _calib.prevPitchRate)  / dt
            local yawJerk = (_calibForceYaw ~= 0 and dYaw * _calibForceYaw > 0) and 0 or math.abs(dYaw)
            local angJerk = math.max(yawJerk, math.abs(dRoll), math.abs(dPitch))
            if angJerk > 2.0 then
                _calibForceYaw = 0
                local nonBaseline = (_calib.state == "run_probe_yr" or
                                     _calib.state == "run_probe_yp" or
                                     _calib.state == "run_verify" or
                                     _calib.state == "run_refine")
                if nonBaseline and measuring and math.abs(_calib.sumYaw) >= 0.05 then
                    -- Enough partial data: commit it - earlyEnd causes the accumulation block
                    -- below to be skipped and fall through to end-of-run processing.
                    _calib.earlyEnd = true
                    cPrint(string.format("COLLISION (jerk %.1f) - committing %.1fs of partial data.",
                        angJerk, math.max(0, now - _calib.measureStart)))
                elseif _calib.state == "run_probe_yr" then
                    _calib.K_probe_yr = math.max(0.005, _calib.K_probe_yr / 2)
                    yawRollFactor = 0; yawPitchFactor = 0
                    cPrint(string.format("COLLISION (jerk %.1f) - roll probe too aggressive. Halved to K_yr=%.4f.", angJerk, _calib.K_probe_yr))
                    _calib.sumYaw=0; _calib.sumRoll=0; _calib.sumPitch=0; _calib.prevYawRate=nil
                    _calib.state="align_probe_yr"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
                    return
                elseif _calib.state == "run_probe_yp" then
                    _calib.K_probe_yp = math.max(0.005, _calib.K_probe_yp / 2)
                    yawRollFactor=0; yawPitchFactor=0
                    cPrint(string.format("COLLISION (jerk %.1f) - pitch probe too aggressive. Halved to K_yp=%.4f.", angJerk, _calib.K_probe_yp))
                    _calib.sumYaw=0; _calib.sumRoll=0; _calib.sumPitch=0; _calib.prevYawRate=nil
                    _calib.state="align_probe_yp"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
                    return
                elseif nonBaseline then
                    yawRollFactor=0; yawPitchFactor=0
                    cPrint(string.format("COLLISION (jerk %.1f) - no data, retrying alignment.", angJerk))
                    _calib.sumYaw=0; _calib.sumRoll=0; _calib.sumPitch=0; _calib.prevYawRate=nil
                    local retry = { run_verify="align_verify", run_refine="align_refine" }
                    _calib.state=retry[_calib.state]; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
                    return
                else
                    -- run_baseline: try to salvage C0 from whatever data we have.
                    -- Priority order:
                    --   1. Accumulated measurement sums (most reliable)
                    --   2. Pre-collision spinup rates (stable, from prior frame)
                    --   3. Instantaneous rates at collision moment (chaotic - last resort)
                    -- The uncorrected run is the most dangerous; skip back to it as rarely as possible.
                    local C0yr_est, C0yp_est
                    local spinYaw = _calib.prevSpinupYaw
                    if measuring and math.abs(_calib.sumYaw) >= 0.05 then
                        C0yr_est = -_calib.sumRoll  / _calib.sumYaw
                        C0yp_est =  _calib.sumPitch / _calib.sumYaw
                        cPrint(string.format("COLLISION (jerk %.1f) - partial baseline (sumYaw=%.2f).", angJerk, _calib.sumYaw))
                    elseif spinYaw and math.abs(spinYaw) >= 0.10
                           and spinYaw * CALIB_YAW_CMD > 0 then
                        -- Use rates from the frame BEFORE the collision - not chaotic.
                        C0yr_est = math.max(-5, math.min(5, (_calib.prevSpinupRoll  or 0) / spinYaw))
                        C0yp_est = math.max(-5, math.min(5, (_calib.prevSpinupPitch or 0) / spinYaw))
                        cPrint(string.format("COLLISION (jerk %.1f) - using pre-collision spinup rates (yaw=%.3f).", angJerk, spinYaw))
                    else
                        cPrint(string.format("COLLISION (jerk %.1f) - no usable yaw data, aborting calibration.", angJerk))
                        cPrint("Ensure the ship is in cruise flight (not stationary hover) and heading lock allows yaw.")
                        _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil; return
                    end
                    _calib.sumYaw=0; _calib.sumRoll=0; _calib.sumPitch=0
                    _calib.prevYawRate = nil
                    if C0yr_est then
                        -- Enough info to skip baseline - init secant from partial data.
                        cPrint(string.format("  C0 est: roll/yaw=%+.4f  pitch/yaw=%+.4f", C0yr_est, C0yp_est))
                        _calib.C0_yr = C0yr_est; _calib.C0_yp = C0yp_est
                        _calib.yr_trivial = math.abs(C0yr_est) < CALIB_TRIVIAL_THRESH
                        _calib.yp_trivial = math.abs(C0yp_est) < CALIB_TRIVIAL_THRESH
                        _calib.K_probe_yr = _calib.yr_trivial and 0 or CALIB_INIT_PROBE
                        _calib.K_probe_yp = CALIB_INIT_PROBE
                        yawRollFactor = 0; yawPitchFactor = 0
                        _calib.state     = "align_probe_yr"
                        _calib.lastPrint = -CALIB_ALIGN_PRINT
                        _calib.retried   = false
                        cPrint(string.format("Skipping to roll probe - K_yr=%.4f.", _calib.K_probe_yr))
                    else
                        -- No yaw at all yet: genuinely need to retry baseline.
                        cPrint(string.format("COLLISION (jerk %.1f) - no yaw yet, retrying baseline.", angJerk))
                        _calib.state     = "align_baseline"
                        _calib.lastPrint = -CALIB_ALIGN_PRINT
                        _calib.retried   = false
                    end
                    return
                end
            end
        end
        _calib.prevYawRate   = yawRate
        _calib.prevRollRate  = rollRate
        _calib.prevPitchRate = pitchRate

        -- Tilt check: if we have enough data, commit it as an early run end.
        -- The reversed coupling ratio from over-correction naturally drives K* downward.
        -- If we're still in spinup or have no data yet, re-level and retry instead.
        local tilt = totalTiltDeg()
        if tilt > CALIB_TILT_ABORT then
            _calibForceYaw = 0
            if measuring and math.abs(_calib.sumYaw) >= 0.05 then
                _calib.earlyEnd = true
                cPrint(string.format("Tilt %.0f deg - committing %.1fs of partial data.",
                    tilt, math.max(0, now - _calib.measureStart)))
            else
                cPrint(string.format("Tilt %.0f deg before enough data - re-leveling and retrying.", tilt))
                local retryAlign = { run_baseline="align_baseline",
                                      run_probe_yr="align_probe_yr", run_probe_yp="align_probe_yp",
                                      run_verify="align_verify",     run_refine="align_refine" }
                _calib.state     = retryAlign[_calib.state]
                _calib.lastPrint = -CALIB_ALIGN_PRINT
                _calib.retried   = false
                return
            end
        end

        if not _calib.earlyEnd then
            local measElapsed = now - _calib.measureStart
            if measuring then
                if _calib.baseRoll == nil then
                    if adjustedRoll ~= nil then
                        _calib.baseRoll  = adjustedRoll
                        _calib.basePitch = adjustedPitch
                        _calib.useRates  = false
                    else
                        -- adjustedRoll unavailable (apclass not setting it). Fall back to
                        -- integrating rollRate/pitchRate directly. Units become rad instead
                        -- of radÃ‚Â·s but Cyr = sumRoll/sumYaw stays dimensionless either way.
                        _calib.baseRoll  = 0
                        _calib.basePitch = 0
                        _calib.useRates  = true
                        cPrint("WARNING: adjustedRoll=nil - switching to rollRate/pitchRate integration.")
                    end
                end
                _calib.sumYaw = _calib.sumYaw + yawRate * dt
                if _calib.useRates then
                    _calib.sumRoll  = _calib.sumRoll  + rollRate  * dt
                    _calib.sumPitch = _calib.sumPitch + pitchRate * dt
                else
                    _calib.sumRoll  = _calib.sumRoll  + math.rad(adjustedRoll  - _calib.baseRoll)  * dt
                    _calib.sumPitch = _calib.sumPitch + math.rad(adjustedPitch - _calib.basePitch) * dt
                end
            end

            local secKey = math.floor(measElapsed)
            if secKey ~= _calib.lastSec and measuring then
                _calib.lastSec = secKey
                if _calib.useRates then
                    cPrint(string.format("t=%.0f/%.0fs  yaw=%+.3f  rollRate=%+.4f  pitchRate=%+.4f",
                        measElapsed, _calib.runTime, yawRate, rollRate, pitchRate))
                else
                    local dRoll  = _calib.baseRoll  and (adjustedRoll  - _calib.baseRoll)  or 0
                    local dPitch = _calib.basePitch and (adjustedPitch - _calib.basePitch) or 0
                    cPrint(string.format("t=%.0f/%.0fs  yaw=%+.3f  roll=%.2f deg [abs=%.2f]  pitch=%.2f deg [abs=%.2f]",
                        measElapsed, _calib.runTime, yawRate,
                        dRoll, adjustedRoll or -999, dPitch, adjustedPitch or -999))
                end
            end

            if measElapsed < _calib.runTime then return end
        end

        _calib.earlyEnd = false
        _calibForceYaw = 0
        if math.abs(_calib.sumYaw) < 0.05 then
            if _calib.retried then
                cPrint("ERROR: Insufficient yaw rate again - AP may be fighting yaw. Aborting.")
                _calibForceYaw=0; yawRollFactor=0; yawPitchFactor=0; _calib=nil; return
            end
            local retryAlign = { run_baseline="align_baseline",
                                  run_probe_yr="align_probe_yr", run_probe_yp="align_probe_yp",
                                  run_verify="align_verify",     run_refine="align_refine" }
            _calib.retried   = true
            _calib.state     = retryAlign[_calib.state]
            _calib.lastPrint = -CALIB_ALIGN_PRINT
            cPrint("WARNING: Insufficient yaw measured - ship may be fighting auto-yaw.")
            cPrint("Re-level, settle, and one retry will run.")
            return
        end

        local Cyr = -_calib.sumRoll  / _calib.sumYaw
        local Cyp =  _calib.sumPitch / _calib.sumYaw
        cPrint(string.format("Run result  roll/yaw=%+.4f  pitch/yaw=%+.4f", Cyr, Cyp))

        -- Secant helper: K* = -C0*K1/(C1-C0). Returns nil if effect too small.
        local function secantAxis(trivial, C0, K1, C1)
            if trivial then return 0 end
            local dC = C1 - C0
            if math.abs(dC) < 0.05 * math.abs(C0) then return nil end
            return math.max(-3, math.min(3, -C0 * K1 / dC))
        end
        local function finalizeCalib(fyr, fyp, passes)
            yawRollFactor=fyr; yawPitchFactor=fyp
            _savedYRF=fyr; _savedYPF=fyp; _corrEnabled=true
            cPrint(string.format("=== CALIBRATION DONE (%d passes) ===", passes))
            cPrint(string.format("yawRollFactor  = %+.4f", fyr))
            cPrint(string.format("yawPitchFactor = %+.4f", fyp))
            if SRTDB then
                _calibSavePending = {yr=fyr, yp=fyp, corrEnabled=true}
                cPrint("Calibration values queued - saving to DB...")
            else
                cPrint("WARNING: No databank connected - values will be lost on seat exit!")
            end
            _calib=nil; _sendDirty=true
        end

        if _calib.state == "run_baseline" then
            cPrint(string.format("Baseline: roll/yaw=%+.4f  pitch/yaw=%+.4f", Cyr, Cyp))
            _calib.C0_yr = Cyr; _calib.C0_yp = Cyp
            _calib.yr_trivial = math.abs(Cyr) < CALIB_TRIVIAL_THRESH
            _calib.yp_trivial = math.abs(Cyp) < CALIB_TRIVIAL_THRESH
            if _calib.yr_trivial and _calib.yp_trivial then
                cPrint("Both axes negligible - no correction needed.")
                finalizeCalib(0, 0, 1)
            else
                cPrint(string.format("Roll probe next: K_yr=%.4f K_yp=0.", _calib.K_probe_yr))
                _calib.state="align_probe_yr"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            end

        elseif _calib.state == "run_probe_yr" then
            cPrint(string.format("Roll probe K_yr=%.4f  result: roll=%+.4f pitch=%+.4f", _calib.K_probe_yr, Cyr, Cyp))
            _calib.C1_yr = Cyr
            local est_yr = secantAxis(_calib.yr_trivial, _calib.C0_yr, _calib.K_probe_yr, Cyr)
            if est_yr == nil then
                _calib.K_probe_yr = math.min(3, _calib.K_probe_yr * 2)
                cPrint(string.format("Roll probe effect too small - doubling to K_yr=%.4f", _calib.K_probe_yr))
                _calib.state="align_probe_yr"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            else
                _calib.K_est_yr = est_yr
                cPrint(string.format("Roll K*=%.4f. Pitch probe next: K_yr=%.4f K_yp=%.4f.",
                    est_yr, est_yr, _calib.K_probe_yp))
                _calib.state="align_probe_yp"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            end

        elseif _calib.state == "run_probe_yp" then
            cPrint(string.format("Pitch probe K_yp=%.4f  result: roll=%+.4f pitch=%+.4f", _calib.K_probe_yp, Cyr, Cyp))
            _calib.C1_yp = Cyp
            -- Use baseline C0_yp (K_yp=0) as the reference point for pitch secant.
            local est_yp = secantAxis(_calib.yp_trivial, _calib.C0_yp, _calib.K_probe_yp, Cyp)
            if est_yp == nil then
                _calib.K_probe_yp = math.min(3, _calib.K_probe_yp * 2)
                cPrint(string.format("Pitch probe effect too small - doubling to K_yp=%.4f", _calib.K_probe_yp))
                _calib.state="align_probe_yp"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            else
                _calib.K_est_yp = est_yp
                _calib.iteration = 1
                cPrint(string.format("Pitch K*=%.4f. Verify K=%.4f/%.4f.", est_yp, _calib.K_est_yr, _calib.K_est_yp))
                _calib.state="align_verify"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            end

        else  -- run_verify or run_refine
            cPrint(string.format("Result K=%.4f/%.4f  roll=%+.4f pitch=%+.4f",
                _calib.K_est_yr, _calib.K_est_yp, Cyr, Cyp))
            local yr_ok = _calib.yr_trivial or math.abs(Cyr) < CALIB_CONV_THRESH
            local yp_ok = _calib.yp_trivial or math.abs(Cyp) < CALIB_CONV_THRESH

            if (yr_ok and yp_ok) or _calib.iteration >= CALIB_MAX_ITER then
                if not (yr_ok and yp_ok) then cPrint("Max refinements - applying best estimate.") end
                finalizeCalib(_calib.K_est_yr, _calib.K_est_yp, _calib.iteration + 1)
            else
                -- Determine the next K estimate for each axis.
                -- Three cases in priority order:
                --   1. Sign flip (C_cur crossed zero from C0): use regula falsi on the
                --      [K_probe, K_est] bracket - the linear zero crossing within the bracket.
                --   2. Magnitude worse than probe by >20%: simple bisect toward probe K.
                --   3. Normal: secant from (K=0, C0) and (K_est, C_cur).
                local function refineAxis(trivial, C0, C_probe, K_probe, C_cur, K_est)
                    if trivial then return 0 end
                    if C0 * C_cur < 0 then
                        -- Sign flip: K_est overshot. Use the [K_probe, K_est] bracket.
                        if C_probe * C_cur < 0 then
                            local K_new = K_probe + C_probe * (K_est - K_probe) / (C_probe - C_cur)
                            cPrint(string.format("  Overshot: regula falsi K=%.4f (was %.4f)", K_new, K_est))
                            return math.max(-3, math.min(3, K_new))
                        else
                            -- Unusual: probe also on wrong side; bisect [0, K_est]
                            local K_new = K_est * 0.5
                            cPrint(string.format("  Overshot (bisect): K=%.4f (was %.4f)", K_new, K_est))
                            return math.max(-3, math.min(3, K_new))
                        end
                    end
                    if math.abs(C_cur) > math.abs(C_probe) * 1.2 then
                        -- Same side as C0 but larger than probe: contamination; bisect.
                        local K_new = (K_probe + K_est) * 0.5
                        cPrint(string.format("  Backtrack: C=%.4f worse than probe %.4f -> K=%.4f", C_cur, C_probe, K_new))
                        return K_new
                    end
                    -- Normal secant from (0,C0) and (K_est,C_cur)
                    local dC = C_cur - C0
                    if math.abs(dC) < 1e-6 then return K_est end
                    return math.max(-3, math.min(3, -C0 * K_est / dC))
                end
                _calib.K_est_yr = refineAxis(_calib.yr_trivial, _calib.C0_yr,
                    _calib.C1_yr or _calib.C0_yr, _calib.K_probe_yr, Cyr, _calib.K_est_yr)
                _calib.K_est_yp = refineAxis(_calib.yp_trivial, _calib.C0_yp,
                    _calib.C1_yp or _calib.C0_yp, _calib.K_probe_yp, Cyp, _calib.K_est_yp)
                _calib.iteration = _calib.iteration + 1
                cPrint(string.format("Refining -> K=%.4f/%.4f.", _calib.K_est_yr, _calib.K_est_yp))
                _calib.state="align_refine"; _calib.lastPrint=-CALIB_ALIGN_PRINT; _calib.retried=false
            end
        end
    end
end

-- Override onTick to add SRT timer handlers alongside ArchHUD's built-in ones.
-- Copied verbatim from baseclass.lua then extended.
-- IMPORTANT: if you update ArchHUD, check baseclass.lua onTick for new timer names.
function userBase.onTick(timerId)
    -- ArchHUD built-in timers (verbatim from baseclass.lua)
    if     timerId == "tenthSecond" then
        if AP  then AP.TenthTick()  end
        if HUD then
            -- Defensive: ArchHUD's HUD.TenthTick() can throw if a temp ("0-Temp")
            -- waypoint's position is malformed (vector Sub on a non-vector).
            -- Caught here, closer to the source, so DU's outer xpcall doesn't
            -- have to log the full traceback every time it happens.
            local ok, err = pcall(HUD.TenthTick)
            if not ok then srtLog("HUD.TenthTick error: " .. tostring(err), 2) end
        end
    elseif timerId == "oneSecond"   then
        if HUD then HUD.OneSecondTick() end
    elseif timerId == "msgTick"     then
        if HUD then HUD.MsgTick() end
    elseif timerId == "animateTick" then
        if HUD then HUD.AnimateTick() end
    elseif timerId == "hudTick"     then
        if HUD then HUD.hudtick() end
    elseif timerId == "apTick"      then
        if AP then AP.APTick() end
    elseif timerId == "shieldTick"  then
        if SHIELD  then SHIELD.shieldTick()  end
    elseif timerId == "tagTick"     then
        if CONTROL then CONTROL.tagTick()    end
    elseif timerId == "contact"     then
        if RADAR   then RADAR.ContactTick()  end

    -- SRT custom timers
    elseif timerId == "SendUpd" then
        -- Only reached by the deliberate post-engageAP delay (see engageAP);
        -- everything else sets _sendDirty directly. Funnel through the same
        -- flag so ExtraOnUpdate remains the single emitter.send() call site.
        _sendDirty = true

    elseif timerId == "OrbitHop" then
        AP.ToggleAutopilot()
        _sendDirty = true

    -- elseif timerId == "moonLand" then  -- moon landing disabled
    --     moonLandTick()

    elseif timerId == "waitAP" then
        wreckFlightHandler()

    elseif timerId == "calibSave" then
        sStopTimer("calibSave")
        _calibTimerArmed = false
        if _calibSavePending and SRTDB then
            local p = _calibSavePending
            _calibSavePending = nil
            SRTDB.setStringValue("yawRollFactor",  tostring(p.yr))
            SRTDB.setStringValue("yawPitchFactor", tostring(p.yp))
            SRTDB.setStringValue("corrEnabled",    tostring(p.corrEnabled))
            _corrEnabled = p.corrEnabled
        end


	elseif timerId == "sendWrkLog" then
        if pendingWreckLog and pendingWreckLogIndex <= #pendingWreckLog then
            -- Send up to 5 entries per tick to stay under 512 chars
            local chunk = {}
            local limit = math.min(pendingWreckLogIndex + 4, #pendingWreckLog)
            for i = pendingWreckLogIndex, limit do
                chunk[#chunk+1] = pendingWreckLog[i]
            end
            pendingWreckLogIndex = limit + 1
            local isLast = (pendingWreckLogIndex > #pendingWreckLog)
            local tag = isLast and "wrkLogF" or "wrkLogM"
            -- Not routed through _emitterQueue: while pendingWreckLog is
            -- set, ExtraOnUpdate's whole send scheduler (including the
            -- queue drain) is already gated off by `pendingWreckLog ==
            -- nil`, so this timer already has exclusive ownership of the
            -- emitter for the duration of the transfer - no collision
            -- risk from that side.
            pcall(SRTEmitter.send, emitterChannel, json.encode({tag, chunk}))
            if not isLast then
                sTimer("sendWrkLog", 0.1)
            else
                pendingWreckLog = nil
                pendingWreckLogIndex = nil
				_sendDirty = true
            end
        end
    end
end