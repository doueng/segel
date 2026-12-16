// Formal state-machine specification for segel (Wayland compositor + key router).
// Checked with `quint run` and `quint verify` inside check.sh.
module segel {
  pure val WS_IDS = Set(1, 2, 3, 4)
  pure val WIN_IDS = Set(1, 2, 3, 4)
  pure val HOLD_KEYS = Set(1, 2) // 1 = SUPER+SHIFT+M, 2 = SUPER+M

  var activeWs: int
  var focused: int                    // 0 = none
  var winWs: int -> int               // win_id -> ws (only for mapped windows)
  var fullscreenWs: int -> int        // ws -> win_id (0 = none)

  // Declarative Rex tab group on workspace 1
  var rexTabs: Set[int]
  var rexActiveTab: int               // 0 = none

  // Key router state (mirrors src/input/router.malm)
  var activeHold: int                 // 0 = none, else hold binding id
  var holdStarts: int
  var holdEnds: int
  var activeLeader: int               // 0 = none, 1 = root, 2 = sub-prefix
  var overlayOpen: bool

  action init = all {
    activeWs' = 1,
    focused' = 0,
    winWs' = Map(),
    fullscreenWs' = Map(1 -> 0, 2 -> 0, 3 -> 0, 4 -> 0),
    rexTabs' = Set(),
    rexActiveTab' = 0,
    activeHold' = 0,
    holdStarts' = 0,
    holdEnds' = 0,
    activeLeader' = 0,
    overlayOpen' = false,
  }

  def winsOn(ws: int): Set[int] =
    winWs.keys().filter(w => winWs.get(w) == ws)

  action mapWindow(w: int, ws: int): bool = all {
    w.in(WIN_IDS),
    ws.in(WS_IDS),
    not(w.in(winWs.keys())),
    winWs' = winWs.put(w, ws),
    focused' = if (ws == activeWs) w else focused,
    activeWs' = activeWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    activeLeader' = activeLeader,
    overlayOpen' = overlayOpen,
  }

  action unmapWindow(w: int): bool = all {
    w.in(winWs.keys()),
    val ws = winWs.get(w)
    val nextWinWs = winWs.keys().exclude(Set(w)).mapBy(k => winWs.get(k))
    val nextTabs = rexTabs.exclude(Set(w))
    val remainingActive = nextWinWs.keys().filter(k => nextWinWs.get(k) == activeWs)
    all {
      winWs' = nextWinWs,
      rexTabs' = nextTabs,
      rexActiveTab' =
        if (rexActiveTab == w)
          if (nextTabs.size() > 0) nextTabs.fold(0, (acc, x) => if (acc == 0) x else acc) else 0
        else rexActiveTab,
      fullscreenWs' =
        if (fullscreenWs.get(ws) == w) fullscreenWs.put(ws, 0) else fullscreenWs,
      focused' =
        if (focused == w)
          if (remainingActive.size() > 0)
            remainingActive.fold(0, (acc, x) => if (acc == 0) x else acc)
          else 0
        else focused,
      activeWs' = activeWs,
      activeHold' = activeHold,
      holdStarts' = holdStarts,
      holdEnds' = holdEnds,
      activeLeader' = activeLeader,
      overlayOpen' = overlayOpen,
    }
  }

  action switchWorkspace(ws: int): bool = all {
    ws.in(WS_IDS),
    ws != activeWs,
    val onTarget = winsOn(ws)
    all {
      activeWs' = ws,
      focused' = if (onTarget.size() > 0) onTarget.fold(0, (acc, x) => if (acc == 0) x else acc) else 0,
      winWs' = winWs,
      fullscreenWs' = fullscreenWs,
      rexTabs' = rexTabs,
      rexActiveTab' = rexActiveTab,
      activeHold' = activeHold,
      holdStarts' = holdStarts,
      holdEnds' = holdEnds,
      activeLeader' = activeLeader,
      overlayOpen' = overlayOpen,
    }
  }

  action addToRexTabs(w: int): bool = all {
    w.in(winWs.keys()),
    winWs.get(w) == 1,
    rexTabs' = rexTabs.union(Set(w)),
    rexActiveTab' = w,
    focused' = if (activeWs == 1) w else focused,
    activeWs' = activeWs,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    activeLeader' = activeLeader,
    overlayOpen' = overlayOpen,
  }

  action toggleFullscreen = all {
    focused != 0,
    fullscreenWs' = fullscreenWs.put(activeWs, if (fullscreenWs.get(activeWs) == focused) 0 else focused),
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    activeLeader' = activeLeader,
    overlayOpen' = overlayOpen,
  }

  action holdPress(hk: int): bool = all {
    hk.in(HOLD_KEYS),
    activeHold == 0,
    activeHold' = hk,
    holdStarts' = holdStarts + 1,
    holdEnds' = holdEnds,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeLeader' = activeLeader,
    overlayOpen' = overlayOpen,
  }

  action holdRelease = all {
    activeHold != 0,
    activeHold' = 0,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds + 1,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeLeader' = activeLeader,
    overlayOpen' = overlayOpen,
  }

  action enterLeader = all {
    activeLeader == 0,
    not(overlayOpen),
    activeLeader' = 1,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    overlayOpen' = overlayOpen,
  }

  // Pressing a bare modifier key (Shift/Alt) inside leader mode NEVER cancels leader!
  action leaderModifierPress = all {
    activeLeader > 0,
    activeLeader' = activeLeader,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    overlayOpen' = overlayOpen,
  }

  action leaderAdvanceOrFire = all {
    activeLeader > 0,
    activeLeader' = if (activeLeader == 1) 2 else 0,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
    overlayOpen' = overlayOpen,
  }

  action toggleOverlay = all {
    overlayOpen' = not(overlayOpen),
    activeLeader' = 0,
    activeWs' = activeWs,
    focused' = focused,
    winWs' = winWs,
    fullscreenWs' = fullscreenWs,
    rexTabs' = rexTabs,
    rexActiveTab' = rexActiveTab,
    activeHold' = activeHold,
    holdStarts' = holdStarts,
    holdEnds' = holdEnds,
  }

  action step = any {
    nondet w = oneOf(WIN_IDS)
    nondet ws = oneOf(WS_IDS)
    mapWindow(w, ws),
    nondet w = oneOf(WIN_IDS)
    unmapWindow(w),
    nondet ws = oneOf(WS_IDS)
    switchWorkspace(ws),
    nondet w = oneOf(WIN_IDS)
    addToRexTabs(w),
    toggleFullscreen,
    nondet hk = oneOf(HOLD_KEYS)
    holdPress(hk),
    holdRelease,
    enterLeader,
    leaderModifierPress,
    leaderAdvanceOrFire,
    toggleOverlay,
  }

  // ---------------------- Safety Invariants ----------------------

  val focusValid: bool =
    if (focused == 0)
      winsOn(activeWs).size() == 0
    else
      focused.in(winWs.keys()) and winWs.get(focused) == activeWs

  val tabsValid: bool =
    rexTabs.forall(w => w.in(winWs.keys()) and winWs.get(w) == 1) and
    (if (rexActiveTab == 0) rexTabs.size() == 0 else rexActiveTab.in(rexTabs))

  val fullscreenValid: bool =
    WS_IDS.forall(ws =>
      val f = fullscreenWs.get(ws)
      f == 0 or (f.in(winWs.keys()) and winWs.get(f) == ws)
    )

  val holdReleaseOnce: bool =
    holdEnds <= holdStarts and
    (if (activeHold == 0) holdStarts == holdEnds else holdStarts == holdEnds + 1)

  val overlayExcludesLeader: bool =
    not(overlayOpen and activeLeader > 0)

  val allInvariants: bool =
    focusValid and tabsValid and fullscreenValid and holdReleaseOnce and overlayExcludesLeader
}
