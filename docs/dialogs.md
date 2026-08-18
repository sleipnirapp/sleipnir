# Native dialogs

The `dialog` namespace opens the operating system's own modal dialogs — the native alert and
question boxes, plus the file/directory pickers. 0.5.0 adds `dialog.message` (an informational
alert) and `dialog.confirm` (a yes/no question) alongside the file dialogs that shipped in 0.3.0.
This page is the usage reference for the two new methods; the file dialogs are listed for
completeness but documented in full elsewhere.

For how capabilities are registered, gated and made available in general, see
[native-capabilities.md](native-capabilities.md) and
[capability-availability.md](capability-availability.md).

## API

```ts
import { dialog } from "@sleipnir/runtime";

await dialog.message({ message: "Export finished.", level: "info" });

const { confirmed } = await dialog.confirm({
  message: "Discard unsaved changes?",
  confirmLabel: "Discard",
  cancelLabel: "Keep editing",
});
```

- **`dialog.message(request): Promise<void>`** — shows an informational alert and resolves once
  the user dismisses it.
  `request: { title?: string; message: string; level?: "info" | "warning" | "error"; windowId?: string }`
- **`dialog.confirm(request): Promise<{ confirmed: boolean }>`** — asks a yes/no question.
  `request: { title?: string; message: string; confirmLabel?: string; cancelLabel?: string; windowId?: string }`

Only `message` is required. `title`, `level`, the button labels and `windowId` are optional;
omitted labels fall back to the platform defaults (OK / Cancel).

The existing file dialogs share the namespace and are documented in
[native-capabilities.md](native-capabilities.md#dialog--clipboard-capabilities-s1):

- `dialog.openFile(request): Promise<Open_File_Result>` — permission `dialog.openFile`.
- `dialog.saveFile(request): Promise<Save_File_Result>` — permission `dialog.saveFile`.
- `dialog.openDirectory(request): Promise<Open_Directory_Result>` — permission `dialog.openDirectory`.

## Permission & configuration

Deny-by-default: each method is inert until its grant is present. Declare them in `sleipnir.json`
under `capabilities`:

```jsonc
"capabilities": {
  "dialog": { "message": true, "confirm": true }
}
```

| Method | Reserved command | Permission |
| --- | --- | --- |
| `dialog.message` | `sleipnir:dialog:message` | `dialog.message` |
| `dialog.confirm` | `sleipnir:dialog:confirm` | `dialog.confirm` |

The file dialogs use the separate `dialog.openFile`, `dialog.saveFile` and `dialog.openDirectory`
permissions. An unknown group or field in `capabilities` fails config loading — grants are explicit.

## Owning window

Both methods take an optional `windowId` naming the window the modal is parented to:

- empty or omitted → the dialog is parented to the application's **main window**;
- a live window id → that window;
- a missing or destroyed window id → `INVALID_DIALOG_OPTIONS`, raised **before** any native call.

## Cancellation & level parsing

- **Cancel is not an error.** `dialog.confirm` resolves with `{ confirmed: false }` when the user
  cancels or closes the dialog; only a genuine backend failure rejects. `{ confirmed: true }` is
  returned exclusively when the user chooses the confirm button.
- **Level defaults, never downgrades.** An empty or omitted `level` defaults to `info`. An
  unrecognised level string is rejected with `INVALID_DIALOG_OPTIONS` — it is never silently
  coerced to a valid level.

## Errors

| Code | When |
| --- | --- |
| `INVALID_DIALOG_OPTIONS` | Malformed options: a missing or destroyed owner window, or an unknown message `level`. Raised before any native call. |
| `DIALOG_FAILED` | The native dialog failed at the platform seam. |
| `CAPABILITY_DENIED` | The `dialog.message` / `dialog.confirm` permission is not granted. |

See [error-model.md](error-model.md) for the shared error envelope and the `code` discriminant.

## Linux backend & availability

The Linux backend is GTK's `GtkMessageDialog`, with **zero new dependencies**. `confirm` uses a
`MESSAGE_QUESTION` dialog whose buttons are added with `gtk_dialog_add_button` (default captions
OK / Cancel). No toolkit response id ever crosses the wire — the seam carries only a message level
and plain button captions, and the boolean result is derived on the native side.

The capability is `available` on the tested Linux target; macOS and Windows seams are planned, not
implemented. See [platform-support.md](platform-support.md) for the honest per-capability platform
matrix.
