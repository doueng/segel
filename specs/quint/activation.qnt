// xdg-activation-v1 focus rules in segel (T399).
//
// A window asks to be activated with a token another window (or itself)
// made. wlroots 0.20 (types/wlr_xdg_activation_v1.c) checks the token when
// it is made: a token with an input serial whose surface has neither the
// keyboard nor the pointer is invalid and activates nothing. Tokens are
// single use. segel notes whether the token's surface had the keyboard
// (compositor.zig onNewToken) and, on a request, focuses the window only if
// the token has a serial and came from the keyboard's window
// (presence.activation); any other valid token marks the window urgent,
// unless it is already focused (segel.main :window-urgent).
//
// The invariants say what the person can rely on:
//
//   noSteal          the keyboard only moves where the person sent it, or to
//                    a window activated with a token the keyboard's window
//                    made from the person's input
//   urgentUnfocused  the focused window is never marked urgent
//   singleUse        a token activates at most once
//
// test/activation_mbt.clj replays `quint run --mbt` traces of this module
// against a headless segel and three real clients.
module activation {
  type Token = { by: int, serial: bool, valid: bool, fromFocused: bool }
  type Cause = { person: bool, token: int }

  pure val WINS = Set(1, 2, 3)
  pure val MAX_TOKENS = 6

  var kb: int                  // window with the keyboard
  var ptr: int                 // window under the pointer
  var tokens: int -> Token
  var used: Set[int]
  var urgent: Set[int]
  var cause: Cause             // why the keyboard last moved (ghost)
  var uses: int -> int         // activations each token granted (ghost)

  action init = all {
    kb' = 1, ptr' = 1,
    tokens' = Map(), used' = Set(), urgent' = Set(),
    cause' = { person: true, token: -1 }, uses' = Map(),
  }

  // The person focuses W (a click, Alt+n, the chooser).
  action focus(w: int): bool = all {
    kb' = w, urgent' = urgent.exclude(Set(w)), cause' = { person: true, token: -1 },
    ptr' = ptr, tokens' = tokens, used' = used, uses' = uses,
  }

  // The pointer moves over W; focus doesn't follow it.
  action hover(w: int): bool = all {
    ptr' = w,
    kb' = kb, tokens' = tokens, used' = used, urgent' = urgent, cause' = cause, uses' = uses,
  }

  // W makes a token, with its last input serial or without one.
  action token(w: int, serial: bool): bool = {
    val t = tokens.keys().size()
    all {
      t < MAX_TOKENS,
      tokens' = tokens.put(t, {
        by: w, serial: serial,
        valid: not(serial) or w == kb or w == ptr,
        fromFocused: w == kb,
      }),
      kb' = kb, ptr' = ptr, used' = used, urgent' = urgent, cause' = cause, uses' = uses,
    }
  }

  // Window W asks to be activated with token T.
  action activate(t: int, w: int): bool = {
    val tok = tokens.get(t)
    val live = tok.valid and not(used.contains(t))
    val focuses = live and tok.serial and tok.fromFocused
    all {
      tokens.keys().contains(t),
      used' = if (live) used.union(Set(t)) else used,
      kb' = if (focuses) w else kb,
      urgent' = if (focuses) urgent.exclude(Set(w))
                else if (live and w != kb) urgent.union(Set(w))
                else urgent,
      cause' = if (focuses) { person: false, token: t } else cause,
      uses' = if (live) uses.put(t, if (uses.keys().contains(t)) uses.get(t) + 1 else 1) else uses,
      ptr' = ptr, tokens' = tokens,
    }
  }

  action step = {
    nondet w = WINS.oneOf()
    nondet serial = Set(true, false).oneOf()
    any {
      all { w != kb, focus(w) },
      all { w != ptr, hover(w) },
      token(w, serial),
      token(w, serial),
      nondet t = tokens.keys().union(Set(0)).oneOf()
      all { tokens.keys().contains(t), activate(t, w) },
    }
  }

  val noSteal = cause.person or {
    val tok = tokens.get(cause.token)
    tok.serial and tok.fromFocused and used.contains(cause.token)
  }

  val urgentUnfocused = not(urgent.contains(kb))

  val singleUse = uses.keys().forall(t => uses.get(t) <= 1)

  val allInvariants = and { noSteal, urgentUnfocused, singleUse }

  // A link clicked in the focused window opens in another; a background
  // window's token (the pointer over it) only marks its target.
  run linkFocusesTest =
    init.then(token(1, true)).then(activate(0, 2)).expect(kb == 2 and urgent == Set())

  run hoveredTokenOnlyMarksTest =
    init.then(hover(3)).then(token(3, true)).then(activate(0, 2))
      .expect(kb == 1 and urgent == Set(2))

  run staleTokenDoesNothingTest =
    init.then(token(2, true)).then(activate(0, 3)).expect(kb == 1 and urgent == Set())

  run tokenIsSingleUseTest =
    init.then(token(1, true)).then(activate(0, 2)).then(focus(1)).then(activate(0, 3))
      .expect(kb == 1 and urgent == Set())
}
