# Migrating 0.3.0-alpha → 0.4.0-alpha

Related: [application-state.md](application-state.md) (the lifecycle state machine),
[threading-and-lifecycle.md](threading-and-lifecycle.md), [application-contract.md](application-contract.md)
(the declared windows / lifetime / startup keys), [capabilities.md](capabilities.md) (the new
window / application / menu / tray permissions).

0.4.0-alpha separates the lifetime of the *application* from the lifetime of any individual
*window* (window registry, native menus, system tray, startup modes, multi-window frontend runtime).
This note is the compatibility contract for applications written against 0.3.0-alpha.

## Summary: a single-window app needs no changes

**An existing 0.3.0-alpha application that creates one default window runs unchanged — no source
edit, no rebuild flags, no new config.** The `Notes` example ships exactly as it was and is the
regression proof (`runtime/compat_test.odin :: notes_shaped_app_keeps_0_3_behaviour`).

This holds because every 0.4.0 field on `App_Config` is additive and its **zero value is the
0.3.0-alpha behaviour**:

| `App_Config` field | Zero value | Meaning |
| --- | --- | --- |
| `lifetime` | `Exit_On_Last_Window_Close` | closing the last window exits the app (0.3.0 behaviour) |
| `startup`  | `Visible` | the initial window is created and shown |
| `tray`     | `nil` (`Maybe`) | no system tray |

A `create({ title, width, height, resizable, dev_url, entry_path })` call that sets none of the new
fields therefore keeps its old behaviour for free. The pre-0.4 fields
(`title/width/height/resizable/debug/dev_url/entry_path/identifier/state`) are unchanged, and the
public procedures a 0.3.0 app calls — `create`, `run`, `destroy`, `command`, `command_error`, `emit`,
`register_event`, `register_task`, `state` — keep their signatures.

## How the old main window maps into the new model

The runtime registers the implicit main window as an ordinary registry entry so old apps never touch
the window API (`runtime/window_registry.odin :: main_window_config`):

```text
id:                        "main"      (stable, recommended by the contract)
startup:                   visible
lifetime participation:    yes         (its close can exit the app)
close behavior:            destroy
title / size / route:      from App_Config (title, width, height, resizable, entry_path)
```

Under the default `Exit_On_Last_Window_Close` policy this reproduces the 0.3.0 rule exactly: the
window is shown at startup, and closing it tears the application down through the deterministic
shutdown sequence.

## Frontend SDK

The 0.3.0 frontend surface is unchanged. `@sleipnir/runtime` still exports `invoke`, `listen`,
`once`, `runtimeInfo`, `isSleipnir`, `SleipnirError`, `tasks`, and the `dialog` / `clipboard` / `fs`
capability namespaces with the same shapes. Existing frontend code compiles as-is.

The `window`, `application`, `menu`, and `tray` namespaces are **new** in 0.4.0 (they did not exist
in 0.3.0), so no 0.3.0 frontend used them — there is nothing to migrate. They are opt-in and gated by
the new permissions below.

## What is new and opt-in (no action required)

Adopt these only when you want the resident / multi-window behaviour; leaving them unset keeps 0.3.0
semantics:

- **`lifetime: Explicit_Exit`** — keep the application alive after the last window closes (a resident,
  tray-driven app). Requires an explicit exit path (a tray/menu action, or `application.exit` from the
  frontend).
- **`startup: Hidden | Minimized | Windowless`** — start without a visible window.
  `Windowless` **must** pair with `Explicit_Exit` (a windowless app under `Exit_On_Last_Window_Close`
  has already "lost its last window" and would exit immediately); `create()` rejects that one
  combination with `.Invalid_Lifetime_Config`.
- **Additional windows** (`window.create/show/hide/focus/close/destroy` from the frontend) — gated by
  the `window.read` / `window.manage` / `window.create` permissions.
- **Native menus and a system tray** — declared statically or driven from the frontend, gated by
  `menu.manage` and `tray.read` / `tray.manage`. All new capabilities are **deny-by-default**.

## Behaviour changes to be aware of

For a standard single-window app there are **no breaking runtime changes**. Two observable
differences are tooling / contract surface, not application behaviour:

- **Deterministic application contract** now declares the implicit main window under `windows` (id
  `main`), plus `defaultWindow` and — once you opt into them — `application.lifetime` / `startup` and
  `tray`. `schemaVersion` stays `1`: every change is additive, so a 0.3.0 consumer that ignores
  unknown keys still reads the contract. (See [application-contract.md](application-contract.md).)
- **`sleipnir inspect`** now reports the Lifecycle / Windows / Tray / Menus sections. Scripts that
  parsed the old counts-oriented output should re-read the current layout.

Per the release principle "do not preserve weak behavior if it compromises lifecycle correctness":
application cleanup runs through the explicit shutdown sequence, never on process termination. A
0.3.0 app that already released its own resources after `run()` returns (as the examples do) is
unaffected.
