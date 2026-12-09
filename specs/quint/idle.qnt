// ext-idle-notify-v1 with idle-inhibit-unstable-v1 in segel (T399).
//
// wlroots 0.20 runs each notification's timer (types/wlr_idle_notify_v1.c);
// segel reports activity (any input) and whether idle is inhibited, which it
// derives from the inhibitors whose window shows (src/hal/presence.zig).
// The actions mirror that code step for step; the invariants say what a
// client may rely on, independently of how the timers are kept:
//
//   inputIdleExact   an input-idle notification (get_input_idle_notification)
//                    is idle exactly when no input came for its timeout,
//                    whatever the inhibitors
//   idleExact        an idle notification is idle exactly when idle is not
//                    inhibited and neither input nor the end of inhibition
//                    came within its timeout
//   inhibitedRight   segel's inhibited flag is true exactly when an inhibitor's
//                    window shows on the active workspace
//   timersSane       an armed timer is never overdue, and a timer is armed
//                    exactly when its notification is waiting to idle
//
// Time is discrete (ticks). test/idle_mbt.clj replays `quint run --mbt`
// traces of this module against a headless segel and its real clients.
module idle {
  type Note = { timeout: int, obeys: bool, idle: bool, armedAt: int }

  pure val NOTES = Set(0, 1, 2)
  pure val WINS = Set(1, 2)
  pure val WS = Set(1, 2)
  pure val DISARMED = -1

  var now: int
  var notes: int -> Note
  var inhibitors: Set[int]     // windows that hold an inhibitor
  var winWs: int -> int        // window -> workspace
  var activeWs: int
  var inhibited: bool          // what segel told wlroots
  var lastInput: int
  var lastUninhibit: int       // when inhibited last went false (0 at start)

  def wantInhibited(inh: Set[int], ws: int -> int, active: int): bool =
    inh.exists(w => ws.get(w) == active)

  // wlroots' notification_reset_timer.
  def resetTimer(n: Note, inh: bool, t: int): Note =
    if (inh and n.obeys) { ...n, idle: false, armedAt: DISARMED }
    else { ...n, armedAt: t }

  action init = all {
    now' = 0,
    // 0: an idle notification (swayidle), 1: an input-idle one (a chat app's
    // away status), 2: a slower idle notification.
    notes' = Map(
      0 -> { timeout: 3, obeys: true, idle: false, armedAt: 0 },
      1 -> { timeout: 3, obeys: false, idle: false, armedAt: 0 },
      2 -> { timeout: 5, obeys: true, idle: false, armedAt: 0 }),
    inhibitors' = Set(),
    winWs' = Map(1 -> 1, 2 -> 2),
    activeWs' = 1,
    inhibited' = false,
    lastInput' = 0,
    lastUninhibit' = 0,
  }

  // Apply a change to inhibitors, workspaces or windows: segel recomputes
  // inhibited and, when it flips, wlroots resets every obeying timer.
  action settle(inh: Set[int], ws: int -> int, active: int): bool = {
    val want = wantInhibited(inh, ws, active)
    all {
      inhibitors' = inh,
      winWs' = ws,
      activeWs' = active,
      inhibited' = want,
      notes' = if (want == inhibited) notes
               else notes.keys().mapBy(k => if (notes.get(k).obeys) resetTimer(notes.get(k), want, now) else notes.get(k)),
      lastUninhibit' = if (inhibited and not(want)) now else lastUninhibit,
      now' = now,
      lastInput' = lastInput,
    }
  }

  // One tick passes; timers due now fire (notification_handle_timer).
  action tick = {
    val t = now + 1
    all {
      now' = t,
      notes' = notes.keys().mapBy(k => {
        val n = notes.get(k)
        if (n.armedAt != DISARMED and n.armedAt + n.timeout <= t) { ...n, idle: true, armedAt: DISARMED } else n
      }),
      inhibitors' = inhibitors, winWs' = winWs, activeWs' = activeWs, inhibited' = inhibited,
      lastInput' = lastInput, lastUninhibit' = lastUninhibit,
    }
  }

  // Input (wlr_idle_notifier_v1_notify_activity).
  action input = all {
    notes' = notes.keys().mapBy(k => {
      val n = notes.get(k)
      if (inhibited and n.obeys) n else resetTimer({ ...n, idle: false }, inhibited, now)
    }),
    lastInput' = now,
    now' = now, inhibitors' = inhibitors, winWs' = winWs, activeWs' = activeWs,
    inhibited' = inhibited, lastUninhibit' = lastUninhibit,
  }

  action inhibit(w: int): bool = settle(inhibitors.union(Set(w)), winWs, activeWs)
  action uninhibit(w: int): bool = settle(inhibitors.exclude(Set(w)), winWs, activeWs)
  action switchWs(k: int): bool = settle(inhibitors, winWs, k)
  action moveWin(w: int, k: int): bool = settle(inhibitors, winWs.set(w, k), activeWs)

  action step = any {
    tick,
    tick,
    tick,
    input,
    nondet w = WINS.oneOf()
    nondet k = WS.oneOf()
    // Only steps that change something, so random traces reach inhibition.
    any {
      all { not(inhibitors.contains(w)), inhibit(w) },
      all { inhibitors.contains(w), uninhibit(w) },
      all { k != activeWs, switchWs(k) },
      all { winWs.get(w) != k, moveWin(w, k) },
    },
  }

  def max2(a: int, b: int): int = if (a > b) a else b

  val inputIdleExact = NOTES.forall(k => {
    val n = notes.get(k)
    not(n.obeys) implies (n.idle == (now - lastInput >= n.timeout))
  })

  val idleExact = NOTES.forall(k => {
    val n = notes.get(k)
    n.obeys implies (n.idle == (not(inhibited) and now - max2(lastInput, lastUninhibit) >= n.timeout))
  })

  val inhibitedRight = inhibited == wantInhibited(inhibitors, winWs, activeWs)

  val timersSane = NOTES.forall(k => {
    val n = notes.get(k)
    and {
      n.armedAt != DISARMED implies now < n.armedAt + n.timeout,
      (n.armedAt != DISARMED) == (not(n.idle) and not(inhibited and n.obeys)),
    }
  })

  val allInvariants = and { inputIdleExact, idleExact, inhibitedRight, timersSane }

  // A run: a video inhibits idle, then its workspace hides it.
  run hiddenVideoStopsInhibitingTest =
    init.then(inhibit(1)).expect(inhibited)
      .then(tick).then(tick).then(tick).expect(not(notes.get(0).idle) and notes.get(1).idle)
      .then(switchWs(2)).expect(not(inhibited))
      .then(tick).then(tick).then(tick).expect(notes.get(0).idle)
}
