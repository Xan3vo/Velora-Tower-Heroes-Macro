#Requires AutoHotkey v1.1.37
; force: a new launch silently replaces any stale instance of this script —
; without this, an orphaned run (e.g. app closed mid-run) keeps clicking
; alongside the new one, fighting over the mouse.
#SingleInstance force
; UTF-8 (no BOM) for every FileAppend/FileRead. The v1 default is the ANSI
; codepage, which wrote the "—" in statuses as byte 0x97; main.js reads the
; status file as UTF-8, got "�", and the restart webhook's "— restarting"
; pattern never matched — those restarts were never posted (found 2026-11-08).
FileEncoding, UTF-8-RAW

; ============================================================
;  FILE PATHS
; ============================================================

statusFile       := A_ScriptDir . "\status.txt"
stopFile         := A_ScriptDir . "\stop.txt"
macroRunningFile := A_ScriptDir . "\macro_running.txt"
statsFile        := A_ScriptDir . "\stats.txt"

; Run counters surfaced in the status overlay (rounds cleared, restarts done).
roundsCompleted := 0
restartCount    := 0
hasLaunchedOnce := false
robloxDead      := false   ; set when a disconnect is detected mid-run

; ============================================================
;  COMMAND LINE / TESTING MODE
; ============================================================

argsCount   := A_Args.Length()
testingMode := false

if (argsCount >= 1 && A_Args[1] = "test")
    testingMode := true

if (argsCount >= 5) {
    statusFile := A_Args[5]
    SplitPath, statusFile, , statusDir
    stopFile         := statusDir . "\stop.txt"
    macroRunningFile := statusDir . "\macro_running.txt"
    ; Fixed name so main.js can find/read it in the same temp dir.
    statsFile        := statusDir . "\towerheroes-stats.txt"
}

; Arg 2: map name. The whole in-game sequence (heroes, upgrades, completion)
; is identical across supported maps — only the lobby map-pick step differs.
; Castle Town is the game's default selection and needs no extra clicks.
selectedMap := "Castle Town"
if (argsCount >= 2 && A_Args[2] != "")
    selectedMap := A_Args[2]

; Loadout: Kart Kid (hotkey 1) + Slime King (hotkey 2) everywhere; Oddport
; (hotkey 3) is additionally required on every map EXCEPT Castle Town.
; AI Placement maps (Metaverse Madness) add Buzzer (hotkey 4), which isn't a
; summoner: it has to stand where its range covers the path, so those maps
; place every hero on spots found on screen by ai\placer (see AiPlaceHeroes).
; Hero index in this array = its loadout hotkey.
heroNames := ["Kart Kid", "Slime King", "Oddport", "Buzzer"]
aiMap     := (selectedMap = "Metaverse Madness")
heroCount := (selectedMap = "Castle Town") ? 2 : (aiMap ? 4 : 3)
; Placer command for AI maps, written by main.js next to this script:
; line 1 = exe (placer.exe, or python.exe in a dev run), line 2 = script ("" for
; the exe), line 3 = maps folder. Read once below, after the resolution check.
placerExe    := ""
placerScript := ""
placerMaps   := ""

; Arg 6 ("1"/"0"): close the leftover roblox.com browser tab after launch.
closeBrowserTab := (argsCount >= 6 && A_Args[6] = "1")

; Arg 7: launch method — "auto" (roblox:// deep link, no browser tab; falls
; back to the browser URL after 2 failed deep-link attempts) or "browser"
; (always launch via roblox.com in the default browser).
launchMethod := "auto"
if (argsCount >= 7 && A_Args[7] = "browser")
    launchMethod := "browser"
; Failed deep-link launches this run. Persists across FullRestarts on purpose:
; once the deep link has failed twice, every later restart goes straight to
; the browser instead of burning 40s rediscovering the same failure.
deeplinkFails := 0
; True from a deep-link launch that opened a client window until the Play
; button shows up. A window alone isn't a successful join: the client can open
; and then sit on a loading screen or a join error. Before this flag that case
; counted as success, the Play-button timeout restarted, and the next launch
; was the deep link AGAIN — forever, never reaching the browser fallback
; (user-reported 2026-11-08). Now that timeout counts as a deep-link failure.
pendingDeeplinkJoin := false

; Arg 8: slow mode ("2" = on). Doubles every UI/load wait (SleepWithStop) and
; the load timeouts (fullscreen, play/ready button, map load, map-list search)
; for low-end PCs where the game can't keep up. Game-time durations (mana
; gather, upgrade caps, the 14-min map failsafe) are unchanged.
slowMult := (argsCount >= 8 && A_Args[8] = "2") ? 2 : 1

; ============================================================
;  SCALE FACTOR
; ============================================================

; Force AHK to work in physical pixels (matches Window Spy coords)
DllCall("SetThreadDpiAwarenessContext", "ptr", -4, "ptr")

; All coords were measured at 2560x1440 — scale proportionally to current resolution
scaleFactor := A_ScreenWidth / 2560

; ============================================================
;  RESOLUTION & SCALING CHECK
; ============================================================

; Check DPI scaling (must be 100%)
hdc        := DllCall("GetDC", "uint", 0)
currentDPI := DllCall("GetDeviceCaps", "uint", hdc, "int", 90)
DllCall("ReleaseDC", "uint", 0, "uint", hdc)
if (currentDPI != 96) {
    pct := Chr(37)
    msg := "Your Windows display scaling must be set to 100" pct ".`n`nPlease go to:`nSettings > Display > Scale and set it to 100" pct ", then rerun the macro."
    MsgBox, 48, Scaling Error, %msg%
    ExitApp
}

; Check resolution is one of the supported options
supportedRes := (A_ScreenWidth = 2560 && A_ScreenHeight = 1440)
            || (A_ScreenWidth = 1920 && A_ScreenHeight = 1080)
if (!supportedRes) {
    MsgBox, 48, Resolution Error, Your resolution (%A_ScreenWidth%x%A_ScreenHeight%) is not supported.`n`nPlease set your resolution to one of:`n  - 2560x1440`n  - 1920x1080`n`nThen rerun the macro.
    ExitApp
}

; AI Placement maps can't run without the placer - say so up front instead of
; launching Roblox and failing at the placement step.
if (aiMap) {
    placerCmdFile := A_ScriptDir . "\placer-cmd.txt"
    FileReadLine, placerExe,    %placerCmdFile%, 1
    FileReadLine, placerScript, %placerCmdFile%, 2
    FileReadLine, placerMaps,   %placerCmdFile%, 3
    placerExe := Trim(placerExe), placerScript := Trim(placerScript), placerMaps := Trim(placerMaps)
    if (placerExe = "" || placerMaps = "" || (InStr(placerExe, "\") && !FileExist(placerExe))) {
        MsgBox, 48, AI Placement, %selectedMap% needs AI Placement, but its helper wasn't found.`n`nReinstall Velora, then try again.
        ExitApp
    }
}

; ============================================================
;  DEBUG LOGGING (startup)
; ============================================================

FileAppend, === AHK Script Started ===`n, %A_Temp%\ahk_debug.log
argsLen := A_Args.Length()
argStr  := "Number of arguments: " argsLen
FileAppend, %argStr%`n,                                          %A_Temp%\ahk_debug.log
FileAppend, Status File before arg check: %statusFile%`n,        %A_Temp%\ahk_debug.log
FileAppend, About to enter loop`n,                               %A_Temp%\ahk_debug.log
Loop, % argsLen {
    argValue := A_Args[A_Index]
    idx      := A_Index
    FileAppend, Arg[%idx%]: %argValue%`n, %A_Temp%\ahk_debug.log
}
FileAppend, Loop completed`n, %A_Temp%\ahk_debug.log
TrayTip, Debug, Status File: %statusFile%, 5

; ============================================================
;  STATUS & DEBUG FUNCTIONS
; ============================================================

WriteStatus(text) {
    global statusFile
    if FileExist(statusFile)
        FileDelete, %statusFile%
    FileAppend, %text%, %statusFile%
    TrayTip, Status Update, %text%, 1
}

UpdateStatus(text) {
    WriteStatus(text)
}

; Write the run counters ("rounds|restarts") for the status overlay to read.
WriteStats() {
    global statsFile, roundsCompleted, restartCount
    data := roundsCompleted . "|" . restartCount
    if FileExist(statsFile)
        FileDelete, %statsFile%
    FileAppend, %data%, %statsFile%
}

DebugLog(text) {
    global testingMode
    if (!testingMode)
        return
    FileAppend, %A_Now% - %text%`n, %A_Temp%\ahk_test_debug.log
}

; ============================================================
;  STOP / SLEEP HELPERS
; ============================================================

CheckForStop() {
    global stopFile
    if (FileExist(stopFile)) {
        FileDelete, %stopFile%
        UpdateStatus("Macro stopped by user.")
        ExitApp
    }
}

; Every UI/load wait goes through here so slow mode can stretch it. slowMult
; (arg 8) is 2 in slow mode, else 1. Deliberately left as raw Sleep (NOT
; scaled): the upgrade click cadence, the 30s mana gather and the Phase 3
; completion poll — those are game-time, not "is this PC done loading" time.
SleepWithStop(ms) {
    global slowMult
    ms        := ms * slowMult
    interval  := 1000
    loops     := Floor(ms / interval)
    remainder := ms - (loops * interval)
    Loop, %loops% {
        CheckForStop()
        Sleep, %interval%
    }
    if (remainder > 0)
        Sleep, %remainder%
}

; Wait after a MENU/LOBBY click (auto-skip settings, lobby, Maps tab, map
; tiles, hero panel close). Same as SleepWithStop, but slow mode never
; waits less than 2.5s: doubling 500ms to 1s was still too fast for a
; low-end PC to open the menu before the next click (user report
; 2026-11-15). Not for in-game actions (hero keys, upgrades, camera).
ClickGap(ms) {
    global slowMult
    if (slowMult > 1 && ms * slowMult < 2500)
        ms := Ceil(2500 / slowMult)
    SleepWithStop(ms)
}

; ============================================================
;  LEFTOVER BROWSER TAB CLEANUP
; ============================================================

; The Run of the roblox.com URL opens a tab in the default browser, which
; stays behind after the Roblox client launches. When enabled (arg 6), find a
; browser window whose ACTIVE tab title mentions Roblox and Ctrl+W just that
; tab. Matching by browser exe (not window class) so the Roblox client itself
; (title is also "Roblox") can never receive the Ctrl+W. Best-effort: if the
; user switched tabs meanwhile, the title won't match and nothing is closed.
CloseLeftoverBrowserTab() {
    global closeBrowserTab
    if (!closeBrowserTab)
        return
    prevMatchMode := A_TitleMatchMode
    SetTitleMatchMode, 2
    browserExes := ["chrome.exe", "msedge.exe", "firefox.exe", "brave.exe", "opera.exe", "vivaldi.exe"]
    for index, exe in browserExes {
        WinGet, hwnd, ID, Roblox ahk_exe %exe%
        if (hwnd) {
            WinActivate, ahk_id %hwnd%
            SleepWithStop(500)
            WinGetTitle, activeTitle, A
            if (WinActive("ahk_id " . hwnd) && InStr(activeTitle, "Roblox")) {
                Send, ^w
                SleepWithStop(400)
                UpdateStatus("Closed leftover browser tab")
            }
            Break
        }
    }
    SetTitleMatchMode, %prevMatchMode%
    ; Hand focus back to the Roblox client before the macro continues.
    WinActivate, ahk_exe RobloxPlayerBeta.exe
    SleepWithStop(500)
}

; ============================================================
;  ROBLOX LAUNCH HELPERS
; ============================================================

; Resolve RobloxPlayerBeta.exe directly instead of trusting the roblox://
; protocol registration. Live-found failure mode: a stale HKCU\Software\
; Classes\roblox key from a deleted per-user install shadows the valid HKLM
; machine-wide one, so ShellExecute reports "Application not found" even
; though Roblox is installed. Reading every registration and validating the
; exe on disk sidesteps that for any machine. Re-resolved on every launch on
; purpose — a Roblox self-update mid-session moves the version-* folder.
; Returns "" if no valid player exe was found.
FindRobloxPlayerExe() {
    keys := ["HKEY_CURRENT_USER\Software\Classes\roblox\shell\open\command"
           , "HKEY_LOCAL_MACHINE\Software\Classes\roblox\shell\open\command"
           , "HKEY_CURRENT_USER\Software\Classes\roblox-player\shell\open\command"
           , "HKEY_LOCAL_MACHINE\Software\Classes\roblox-player\shell\open\command"]
    for i, key in keys {
        RegRead, cmd, %key%
        if (!ErrorLevel && RegExMatch(cmd, "i)""([^""]+RobloxPlayerBeta\.exe)""", m) && FileExist(m1))
            return m1
    }
    ; No valid registration — scan the known install roots for the exe.
    EnvGet, localAppData, LOCALAPPDATA
    EnvGet, pf86, ProgramFiles(x86)
    roots := [localAppData . "\Roblox\Versions", pf86 . "\Roblox\Versions", A_ProgramFiles . "\Roblox\Versions"]
    for i, root in roots {
        Loop, Files, %root%\RobloxPlayerBeta.exe, R
            return A_LoopFileLongPath
    }
    return ""
}

; ============================================================
;  ROBLOX WINDOW HELPERS
; ============================================================

; True while the Roblox game client is still up. Used to detect a disconnect /
; crash so the run can auto-rejoin instead of clicking into a dead window
; forever. Only the client exe counts: a browser tab titled "Roblox" (the old
; secondary check) is NOT the game — counting it masked real disconnects
; whenever the user had roblox.com open, and every caller runs in-game where
; the client must exist.
RobloxAlive() {
    return WinExist("ahk_exe RobloxPlayerBeta.exe") ? true : false
}

; Close only the game client. This used to also WinClose any Chrome_WidgetWin_1
; window titled "Roblox" — but that class is Chrome/Edge/Brave, so it closed
; the user's ENTIRE browser window if their active tab mentioned Roblox
; (tester-reported on a deep-link launch, where no leftover tab even exists).
; Leftover browser-tab cleanup is CloseLeftoverBrowserTab's job, gated to
; browser launches and scoped to one Ctrl+W.
CloseRobloxWindows() {
    ; Close EVERY client window (usually just one), not only the topmost.
    WinGet, robloxWins, List, ahk_exe RobloxPlayerBeta.exe
    Loop, %robloxWins% {
        winId := robloxWins%A_Index%
        WinClose, ahk_id %winId%
    }
    SleepWithStop(2000)
    ; A hung client (e.g. stuck before the play button) can ignore WM_CLOSE —
    ; force-kill so a relaunch never targets a dead window.
    if (WinExist("ahk_exe RobloxPlayerBeta.exe")) {
        Process, Close, RobloxPlayerBeta.exe
        SleepWithStop(1000)
    }
}

; ============================================================
;  HERO SLOT DETECTION
; ============================================================

FindHeroSlot(baseX, baseY) {
    global scaleFactor, testingMode
    Loop, 10 {
        x := Round(baseX * scaleFactor)
        y := Round(baseY * scaleFactor) + (A_Index - 1) * Round(87 * scaleFactor)
        PixelGetColor, color, %x%, %y%, RGB
        if (testingMode)
            DebugLog("FindHeroSlot scan slot " A_Index " at (" x ", " y "): " color)
        if ((color & 0xFFFFFF) = 0xFFFFFF) {
            if (testingMode)
                DebugLog("Found white slot at " A_Index)
            return A_Index
        }
    }
    if (testingMode)
        DebugLog("No white slot found for baseX " baseX ", baseY " baseY)
    return 0
}

FindSlimeSlot() {
    global scaleFactor, testingMode

    ; Check slot 1
    x := Round(1059 * scaleFactor)
    y := Round(433  * scaleFactor)
    PixelGetColor, color, %x%, %y%, RGB
    if (testingMode)
        DebugLog("FindSlimeSlot slot 1 at (" x ", " y "): " color)
    if ((color & 0xFFFFFF) = 0xFFFFFF) {
        if (testingMode)
            DebugLog("Slime King in slot 1")
        return 1
    }

    ; Check slot 2
    x := Round(1059 * scaleFactor)
    y := Round(515  * scaleFactor)
    PixelGetColor, color, %x%, %y%, RGB
    if (testingMode)
        DebugLog("FindSlimeSlot slot 2 at (" x ", " y "): " color)
    if ((color & 0xFFFFFF) = 0xFFFFFF) {
        if (testingMode)
            DebugLog("Slime King in slot 2")
        return 2
    }

    if (testingMode)
        DebugLog("Slime King not found in slot 1 or 2")
    return 0
}

; ============================================================
;  TEST MODE
; ============================================================

TestSlimeKingDetection() {
    WinGet, robloxID, ID, ahk_exe RobloxPlayerBeta.exe
    if (robloxID) {
        WinActivate, ahk_id %robloxID%
        SleepWithStop(500)
    }
    UpdateStatus("Test mode: scanning Slime King slot coordinates")
    tempSlimeSlot := FindSlimeSlot()
    if (tempSlimeSlot > 0)
        UpdateStatus("Slime King slot detected at index " tempSlimeSlot)
    else
        UpdateStatus("Slime King slot NOT detected at index scan")
}

; ============================================================
;  LOBBY POPUPS ("Quest Complete")
;  Finishing a quest shows a centred "Quest Complete" dialog when you get
;  back to the lobby; it eats every click until Continue is pressed, so the
;  map pick / Ready never happen. It can pop a few seconds after the lobby
;  loads and several can chain, so the lobby steps call this before each
;  click. Detection: the Continue button's green (~0x5BBA47) at 3 points
;  that miss its white text, plus the dialog's dark panel (~0x1B1B1B) at 2
;  points of the title bar. Measured from 2 real screenshots (2026-12-07).
; ============================================================

QuestPopupShown() {
    global scaleFactor
    for i, p in [[1114, 1011], [1446, 1011], [1280, 988]] {
        PixelGetColor, c, % Round(p[1] * scaleFactor), % Round(p[2] * scaleFactor), RGB
        if (!ColorClose(c, 0x5BBA47, 28))
            return false
    }
    for i, p in [[934, 570], [1630, 570]] {
        PixelGetColor, c, % Round(p[1] * scaleFactor), % Round(p[2] * scaleFactor), RGB
        if (!ColorClose(c, 0x1B1B1B, 10))
            return false
    }
    return true
}

; Press Continue on every quest popup that's up. Returns true if any was.
DismissQuestPopups() {
    global scaleFactor
    found := false
    Loop, 5 {
        if (!QuestPopupShown())
            return found
        found := true
        UpdateStatus("Quest complete popup - pressing Continue")
        cx := Round(1280 * scaleFactor), cy := Round(1018 * scaleFactor)
        HoverClick(cx, cy)
        ClickGap(1500)
    }
    return found
}

; ============================================================
;  AUTO-SKIP CHECK
; ============================================================

CheckAutoSkip() {
    global scaleFactor
    UpdateStatus("Checking auto-skip setting")

    ; Open settings
    settingsX := Round(106  * scaleFactor)
    settingsY := Round(991  * scaleFactor)
    HoverClick(settingsX, settingsY)
    ClickGap(500)

    ; Open interference settings
    interfX := Round(1127 * scaleFactor)
    interfY := Round(479  * scaleFactor)
    HoverClick(interfX, interfY)
    ClickGap(500)

    ; Check auto-skip toggle color
    checkX        := Round(722 * scaleFactor)
    checkY        := Round(796 * scaleFactor)
    expectedColor := 0x42D425
    PixelGetColor, foundColor, %checkX%, %checkY%, RGB

    if ((foundColor & 0xFFFFFF) = (expectedColor & 0xFFFFFF)) {
        UpdateStatus("Auto-skip is enabled")
        closeX := Round(1866 * scaleFactor)
        closeY := Round(383  * scaleFactor)
        HoverClick(closeX, closeY)
        ClickGap(300)
        return true
    }

    ; Not enabled — toggle it on
    UpdateStatus("Enabling auto-skip")
    toggleX := Round(728 * scaleFactor)
    toggleY := Round(795 * scaleFactor)
    HoverClick(toggleX, toggleY)
    ClickGap(300)

    ; Verify
    PixelGetColor, newColor, %checkX%, %checkY%, RGB
    if ((newColor & 0xFFFFFF) = (expectedColor & 0xFFFFFF))
        UpdateStatus("Auto-skip enabled successfully")
    else
        UpdateStatus("Warning: Auto-skip may not be enabled")

    closeX := Round(1868 * scaleFactor)
    closeY := Round(383  * scaleFactor)
    Click, %closeX%, %closeY%
    ClickGap(300)
    return true
}

; ============================================================
;  CAMERA / VIEW PREP
; ============================================================

PreparePlacementView() {
    global scaleFactor
    UpdateStatus("Preparing placement")
    WinActivate, ahk_exe RobloxPlayerBeta.exe
    SleepWithStop(500)

    centerX := Round(A_ScreenWidth  / 2)
    centerY := Round(A_ScreenHeight / 2)
    MouseMove, %centerX%, %centerY%, 0
    SleepWithStop(200)

    ; Zoom out
    Loop, 6 {
        CheckForStop()
        Send, {WheelDown}
        SleepWithStop(150)
    }

    ; Tilt camera down via RMB drag
    MouseMove, %centerX%, %centerY%, 0
    SleepWithStop(150)
    Send, {RButton down}
    SleepWithStop(120)
    MouseMove, %centerX%, % (centerY + Round(260 * scaleFactor)), 100
    SleepWithStop(200)
    Send, {RButton up}
    SleepWithStop(300)
}

; ============================================================
;  AI PLACEMENT (Metaverse Madness)
;  The map's rotation and perspective depend on where you spawn, so spots
;  can't be fixed coordinates. ai\placer (OpenCV) matches the screen against
;  reference shots of the map, maps the saved spots onto it, and snaps each
;  one to the centre of its pad / red gate square. Spots come back in this
;  order: heroes group (Kart Kid, Slime King, Oddport pads), then the buzzer
;  group (the middle gate's 2 red squares, one Buzzer each).
; ============================================================

; Camera for AI maps: tilt all the way down, zoom fully out, then back in 2
; ticks (fully out is too far for placements to register). The placer's
; reference shots were taken from exactly this view.
AiCameraView() {
    UpdateStatus("Preparing placement (AI)")
    ; Roblox must really have focus: without it the wheel zoom is ignored
    ; (live 2026-12-07: the tilt drags worked, the 25 zoom-out ticks didn't,
    ; and the placer couldn't find the map in the zoomed-in view).
    Loop, 3 {
        WinActivate, ahk_exe RobloxPlayerBeta.exe
        WinWaitActive, ahk_exe RobloxPlayerBeta.exe, , 2
        if (!ErrorLevel)
            break
    }
    SleepWithStop(500)
    cx := Round(A_ScreenWidth / 2), cy := Round(A_ScreenHeight / 2)
    MouseMove, %cx%, %cy%, 0
    SleepWithStop(200)
    Loop, 25 {
        CheckForStop()
        Send, {WheelDown}
        SleepWithStop(60)
    }
    SleepWithStop(300)
    Loop, 3 {
        CheckForStop()
        MouseMove, %cx%, % cy - Round(A_ScreenHeight * 0.2), 0
        SleepWithStop(120)
        Send, {RButton down}
        SleepWithStop(120)
        MouseMove, %cx%, % cy + Round(A_ScreenHeight * 0.25), 20
        SleepWithStop(150)
        Send, {RButton up}
        SleepWithStop(250)
    }
    MouseMove, %cx%, %cy%, 0
    SleepWithStop(300)
    Loop, 2 {
        Send, {WheelUp}
        SleepWithStop(120)
    }
    SleepWithStop(800)
}

; Run the placer on the current screen. Returns an array of [x, y] spots, or
; "" if the map wasn't found (status says why). The last capture with the
; spots drawn on is kept as ai-last.png next to the status file, for support.
RunPlacer(groups) {
    global placerExe, placerScript, placerMaps, selectedMap, statusFile
    SplitPath, statusFile, , outDir
    outFile := outDir . "\ai-placer-out.txt"
    dbgFile := outDir . "\ai-last.png"
    FileDelete, %outFile%
    mapKey := StrReplace(Format("{:L}", selectedMap), " ", "-")
    cmd := """" . placerExe . """"
    if (placerScript != "")
        cmd .= " """ . placerScript . """"
    cmd .= " --map " . mapKey . " --group " . groups
         . " --maps """ . placerMaps . """ --out """ . outFile . """ --debug """ . dbgFile . """"
    RunWait, %cmd%, , Hide UseErrorLevel
    if (ErrorLevel = "ERROR") {
        UpdateStatus("AI Placement: couldn't start the placer")
        return ""
    }
    FileRead, res, %outFile%
    lines := StrSplit(Trim(res, " `t`r`n"), "`n", "`r")
    head := StrSplit(lines[1], "|")
    if (head[1] != "ok") {
        UpdateStatus("AI Placement: " . (head[2] != "" ? head[2] : "no answer from the placer"))
        return ""
    }
    spots := []
    Loop, % lines.Length() - 1 {
        xy := StrSplit(lines[A_Index + 1], ",")
        if (xy.Length() >= 2)
            spots.Push([xy[1] + 0, xy[2] + 0])
    }
    UpdateStatus("AI Placement: map found (" . head[3] . " matches)")
    return spots
}

; Is a hero "in hand" (card selected, waiting for a click)? The selected
; hotbar card sits higher than the rest; the placer measures that. Returns
; 1 / 0, or -1 if it couldn't tell (no hotbar found, placer missing).
; Needed because a successful placement drops the selection by itself, so a
; blind "press the key again to deselect" RE-selects a hero that still has
; units left (Buzzer x2): live 2026-12-07 the second Buzzer never placed.
HeroInHand() {
    global placerExe, placerScript, statusFile
    SplitPath, statusFile, , outDir
    outFile := outDir . "\ai-hand-out.txt"
    FileDelete, %outFile%
    cmd := """" . placerExe . """"
    if (placerScript != "")
        cmd .= " """ . placerScript . """"
    cmd .= " --hand --out """ . outFile . """"
    RunWait, %cmd%, , Hide UseErrorLevel
    if (ErrorLevel = "ERROR")
        return -1
    FileRead, res, %outFile%
    parts := StrSplit(Trim(res, " `t`r`n"), "|")
    if (parts[1] != "hand" || (parts[2] != "0" && parts[2] != "1"))
        return -1
    return parts[2] + 0
}

; Drop whatever hero is in hand (key = the hero we think it is). Presses the
; key only while the hotbar shows a card selected, so it can't re-select.
; Returns false if the state can't be read.
DropHeldHero(key) {
    Loop, 2 {
        h := HeroInHand()
        if (h != 1)
            return (h = 0)
        Send, %key%
        SleepWithStop(400)
    }
    return true
}

; Name of the hero in a Hero Data row title ("Buzzer x2" -> "Buzzer"), or "".
HeroFromRowText(txt) {
    if (InStr(txt, "Slime"))
        return "Slime King"
    if (InStr(txt, "Kart"))
        return "Kart Kid"
    if (InStr(txt, "Odd"))
        return "Oddport"
    if (InStr(txt, "Buzz"))
        return "Buzzer"
    return ""
}

; Place every hero of an AI map on its spot, then check the Hero Data menu.
; Retries only what's missing. Leaves the menu OPEN on success.
AiPlaceHeroes() {
    global closeHeroX, closeHeroY, heroNames, scaleFactor
    need := {"Kart Kid": 1, "Slime King": 1, "Oddport": 1, "Buzzer": 2}
    keyOf := {"Kart Kid": 1, "Slime King": 2, "Oddport": 3, "Buzzer": 4}
    spotOf := {"Kart Kid": [1], "Slime King": [2], "Oddport": [3], "Buzzer": [4, 5]}
    have := {"Kart Kid": 0, "Slime King": 0, "Oddport": 0, "Buzzer": 0}
    attempt := 0
    lastKey := ""
    Loop {
        CheckForStop()
        attempt += 1
        if (attempt > 4)
            return false

        ; Spots 1-3 heroes, 4-5 buzzer squares, 6-10 the "pads" group
        ; (pads 2 and 5 = spots 7 and 10 are free; spares for a summoner).
        spots := ""
        Loop, 3 {
            CheckForStop()
            UpdateStatus("AI Placement: finding the map (attempt " . attempt . ")")
            spots := RunPlacer("heroes,buzzer,pads")
            if (IsObject(spots) && spots.Length() >= 5)
                break
            ; not found: the camera prep may not have taken, redo it (it ends
            ; in the same view however often it runs: zoom/tilt both clamp)
            if (A_Index < 3)
                AiCameraView()
            SleepWithStop(1000)
        }
        if (!IsObject(spots) || spots.Length() < 5)
            return false
        ; a retry can start with a hero still in hand from the last attempt
        if (lastKey != "")
            DropHeldHero(lastKey)

        for i, name in heroNames {
            missing := need[name] - have[name]
            if (missing <= 0)
                continue
            key := keyOf[name]
            for j, si in spotOf[name] {
                ; a hero that's half placed (Buzzer x1) gets both squares again:
                ; we can't tell which one is taken, and the taken one just fails
                x := spots[si][1], y := spots[si][2]
                ; Summoners can go on any pad. A retry moves off the spot that
                ; failed (live 2026-12-07: a summoned unit stood on Slime
                ; King's pad): nudged on the same pad, then a spare pad.
                if (attempt > 1 && name != "Buzzer") {
                    alt := (name = "Slime King") ? 10 : 7
                    if (attempt = 3 && spots.Length() >= alt)
                        x := spots[alt][1], y := spots[alt][2]
                    else {
                        d := Round(30 * scaleFactor) * (attempt = 2 ? 1 : -1)
                        x += d, y += Round(d / 2)
                    }
                }
                UpdateStatus("Placing " . name . " at " . x . "," . y)
                Send, %key%
                SleepWithStop(400)
                ; Retry of a summoner: the deck order isn't guaranteed to
                ; match the loadout (live 2026-12-07 the user's deck had Slime
                ; King in slot 1, Kart Kid in 2), so the hero's own key can
                ; point at a card that's already used up and selects nothing.
                ; Summoners go on any pad, so take whichever summoner card is
                ; still available.
                if (attempt > 1 && name != "Buzzer" && HeroInHand() = 0) {
                    for k, other in [1, 2, 3] {
                        if (other = key)
                            continue
                        Send, %other%
                        SleepWithStop(400)
                        if (HeroInHand() = 1) {
                            key := other
                            break
                        }
                    }
                }
                MouseMove, %x%, %y%, 5
                SleepWithStop(300)
                Click
                SleepWithStop(800)
                ; A placed hero is dropped from the hand by the game; a failed
                ; click leaves it held and it would swallow the next clicks.
                ; Deselect only if the hotbar says it's still held.
                if (!DropHeldHero(key)) {
                    ; Can't read the hotbar: old blind deselect, but never
                    ; for a hero with units left (it would re-select it).
                    if (need[name] = 1)
                        Send, %key%
                    SleepWithStop(300)
                }
                lastKey := key
            }
        }

        Send, n
        SleepWithStop(2000)
        ; Count what's on the field from the Hero Data rows ("Buzzer x2").
        have := {"Kart Kid": 0, "Slime King": 0, "Oddport": 0, "Buzzer": 0}
        anyRead := false
        Loop, 4 {
            txt := OcrHeroRowTitle(A_Index - 1)
            if (txt != "")
                anyRead := true
            name := HeroFromRowText(txt)
            if (name = "")
                continue
            ; "x2" after the name is the count; if OCR dropped it, the row
            ; existing is all we know, so count it as complete rather than
            ; re-placing onto spots that are already taken
            n := need[name]
            if (RegExMatch(txt, "i)\bx\s*(\d+)", m))
                n := m1 + 0
            have[name] := n
        }
        if (!anyRead) {
            ; No OCR on this PC: can't count, trust the placements.
            UpdateStatus("AI Placement: placed (couldn't read the hero list to check)")
            return true
        }
        short := ""
        for i, name in heroNames {
            if (have[name] < need[name])
                short .= (short = "" ? "" : ", ") . name . " " . have[name] . "/" . need[name]
        }
        if (short = "") {
            UpdateStatus("All heroes placed")
            return true
        }
        UpdateStatus("AI Placement: missing " . short . ", retrying")
        CloseHeroMenuChecked()
    }
}

; Close Hero Data and make sure it's gone: placement clicks under an open menu
; land on the menu (live 2026-12-07: retries kept the menu up). Aims at the X
; glyph itself, then re-checks row 1 by OCR and clicks again if still there.
CloseHeroMenuChecked() {
    global scaleFactor
    xx := Round(1898 * scaleFactor), xy := Round(320 * scaleFactor)
    Loop, 3 {
        CheckForStop()
        HoverClick(xx, xy)
        ClickGap(1000)
        if (HeroFromRowText(OcrHeroRowTitle(0)) = "")
            return
        UpdateStatus("Hero menu still open, closing again")
    }
}

; ============================================================
;  UPGRADE / MAXED DETECTION
;  Primary: OCR the hero-row button text (IsMaxedSmart).
;  Fallback: legacy 12-pixel white check (IsMaxed) when OCR
;  is unavailable on the machine.
; ============================================================

IsMaxed(offsetY) {
    global scaleFactor
    coords := [[1439,426],[1456,438],[1466,436],[1500,424]
             , [1472,435],[1441,429],[1471,426],[1469,429]
             , [1485,424],[1500,439],[1495,430],[1446,436]]
    for i, pt in coords {
        x := Round(pt[1] * scaleFactor)
        y := Round(pt[2] * scaleFactor) + offsetY
        PixelGetColor, c, %x%, %y%, RGB
        if ((c & 0xFFFFFF) != 0xFFFFFF)
            return false
    }
    return true
}

; OCR a screen region via ocr.ps1 (Windows' built-in OCR, no install needed).
; Coordinates are physical pixels. Returns "" if the helper is missing or OCR
; is unavailable — callers must treat "" as "no answer", not "no".
OcrScreenRegion(x, y, w, h) {
    psPath := A_ScriptDir . "\ocr.ps1"
    if (!FileExist(psPath))
        return ""
    outFile := A_Temp . "\towerheroes-ocr-read.txt"
    FileDelete, %outFile%
    cmd := "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ . psPath . """"
         . " -X " . x . " -Y " . y . " -W " . w . " -H " . h
         . " -OutFile """ . outFile . """"
    RunWait, %cmd%, , Hide
    if (!FileExist(outFile))
        return ""
    FileRead, txt, %outFile%
    return Trim(txt)
}

; Read the hero-row action button ("Upgrade All <cost>" / "Upgrade All MAX" /
; "Ability All 20K") in the Hero Data menu via OCR.
OcrHeroButton(offsetY) {
    global scaleFactor
    x := Round(1140 * scaleFactor)
    y := Round(396  * scaleFactor) + offsetY
    w := Round(420  * scaleFactor)
    h := Round(66   * scaleFactor)
    txt := OcrScreenRegion(x, y, w, h)
    FileAppend, % A_Now . " heroBtn(offset " . offsetY . "): """ . txt . """`n", %A_Temp%\towerheroes-ocr-ahk.log
    return txt
}

; Read a hero row's title ("Slime King x1" / "Kart Kid x1" / "Oddport x1") in
; the Hero Data menu via OCR — used for slot detection. row is 0-based
; (0 = top row); rows sit 87 baseline px apart.
OcrHeroRowTitle(row := 0) {
    global scaleFactor
    x := Round(745 * scaleFactor)
    y := Round((398 + (row * 87)) * scaleFactor)
    w := Round(345 * scaleFactor)
    h := Round(66  * scaleFactor)
    txt := OcrScreenRegion(x, y, w, h)
    FileAppend, % A_Now . " heroRow" . (row + 1) . ": """ . txt . """`n", %A_Temp%\towerheroes-ocr-ahk.log
    return txt
}

; OCR-first maxed check with the old pixel check as fallback.
; Maxed shows "Upgrade All MAX"; once Slime King's ability unlocks (~15s after
; max) the button becomes green "Ability All 20K" — both count as maxed. A cost
; number means keep upgrading. "" (OCR unavailable) falls back to pixels.
IsMaxedSmart(offsetY) {
    txt := OcrHeroButton(offsetY)
    if (txt != "") {
        if (InStr(txt, "MAX") || InStr(txt, "Ability"))
            return true
        return false
    }
    return IsMaxed(offsetY)
}

; ============================================================
;  MAP SELECTION (Maps tab list)
; ============================================================

; OCR the selected-map header in the left panel ("Castle Town", ...).
OcrSelectedMapHeader() {
    global scaleFactor
    x := Round(165 * scaleFactor)
    y := Round(295 * scaleFactor)
    w := Round(620 * scaleFactor)
    h := Round(95  * scaleFactor)
    txt := OcrScreenRegion(x, y, w, h)
    FileAppend, % A_Now . " mapHeader: """ . txt . """`n", %A_Temp%\towerheroes-ocr-ahk.log
    return txt
}

; All coords on the 2560x1440 baseline. The Maps list's visible area runs
; from y~405 (just under the tab bar) to y~1160, list column x 875-1355
; (centre ~1114), tiles ~141px apart. At the very top of the list, above the
; first map (Castle Town, tile top y~512), sits the special-maps button
; (y~451); the special list holds Tama Park, Cake Factory, The Library, The
; Outdoors, Knoddy's Resort, Metaverse Madness, Oddport Academy, ... (live OCR
; log 2026-11-08). That button scrolls with the list, so it can only be
; clicked once the list is scrolled to the top. The left panel header (y~314)
; shows the currently selected map's name.

; Find and click mapName's tile in the Maps list.
; Reads the WHOLE visible list in one OCR pass with line positions (ocr.ps1
; -Lines) and clicks the matching title where it actually is. The old version
; OCR'd four fixed tile bands and scrolled four wheel ticks between reads; that
; only lines up when one tick = one tile, which held at 1440p on the dev
; machine but not for every user (2026-11-12: users' Oddport picks failing),
; and it never scrolled back up, so a list that opened scrolled down (or
; already in the special list) could never find the map or the special
; button. Now: header already right -> done; otherwise scroll to the top, open
; the special list if asked, scan down 2 ticks at a time (well under one
; screen, whatever a tick is) until the list stops moving, and if the map
; wasn't there, flip the special/normal list and scan again, until the
; deadline. Returns true once the header confirms (or best-effort click).
SelectMapTile(mapName, special := false) {
    global scaleFactor, slowMult
    listX := Round(1114 * scaleFactor)

    ; The lobby remembers the last map, so it may already be selected.
    if (MapNameMatch(OcrSelectedMapHeader(), mapName))
        return true

    ScrollMapListTop()
    probe := ReadMapList()
    ; The panel can be on the Invite tab instead ("No Players Found" /
    ; "Public", live 2026-12-07: the Maps tab click didn't take and the pick
    ; scanned the invite list for 45s). Click the Maps tab again.
    Loop, 2 {
        if (!RegExMatch(probe, "i)Players|Public|Invite"))
            break
        mx := Round(1119 * scaleFactor), my := Round(349 * scaleFactor)
        HoverClick(mx, my)
        ClickGap(1000)
        ScrollMapListTop()
        probe := ReadMapList()
    }
    if (probe = "") {
        ; No OCR: fixed clicks for the maps visible at the top of the normal list.
        fallbackY := 0
        if (mapName = "Corporate Chaos")
            fallbackY := 512 + 141 + 70
        else if (mapName = "Glowing Glacier")
            fallbackY := 512 + (2 * 141) + 70
        if (fallbackY = 0)
            return false
        cy := Round(fallbackY * scaleFactor)
        HoverClick(listX, cy)
        ClickGap(800)
        return true
    }

    ; 75s: the bigger-scale re-reads cost a few seconds per pass
    deadline := A_TickCount + 75000 * slowMult
    flip := special
    Loop {
        CheckForStop()
        if (flip) {
            ClickSpecialMapsButton()
            ScrollMapListTop()
            probe := ""
        }
        if (ScanMapList(mapName, deadline, probe))
            return true
        if (A_TickCount >= deadline)
            return false
        ; Not in this list. Back to the top and flip normal <-> special: covers
        ; a list that was left in the special view, and the button acting as a
        ; toggle (or a back button in the same spot).
        ScrollMapListTop()
        probe := ""
        flip := true
    }
}

; Scan the list downward from where it is. probe = an already-taken read of the
; current view ("" = read it now). True once mapName is clicked and the header
; agrees; false at the bottom of the list or the deadline.
ScanMapList(mapName, deadline, probe := "") {
    global scaleFactor
    listX := Round(1114 * scaleFactor)
    topY  := Round(405 * scaleFactor)
    viewH := Round(755 * scaleFactor)
    inset := Round(35 * scaleFactor)   ; title centre -> tile body, still on the tile
    prev  := "-"
    clicks := 0
    Loop, 30 {
        CheckForStop()
        view := (probe != "") ? probe : ReadMapList()
        probe := ""
        ; Each OCR line is "<y>|<text>", y relative to the top of the view.
        ly := FindMapInView(view, mapName, viewH, inset)
        ; Not seen: read the same view again bigger. Small 1080p titles get
        ; garbled at the default 3x (tester 2026-12-07: Metaverse Madness
        ; never clicked at 1080p); a fresh 4x/5x pass often reads them.
        if (ly < 0 && view != "") {
            Loop, 2 {
                again := ReadMapList(3 + A_Index)
                ly := FindMapInView(again, mapName, viewH, inset)
                if (ly >= 0)
                    break
            }
        }
        if (ly >= 0) {
            cy := topY + ly + inset
            HoverClick(listX, cy)
            ClickGap(1200)
            ; Verify via the left-panel header; one re-read first, the panel
            ; can still be mid-update. A clear mismatch = keep scanning.
            hdr := OcrSelectedMapHeader()
            if (hdr != "" && !MapNameMatch(hdr, mapName)) {
                SleepWithStop(800)
                hdr := OcrSelectedMapHeader()
            }
            if (hdr = "" || MapNameMatch(hdr, mapName))
                return true
            ; Found and clicked the title twice and the header still reads
            ; "wrong": at 1080p the header OCR garbles too, so trust the list.
            clicks += 1
            if (clicks >= 2)
                return true
        }
        if (A_TickCount >= deadline)
            return false
        ; Same text as the last read = the list didn't move: bottom reached.
        norm := MapNameNorm(view)
        if (norm = prev)
            return false
        prev := norm
        ScrollMapList("WheelDown", 2)
        SleepWithStop(600)
    }
    return false
}

; y of mapName's title in an OCR'd list view ("<y>|<text>" lines), or -1.
; A title whose tile runs off the bottom of the view is skipped (scroll
; first) - but only if the click point itself would be off the list: the
; old rule (a full inset of margin) also skipped the last visible tile,
; which is exactly where Metaverse Madness sits in the special list.
FindMapInView(view, mapName, viewH, inset) {
    Loop, Parse, view, `n, `r
    {
        bar := InStr(A_LoopField, "|")
        if (!bar)
            continue
        ly := SubStr(A_LoopField, 1, bar - 1) + 0
        if (!MapNameMatch(SubStr(A_LoopField, bar + 1), mapName))
            continue
        if (ly + inset > viewH - Round(inset / 3))
            continue
        return ly
    }
    return -1
}

; OCR the whole visible list; returns "<y>|<text>" lines ("" = OCR unavailable).
; The raw capture is kept as maplist-last.png in %TEMP% for support.
ReadMapList(scale := 3) {
    global scaleFactor
    ; x starts at 810, not the list's 875: a tester's 1080p screenshot
    ; (2026-12-07, Roblox 1011px tall) had the list ~65 baseline px further
    ; left, so the box cut the first letters off every title and the 3x read
    ; dropped "Metaverse Madness" entirely. The wider box reads it at 3x.
    x := Round(810 * scaleFactor)
    y := Round(405 * scaleFactor)
    w := Round(545 * scaleFactor)
    h := Round(755 * scaleFactor)
    psPath := A_ScriptDir . "\ocr.ps1"
    if (!FileExist(psPath))
        return ""
    outFile := A_Temp . "\towerheroes-ocr-read.txt"
    FileDelete, %outFile%
    cmd := "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ . psPath . """"
         . " -X " . x . " -Y " . y . " -W " . w . " -H " . h . " -Lines -Scale " . scale
         . " -SavePng """ . A_Temp . "\maplist-last.png"""
         . " -OutFile """ . outFile . """"
    RunWait, %cmd%, , Hide
    if (!FileExist(outFile))
        return ""
    FileRead, txt, %outFile%
    txt := Trim(txt, " `t`r`n")
    FileAppend, % A_Now . " mapList(x" . scale . "): """ . StrReplace(StrReplace(txt, "`r"), "`n", " / ") . """`n", %A_Temp%\towerheroes-ocr-ahk.log
    return txt
}

; Hover the list (a click would select a map) and send wheel ticks.
ScrollMapList(dir, ticks) {
    global scaleFactor
    hx := Round(1114 * scaleFactor)
    hy := Round(800 * scaleFactor)
    MouseMove, %hx%, %hy%
    Loop, %ticks% {
        Send, {%dir%}
        SleepWithStop(60)
    }
}

; Scroll all the way up (more ticks than the longest list needs).
ScrollMapListTop() {
    ScrollMapList("WheelUp", 30)
    SleepWithStop(600)
}

; The special-maps button at the top of the list (measured live
; at 1440p, 2026-07-18). Only valid with the list scrolled to the top.
; Hover first and verify: a bare MouseClick here was dropped intermittently
; (live 2026-12-07: twice the special list never opened, the pick scanned the
; whole normal list and ran out its 45s). The button reads "Special Maps" in
; the normal view and "Main Maps" in the special one, so a click that took
; changes the label; retry up to 3x if it didn't.
ClickSpecialMapsButton() {
    global scaleFactor
    sx := Round(1106 * scaleFactor)
    sy := Round(451  * scaleFactor)
    before := MapListLabel(ReadMapList())
    Loop, 3 {
        CheckForStop()
        HoverClick(sx, sy)
        ClickGap(1000)
        if (before = "")
            return
        after := MapListLabel(ReadMapList())
        if (after != "" && after != before)
            return
    }
}

; "special" / "main" from the list's top button, "" if neither is visible.
MapListLabel(view) {
    if (RegExMatch(view, "i)main\s*maps"))
        return "main"
    if (RegExMatch(view, "i)special\s*maps"))
        return "special"
    return ""
}

; Move onto the target, let the hover register, then click. Roblox drops
; bare MouseClicks (instant warp + click) intermittently - live 2026-12-07 a
; run of them was ignored: Create Server, the special-maps button, Ready.
; The point is randomised inside a small circle around the target (radius
; r on the 2560 baseline, default 8px - small enough to stay on the
; smallest button, the hero-menu X) and the cursor arrives in two moves, so
; the game sees real mouse movement over the button before the click.
HoverClick(x, y, r := 8) {
    global scaleFactor
    rad := r * scaleFactor
    Random, ang, 0.0, 6.2831853
    Random, u, 0.0, 1.0
    d := rad * Sqrt(u)
    tx := Round(x + d * Cos(ang)), ty := Round(y + d * Sin(ang))
    Random, ox, -12, 12
    Random, oy, -12, 12
    MouseMove, % tx + ox, % ty + oy, 4
    Random, w1, 60, 120
    SleepWithStop(w1)
    MouseMove, %tx%, %ty%, 3
    Random, w2, 120, 220
    SleepWithStop(w2)
    Click
}

; True if OCR text txt names mapName, tolerating the misreads Roblox's
; late-2026 bold UI font causes in Windows OCR. Offline OCR of real lobby
; screenshots (2026-11-08) gave "Facllltyfrenzy" (Facility Frenzy),
; "Tidal-Takedown", "Grand w!" (Grand Garage) and, for a SUPPORTED map,
; "Oddport Acadeni9" — an exact InStr misses all four. Both sides are lowercased, stripped to letters (drops spaces, dashes,
; digits, "LVL 25+") and i folded into l (OCR swaps i/l/I constantly). If the
; whole name isn't found, any single word of 6+ letters is enough ("Grand w!"
; case). Some maps DO share such words (Facility Frenzy / Facility Raid), but
; the supported maps' long words (castle, radiant, oddport, academy,
; corporate, glowing, glacier) appear in no other tile title in the lobby
; screenshots, and the header check after the click still catches a wrong pick.
; Re-check this if a supported map is added.
MapNameMatch(txt, mapName) {
    if (txt = "")
        return false
    t := MapNameNorm(txt)
    if (InStr(t, MapNameNorm(mapName)))
        return true
    Loop, Parse, mapName, %A_Space%
    {
        w := MapNameNorm(A_LoopField)
        if (StrLen(w) >= 6 && InStr(t, w))
            return true
    }
    ; OCR typos: the whole name within 1 edit per 5 letters of some stretch of
    ; the text. Live 1440p read Corporate Chaos as "Corprate Chaos" — the
    ; misspelled word was the only long one ("chaos" is under 6), so it never
    ; matched and users' Corporate Chaos picks scrolled past it (2026-11-15).
    ; Checked against every map title seen in the lobby (24 + list labels): no
    ; other map comes within 3 edits of a supported one.
    n := MapNameNorm(mapName)
    return FuzzyFindDistance(n, t) <= StrLen(n) // 5
}

; Smallest edit distance between pattern p and ANY substring of t
; (Levenshtein with a free start/end in t).
FuzzyFindDistance(p, t) {
    m := StrLen(p), n := StrLen(t)
    prev := []
    Loop, % n + 1
        prev[A_Index] := 0
    Loop, %m% {
        i := A_Index
        pc := SubStr(p, i, 1)
        cur := [i]
        Loop, %n% {
            j := A_Index
            cost := (pc == SubStr(t, j, 1)) ? 0 : 1
            cur[j + 1] := Min(prev[j] + cost, prev[j + 1] + 1, cur[j] + 1)
        }
        prev := cur
    }
    best := m
    Loop, % n + 1
        best := Min(best, prev[A_Index])
    return best
}

MapNameNorm(s) {
    StringLower, s, s
    s := RegExReplace(s, "[^a-z]")
    return StrReplace(s, "i", "l")
}

; ============================================================
;  PLACEMENT / UPGRADE HELPERS
; ============================================================

; Three randomized clicks inside the placement zone to drop the currently
; selected hero. Placement is coordinate-random (not path-aware) — see notes.
RandomPlaceClicks() {
    global scaleFactor
    Loop, 3 {
        CheckForStop()
        Random, px, % Round(826 * scaleFactor), % Round(1728 * scaleFactor)
        Random, py, % Round(370 * scaleFactor), % Round(996  * scaleFactor)
        HoverClick(px, py)
        SleepWithStop(150)
    }
    SleepWithStop(1000)
}

; Place a hero by hotkey and confirm via a white card pixel. Leaves the hero
; panel OPEN on success. Returns true if placed, false if retries exhausted.
PlaceHeroByCard(hotkey, label, cardCheckX, cardCheckY, closeHeroX, closeHeroY) {
    retries    := 0
    maxRetries := 10
    Loop {
        CheckForStop()
        if (retries >= maxRetries)
            return false
        retries += 1
        UpdateStatus("Placing " label ", attempt " retries)

        Send, %hotkey%
        SleepWithStop(500)
        RandomPlaceClicks()

        Send, %hotkey%   ; deselect
        SleepWithStop(500)
        Send, n          ; open hero panel
        SleepWithStop(2000)

        PixelGetColor, cardColor, %cardCheckX%, %cardCheckY%, RGB
        if ((cardColor & 0xFFFFFF) = 0xFFFFFF) {
            UpdateStatus(label " placed successfully")
            return true
        }

        UpdateStatus(label " not placed, retrying")
        HoverClick(closeHeroX, closeHeroY)
        ClickGap(1000)
    }
}

; Place Slime King (hotkey 2) and confirm via FindSlimeSlot (it can land in
; slot 1 or 2). Leaves the hero panel OPEN on success.
PlaceSlimeKing(closeHeroX, closeHeroY) {
    retries    := 0
    maxRetries := 10
    Loop {
        CheckForStop()
        if (retries >= maxRetries)
            return false
        retries += 1
        UpdateStatus("Placing Slime King, attempt " retries)

        Send, 2
        SleepWithStop(500)
        RandomPlaceClicks()

        Send, 2          ; deselect
        SleepWithStop(500)
        Send, n          ; open hero panel
        SleepWithStop(2000)

        if (FindSlimeSlot() > 0) {
            UpdateStatus("Slime King placed successfully")
            return true
        }

        UpdateStatus("Slime King not placed, retrying")
        HoverClick(closeHeroX, closeHeroY)
        ClickGap(1000)
    }
}

; True if color c is within +/- tol on every RGB channel of reference ref.
; Used for card-slot "placed" detection where art can vary by a few values.
ColorClose(c, ref, tol) {
    r1 := (c   >> 16) & 0xFF, g1 := (c   >> 8) & 0xFF, b1 := c   & 0xFF
    r2 := (ref >> 16) & 0xFF, g2 := (ref >> 8) & 0xFF, b2 := ref & 0xFF
    return (Abs(r1 - r2) <= tol && Abs(g1 - g2) <= tol && Abs(b1 - b2) <= tol)
}

; True if any pixel in a short vertical strip around (x, yc) matches the grey
; "filled" color. Scanning a strip (rather than one pixel) tolerates a few px
; of drift in the thin grey trim of a filled card slot.
SlotFilledGrey(x, yc, ref, tol) {
    dy := -6
    while (dy <= 6) {
        PixelGetColor, c, % x, % (yc + dy), RGB
        if (ColorClose(c, ref, tol))
            return true
        dy += 2
    }
    return false
}

; Upgrade a hero (hero panel must be open) by clicking its upgrade button until
; IsMaxed() reports maxed, bounded by [minSeconds, maxSeconds].
;   offsetY    : vertical offset for the hero's slot (0 = top slot)
;   minSeconds : always upgrade at least this long before trusting IsMaxed
;                (guards against a false-positive "maxed" pixel read)
;   maxSeconds : hard cap so a miscalibrated IsMaxed can never hang the run
UpgradeHeroUntilMaxed(upgradeX, upgradeY, offsetY, minSeconds, maxSeconds, label) {
    global robloxDead
    consecutiveMax := 0
    deadReads      := 0
    upgradeStart   := A_TickCount
    Loop {
        CheckForStop()

        ; Bail out early if Roblox died — no point clicking a dead window.
        ; Require a few consecutive misses so a transient hiccup won't trip it.
        if (!RobloxAlive()) {
            deadReads += 1
            if (deadReads >= 3) {
                robloxDead := true
                UpdateStatus("Roblox closed during upgrade — restarting")
                return
            }
            Sleep, 1000
            continue
        }
        deadReads := 0

        elapsed := Floor((A_TickCount - upgradeStart) / 1000)

        if (elapsed >= minSeconds && IsMaxedSmart(offsetY)) {
            consecutiveMax += 1
            if (consecutiveMax >= 2) {
                UpdateStatus(label " maxed (" elapsed "s)")
                return
            }
        } else {
            consecutiveMax := 0
        }

        if (elapsed >= maxSeconds) {
            UpdateStatus(label " upgrade cap reached (" elapsed "s)")
            return
        }

        UpdateStatus("Upgrading " label " (" elapsed "s)")
        MouseClick, left, %upgradeX%, %upgradeY%
        Sleep, 5000
    }
}

; ============================================================
;  ENTRY POINT
; ============================================================

UpdateStatus("Macro started")
UpdateStatus("Closing existing Roblox windows")
CloseRobloxWindows()

if (A_Args.Length > 0 && A_Args[1] = "stop") {
    UpdateStatus("Macro stopped by user.")
    ExitApp
}

if (testingMode) {
    UpdateStatus("Test mode enabled")
    TestSlimeKingDetection()
    ExitApp
}

; ============================================================
;  FULL RESTART  (first launch + after fatal errors)
; ============================================================

FullRestart:
; A stop pressed just before a restart must win — otherwise we'd relaunch
; Roblox (and open a fresh browser tab) on our way out.
CheckForStop()
; Close any existing Roblox client before relaunching. Timeout paths (play
; button, ready button, map pick, placement) arrive here with a live-but-
; stuck client — relaunching on top of it is unreliable. No-op if it died.
if (hasLaunchedOnce) {
    UpdateStatus("Closing Roblox before restart")
    CloseRobloxWindows()
}
; Count every restart after the first launch (initial fall-through is not one).
if (hasLaunchedOnce) {
    restartCount += 1
    WriteStats()
}
hasLaunchedOnce := true
robloxDead := false

FileDelete, %macroRunningFile%
FileAppend, running, %macroRunningFile%

WriteStats()
; Up to 3 attempts in auto mode: deep link, deep link, then the browser URL.
; In browser mode the first (browser) attempt failing is fatal, as before.
usedBrowserLaunch := false
pendingDeeplinkJoin := false
robloxID := 0
Loop, 3 {
    CheckForStop()
    useDeeplink := (launchMethod = "auto" && deeplinkFails < 2)
    if (useDeeplink) {
        UpdateStatus("Launching Roblox (deep link)")
        deepUrl := "roblox://experiences/start?placeId=4646477729&linkCode=30153874208011614870924132818489"
        ; Prefer invoking the player exe directly — identical to what the
        ; protocol handler does ("RobloxPlayerBeta.exe" %1) but immune to
        ; stale/broken roblox:// registrations (see FindRobloxPlayerExe).
        ; UseErrorLevel: a plain failed Run throws a blocking error dialog
        ; and kills the thread — the fallback would never fire. Swallow it
        ; and count the attempt as failed immediately (no 20s wait).
        playerExe := FindRobloxPlayerExe()
        if (playerExe != "")
            Run, "%playerExe%" "%deepUrl%", , UseErrorLevel
        else
            Run, %deepUrl%, , UseErrorLevel
        if (ErrorLevel) {
            deeplinkFails += 1
            UpdateStatus(deeplinkFails >= 2 ? "Deep link unavailable - switching to browser launch" : "Deep link launch failed - retrying")
            Continue
        }
    } else {
        UpdateStatus("Launching Roblox (browser)")
        Run, https://www.roblox.com/games/4646477729/Tower-Heroes?privateServerLinkCode=30153874208011614870924132818489
        usedBrowserLaunch := true
    }
    SleepWithStop(15000)

    WinGet, robloxID, ID, ahk_exe RobloxPlayerBeta.exe
    if (!robloxID) {
        UpdateStatus("Waiting for Roblox to start")
        SleepWithStop(5000)
        WinGet, robloxID, ID, ahk_exe RobloxPlayerBeta.exe
    }
    if (robloxID) {
        pendingDeeplinkJoin := useDeeplink
        Break
    }
    if (!useDeeplink)
        Break
    deeplinkFails += 1
    UpdateStatus(deeplinkFails >= 2 ? "Deep link failed twice - switching to browser launch" : "Deep link launch failed - retrying")
}

if (robloxID) {
    UpdateStatus("Roblox launcher detected")
    ; Only a browser launch leaves a tab behind — the deep link never opens one.
    if (usedBrowserLaunch)
        CloseLeftoverBrowserTab()
    WinActivate, ahk_id %robloxID%
    SleepWithStop(1000)
    SleepWithStop(5000)
} else {
    MsgBox, 48, Roblox Launch Error, Roblox player was not detected. Please ensure Roblox is installed and logged in, then rerun.
    ExitApp
}

; Fullscreen check
WinGetPos, X, Y, Width, Height, ahk_id %robloxID%
if (Width < A_ScreenWidth - 5 || Height < A_ScreenHeight - 5) {
    UpdateStatus("Roblox not fullscreen, attempting fullscreen")
    WinActivate, ahk_exe RobloxPlayerBeta.exe
    SleepWithStop(500)
    Send, {F11}
    SleepWithStop(2000)
    startFS := A_TickCount
    Loop {
        CheckForStop()
        WinGetPos, X, Y, Width, Height, ahk_id %robloxID%
        if (X = 0 && Y = 0 && Width = A_ScreenWidth && Height = A_ScreenHeight) {
            UpdateStatus("Roblox is now fullscreen")
            Break
        }
        elapsedFS := Floor((A_TickCount - startFS) / 1000)
        if (elapsedFS >= 10 * slowMult) {
            UpdateStatus("Fullscreen check timeout, proceeding anyway")
            Break
        }
        SleepWithStop(500)
    }
}

; Play button pixel search coords (set once, reused each round)
playX      := Round(1167 * scaleFactor)
playY      := Round(1194 * scaleFactor)
scanRadius := 5
playX1     := playX - scanRadius
playY1     := playY - scanRadius
playX2     := playX + scanRadius
playY2     := playY + scanRadius

; ============================================================
;  RESTART GAME  (re-entry after each completed round)
; ============================================================

RestartGame:
WinGet, robloxID, ID, ahk_exe RobloxPlayerBeta.exe
WinActivate, ahk_id %robloxID%
SleepWithStop(500)

; --- Wait for play button ---
UpdateStatus("Looking for play button")
start := A_TickCount
Loop {
    CheckForStop()
    elapsed := Floor((A_TickCount - start) / 1000)
    UpdateStatus("Looking for play button (" elapsed "s)")
    PixelSearch, FoundX, FoundY, %playX1%, %playY1%, %playX2%, %playY2%, 0x66DF51, 50, Fast RGB
    if (!ErrorLevel) {
        UpdateStatus("Play button found at " elapsed "s")
        pendingDeeplinkJoin := false
        afterRound := false
        Break
    }
    ; Back from a round the lobby teleport can take a while; 60s there.
    if (elapsed >= (afterRound ? 60 : 30) * slowMult) {
        if (pendingDeeplinkJoin) {
            ; The deep link opened Roblox but never got into the game. One
            ; status line (not two) so main.js's poll can't miss the one the
            ; restart webhook keys on (", full restart" suffix).
            deeplinkFails += 1
            pendingDeeplinkJoin := false
            UpdateStatus(deeplinkFails >= 2 ? "Deep link didn't join twice, full restart" : "Deep link didn't join, full restart")
        } else {
            UpdateStatus("Play button timeout, full restart")
        }
        Goto FullRestart
    }
    SleepWithStop(1000)
}

; The Play button shows before a slow PC is ready for input, so slow
; mode lets it settle (6s) before the first menu click.
SleepWithStop(slowMult > 1 ? 3000 : 500)
UpdateStatus("Game loaded — checking auto-skip")
DismissQuestPopups()
CheckAutoSkip()
SleepWithStop(3000)

; --- Activate window ---
; Never fall back to a Chrome_WidgetWin_1 window here (old behavior): that
; class is the user's browser, and activating it means the lobby clicks land
; in their browser. If the client is gone, the ready-button timeout below
; routes to FullRestart.
UpdateStatus("Starting Game")
WinActivate, ahk_exe RobloxPlayerBeta.exe
ClickGap(500)

; --- Lobby clicks ---
x1 := Round(80  * scaleFactor) , y1 := Round(813  * scaleFactor)
x2 := Round(480 * scaleFactor) , y2 := Round(1131 * scaleFactor)
x3 := Round(468 * scaleFactor) , y3 := Round(571  * scaleFactor)
x4 := Round(427 * scaleFactor) , y4 := Round(541  * scaleFactor)
x5 := Round(327 * scaleFactor) , y5 := Round(1131 * scaleFactor)

DismissQuestPopups()
HoverClick(x1, y1)
ClickGap(1000)
CheckForStop()
DismissQuestPopups()
HoverClick(x2, y2)
ClickGap(1000)
CheckForStop()
DismissQuestPopups()
HoverClick(x3, y3)
ClickGap(1000)
CheckForStop()

; --- Map selection ---
; Castle Town is the game's default selection, so it skips straight to the
; next click. Other maps: click the Maps tab, then find the map's tile in the
; scrollable list (SelectMapTile — OCR the tile titles, scrolling as needed).
if (selectedMap != "Castle Town") {
    UpdateStatus("Selecting map: " . selectedMap)
    mapsTabX := Round(1119 * scaleFactor)
    mapsTabY := Round(349  * scaleFactor)
    DismissQuestPopups()
    HoverClick(mapsTabX, mapsTabY)
    ClickGap(1000)
    CheckForStop()
    ; Oddport Academy and Metaverse Madness are SPECIAL maps: they live in the
    ; list behind the special-maps button, which SelectMapTile clicks after
    ; scrolling to the top.
    mapSpecial := (selectedMap = "Oddport Academy" || selectedMap = "Metaverse Madness")
    mapOk := SelectMapTile(selectedMap, mapSpecial)
    ; A quest popup that landed mid-pick blocks the list: clear it and
    ; redo the pick once (Maps tab again in case the popup reset the view).
    if (!mapOk && DismissQuestPopups()) {
        HoverClick(mapsTabX, mapsTabY)
        ClickGap(1000)
        mapOk := SelectMapTile(selectedMap, mapSpecial)
    }
    if (!mapOk) {
        UpdateStatus("Could not find map '" . selectedMap . "' — full restart")
        Goto FullRestart
    }
    UpdateStatus("Map selected: " . selectedMap)
    ClickGap(1000)
    CheckForStop()
}

DismissQuestPopups()
HoverClick(x4, y4)
ClickGap(1000)
CheckForStop()
DismissQuestPopups()
HoverClick(x5, y5)
ClickGap(1000)
SleepWithStop(10000)

; --- Wait for ready button ---
readyX      := Round(1135 * scaleFactor)
readyY      := Round(1174 * scaleFactor)
readyRadius := 5
readyX1     := readyX - readyRadius
readyY1     := readyY - readyRadius
readyX2     := readyX + readyRadius
readyY2     := readyY + readyRadius

mapCheckX := Round(1051 * scaleFactor)
mapCheckY := Round(59   * scaleFactor)
mapColor  := 0x7FCE34

start2 := A_TickCount
Loop {
    CheckForStop()
    elapsed2 := Floor((A_TickCount - start2) / 1000)
    UpdateStatus("Waiting for ready button (" elapsed2 "s)")
    DismissQuestPopups()
    PixelSearch, FoundX2, FoundY2, %readyX1%, %readyY1%, %readyX2%, %readyY2%, 0x66DF51, 50, Fast RGB
    if (!ErrorLevel) {
        UpdateStatus("Ready button found at " elapsed2 "s")
        SleepWithStop(2000)
        ; Hover, then click: a bare MouseClick here was dropped (live
        ; 2026-12-07: "Ready 0/1" never changed, the map never loaded and the
        ; macro went on to place heroes in the waiting room). Re-click while
        ; the button is still up.
        HoverClick(readyX, readyY)
        lastReadyClick := A_TickCount

        ; Wait for map to load
        startMap := A_TickCount
        mapLoaded := false
        Loop {
            CheckForStop()
            PixelGetColor, mapPixel, %mapCheckX%, %mapCheckY%, RGB
            if ((mapPixel & 0xFFFFFF) = mapColor) {
                UpdateStatus("Map loaded")
                mapLoaded := true
                Break
            }
            elapsedMap := Floor((A_TickCount - startMap) / 1000)
            if (elapsedMap >= 30 * slowMult)
                Break
            if (A_TickCount - lastReadyClick >= 4000) {
                PixelSearch, rX, rY, %readyX1%, %readyY1%, %readyX2%, %readyY2%, 0x66DF51, 50, Fast RGB
                if (!ErrorLevel) {
                    UpdateStatus("Ready didn't register, clicking again")
                    HoverClick(readyX, readyY)
                    lastReadyClick := A_TickCount
                }
            }
            SleepWithStop(1000)
        }
        if (!mapLoaded) {
            UpdateStatus("Map load timeout, full restart")
            Goto FullRestart
        }
        Break
    }
    if (elapsed2 >= 30 * slowMult) {
        UpdateStatus("Ready button timeout, full restart")
        Goto FullRestart
    }
    SleepWithStop(1000)
}

; ============================================================
;  PLACEMENT SETUP
; ============================================================

; Map clock for the 14-minute completion failsafe (Phase 3). Starts here —
; the moment we're in the match — and resets on every fresh map attempt.
mapStartTick := A_TickCount

UpdateStatus("Gathering Mana")
manaStart := A_TickCount
manaDead  := 0
Loop {
    CheckForStop()
    if (!RobloxAlive()) {
        manaDead += 1
        if (manaDead >= 3) {
            UpdateStatus("Roblox closed while gathering mana — restarting")
            Goto FullRestart
        }
    } else {
        manaDead := 0
    }
    if (Floor((A_TickCount - manaStart) / 1000) >= 30)
        Break
    Sleep, 1000
}
if (aiMap)
    AiCameraView()
else
    PreparePlacementView()

closeHeroX := Round(1889 * scaleFactor)
closeHeroY := Round(320  * scaleFactor)

; ============================================================
;  PHASE 1 — PLACE ALL HEROES, THEN CONFIRM VIA CARD SLOTS
;  Run the placement sequence for every hero in the loadout (hotkey =
;  loadout slot: Kart Kid 1, Slime King 2, Oddport 3 on non-Castle-Town
;  maps), then open the hero menu once and check the hero-card slots.
;  A slot reading its logged "used up" color means that hero is placed;
;  all used up = the full loadout is on the field.
;  Card-slot coords + "placed" colors were measured live.
;
;  The grey cards fill top-down in PLACEMENT order, not loadout order: with
;  Kart Kid + Oddport down and Slime King missing, cards 1-2 are grey and
;  card 3 is empty. So the cards tell us HOW MANY heroes are placed, never
;  WHICH. A retry therefore runs every hero again; a placed hero's key is a
;  no-op in game (its card is used up), so re-sending it is harmless.
; ============================================================

; A placed hero greys its card slot out (~0x575857). An EMPTY slot is
; transparent, so its color depends on the background and can't be matched —
; we therefore only detect the grey "filled" state (grey = placed, anything
; else = not placed). Slots 1/2 are real grey samples measured
; live; slot 3 is extrapolated from their ~94px baseline pitch.
CARD_GREY := 0x575857                  ; grey shown on a filled/used card slot
CARD_TOL  := 24                        ; per-channel color tolerance
cardX := [Round(1872 * scaleFactor), Round(1870 * scaleFactor), Round(1870 * scaleFactor), Round(1870 * scaleFactor)]
cardY := [Round(422  * scaleFactor), Round(516  * scaleFactor), Round(610  * scaleFactor), Round(704  * scaleFactor)]

; AI Placement maps: each hero goes on its own spot (AiPlaceHeroes). Leaves
; the hero menu open on success, like the classic loop below.
if (aiMap) {
    if (!AiPlaceHeroes()) {
        UpdateStatus("AI Placement failed, full restart")
        Goto FullRestart
    }
}

placeAttempts    := 0
maxPlaceAttempts := 10

if (!aiMap)
Loop {
    CheckForStop()
    if (placeAttempts >= maxPlaceAttempts) {
        UpdateStatus("Hero placement failed, full restart")
        Goto FullRestart
    }
    placeAttempts += 1

    ; Run the placement sequence for every hero. First attempt: nothing is
    ; placed yet, so each key press just switches the selection and one
    ; deselect of the last key at the end is enough. Retries: some heroes are
    ; already down (their keys are no-ops), so a failed hero could be left in
    ; hand with no later key press to clear it. Deselect after EACH hero
    ; instead (a no-op if it got placed or was already down).
    Loop, %heroCount% {
        heroIdx := A_Index
        heroName := heroNames[heroIdx]
        UpdateStatus("Placing " . heroName . " (attempt " . placeAttempts . ")")
        Send, %heroIdx%
        SleepWithStop(500)
        RandomPlaceClicks()
        if (placeAttempts > 1) {
            Send, %heroIdx%   ; deselect if this hero is still in hand
            SleepWithStop(300)
        }
    }

    if (placeAttempts = 1) {
        Send, %heroCount%   ; deselect the last hero
        SleepWithStop(300)
    }
    Send, n
    SleepWithStop(2000)

    ; Scan a short vertical strip around each logged point so a few px of drift
    ; still catches the grey trim of a filled card. Log the center colors seen
    ; so the references can be tuned if needed.
    placedCount := 0
    cardLog     := ""
    Loop, %heroCount% {
        cardIdx := A_Index
        cardFilled := SlotFilledGrey(cardX[cardIdx], cardY[cardIdx], CARD_GREY, CARD_TOL)
        if (cardFilled)
            placedCount += 1
        px := cardX[cardIdx], py := cardY[cardIdx]
        PixelGetColor, cardC, %px%, %py%, RGB
        cardLog .= (cardIdx > 1 ? ", " : "") . "card " . cardIdx . " " . Format("0x{:06X}", cardC & 0xFFFFFF)
                 . " (" . (cardFilled ? "filled" : "empty") . ")"
    }
    UpdateStatus("Cards: " . cardLog)

    if (placedCount >= heroCount) {
        UpdateStatus("All heroes placed")
        Break
    }
    UpdateStatus(placedCount . "/" . heroCount . " heroes placed, retrying all")

    ; Close the menu before retrying the placement sequence.
    HoverClick(closeHeroX, closeHeroY)
    ClickGap(1000)
}

; ============================================================
;  SLOT DETECTION
;  The hero menu lists the placed heroes in arbitrary row order. Primary:
;  OCR each row's title ("Slime King x1" / "Kart Kid x1" / "Oddport x1")
;  and match by name; rows OCR couldn't identify are filled in by
;  elimination (loadout order when several are unknown). 2-hero fallback
;  (OCR unavailable): legacy white pixel probe at the slot-1 title —
;  unreliable at 1080p (lands on grey past the title text), last resort.
; ============================================================

slotHero := ["", "", "", ""]
Loop, %heroCount% {
    rowTxt := OcrHeroRowTitle(A_Index - 1)
    slotHero[A_Index] := HeroFromRowText(rowTxt)
}
if (heroCount = 2 && slotHero[1] = "" && slotHero[2] = "") {
    slimeCheckX := Round(1069 * scaleFactor)
    slimeCheckY := Round(425  * scaleFactor)
    PixelGetColor, slotCheckColor, %slimeCheckX%, %slimeCheckY%, RGB
    slotHero[1] := ColorClose(slotCheckColor, 0xFFFFFF, 24) ? "Slime King" : "Kart Kid"
}
; Fill unidentified rows with the heroes not seen yet, in loadout order.
remaining := []
Loop, %heroCount% {
    candName := heroNames[A_Index]
    seen := false
    Loop, %heroCount% {
        if (slotHero[A_Index] = candName)
            seen := true
    }
    if (!seen)
        remaining.Push(candName)
}
Loop, %heroCount% {
    if (slotHero[A_Index] = "" && remaining.Length() > 0)
        slotHero[A_Index] := remaining.RemoveAt(1)
}
slotMsg := ""
Loop, %heroCount%
    slotMsg .= (A_Index > 1 ? ", " : "") . "slot " . A_Index . ": " . slotHero[A_Index]
UpdateStatus("Slots — " . slotMsg)

; ============================================================
;  PHASE 2 — UPGRADE ALL HEROES (top row first, each until maxed)
; ============================================================

; Upgrade-button coords + IsMaxed row offset per slot (rows sit 87 baseline
; px apart; slots 3-4 are extrapolated from the measured slot-2 row).
upX := [Round(1262 * scaleFactor), Round(1327 * scaleFactor), Round(1327 * scaleFactor), Round(1327 * scaleFactor)]
upY := [Round(425  * scaleFactor), Round(512  * scaleFactor), Round(599  * scaleFactor), Round(686  * scaleFactor)]

; Upgrade order = menu rows top to bottom, except Buzzer goes LAST: its
; upgrades get pricey fast (10K, 12K, 16K...), so going first it burned its
; whole cap waiting on mana (live 2026-12-07: capped at 16K with 44K mana by
; the end). Last, it upgrades on mana banked during the summoners' turns.
upOrder := []
buzzSlot := 0
Loop, %heroCount% {
    if (slotHero[A_Index] = "Buzzer")
        buzzSlot := A_Index
    else
        upOrder.Push(A_Index)
}
if (buzzSlot)
    upOrder.Push(buzzSlot)

for upI, s in upOrder {
    upName  := slotHero[s]
    upLabel := (upName != "" ? upName : "Hero") . " (slot " . s . ")"
    ; Failsafe move-on cap: 150s per hero (Buzzer 360s - it's last and the
    ; only damage dealer). IsMaxedSmart ends the loop early on a MAX read,
    ; so this is just the ceiling if MAX is never seen.
    upCap := (upName = "Buzzer") ? 360 : 150
    UpgradeHeroUntilMaxed(upX[s], upY[s], Round(87 * (s - 1) * scaleFactor), 60, upCap, upLabel)
    if (robloxDead)
        Break
}

; A disconnect during upgrades trips this flag — rejoin instead of pressing on.
if (robloxDead)
    Goto FullRestart

; ============================================================
;  PHASE 3 — WAIT FOR MAP COMPLETION
; ============================================================

HoverClick(closeHeroX, closeHeroY)
ClickGap(500)
UpdateStatus("Waiting for map completion")
SleepWithStop(10000)

; The green difficulty label ("Easy") on the end dialog. Searched in a band,
; not one pixel: the dialog widens with the map name, so the label moves -
; on Metaverse Madness the old fixed point (1641,641) landed 1px left of
; the "E" and the win was never seen (live 2026-12-07).
mapCompleteX1 := Round(1600 * scaleFactor), mapCompleteX2 := Round(1700 * scaleFactor)
mapCompleteY1 := Round(636  * scaleFactor), mapCompleteY2 := Round(646  * scaleFactor)
returnX      := Round(1535 * scaleFactor)
returnY      := Round(995  * scaleFactor)

consecutiveMatches := 0
mapDead := 0
Loop {
    CheckForStop()

    ; 14-minute failsafe: if the map hasn't finished in time, something's stuck
    ; (missed completion pixel, a wave we can't clear) — restart instead of
    ; waiting forever. Measured from map start (see mapStartTick above).
    if (A_TickCount - mapStartTick >= 840000) {
        UpdateStatus("Map not completed in 14 min — restarting")
        Goto FullRestart
    }

    ; Auto-rejoin if Roblox drops while we wait for the map to finish.
    if (!RobloxAlive()) {
        mapDead += 1
        if (mapDead >= 3) {
            UpdateStatus("Roblox closed before map finished — restarting")
            Goto FullRestart
        }
        Sleep, 1000
        continue
    }
    mapDead := 0

    PixelSearch, mcX, mcY, %mapCompleteX1%, %mapCompleteY1%, %mapCompleteX2%, %mapCompleteY2%, 0x7FCE34, 0, Fast RGB
    if (ErrorLevel = 0)
        consecutiveMatches += 1
    else
        consecutiveMatches := 0

    if (consecutiveMatches >= 3) {
        UpdateStatus("Map completed")
        Break
    }
    Sleep, 1000
}

; Round cleared — bump the counter shown in the overlay.
roundsCompleted += 1
WriteStats()

; Hold the "Game Complete" dialog briefly so the app can OCR the coins/XP
; rewards off it (main.js triggers the capture on the "Map completed" status).
; 5s (was 4s): the reward read now captures, paints out the coin icon and
; re-OCRs the strip, ~2-3s per pass, so 4s left no room for the retry pass.
; The same hold covers the "Game Over" dialog on a lost round.
SleepWithStop(5000)

; Return to Lobby. Hover first and re-click while the end dialog's green
; label is still up: a lone MouseClick sometimes didn't register (live
; 2026-12-07, Metaverse Madness: play-button timeout -> full restart).
Loop, 3 {
    CheckForStop()
    HoverClick(returnX, returnY)
    SleepWithStop(3000)
    PixelSearch, mcX, mcY, %mapCompleteX1%, %mapCompleteY1%, %mapCompleteX2%, %mapCompleteY2%, 0x7FCE34, 0, Fast RGB
    if (ErrorLevel)
        Break
}
SleepWithStop(2000)
afterRound := true
Goto RestartGame

; ============================================================
;  IDLE LOOP
; ============================================================

FileDelete, %macroRunningFile%
Loop {
    CheckForStop()
    SleepWithStop(1000)
}
