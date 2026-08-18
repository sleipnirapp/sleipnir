# AGENTS.md

This file defines the engineering guardrails for Sleipnir.

These rules apply unless explicitly overridden by the user.

## Core principle

Sleipnir must remain small, explicit and predictable.

Prefer the simplest implementation that satisfies the current requirement.

Do not build infrastructure for hypothetical future features.

## Public API

Public APIs must be easy to discover and understand without reading framework internals.

Prefer:

* ordinary Odin procedures;
* structs with explicit fields;
* explicit ownership;
* explicit errors;
* small APIs.

Avoid:

* fluent builders;
* hidden global state;
* implicit registration;
* annotations;
* macros;
* runtime reflection;
* unnecessary code generation.

Breaking pre-release APIs is acceptable when it produces a clearly better foundation.

## Architecture boundaries

Keep strict separation between:

* runtime;
* platform integration;
* protocol;
* asset handling;
* frontend SDK;
* CLI;
* capabilities;
* examples.

Examples must use only public APIs.

Example-specific behavior must never enter the runtime.

Platform-specific types and behavior must not leak into the public runtime API.

Avoid cyclic package dependencies.

## Ownership and lifecycle

Resource ownership must always be explicit.

Every native resource must have a deterministic release path.

The application lifecycle must remain predictable:

```text
create
configure
run
shutdown
destroy
```

Do not rely on process termination for cleanup.

Document allocator and thread ownership where they are not obvious from the code.

## Threading

WebView, native window, native menu and system-tray operations must execute on the platform UI thread.

Code callable from background threads must either be thread-safe or explicitly documented as UI-thread-only.

Background work runs on its own worker thread and may only touch thread-safe runtime APIs. A worker must never perform a UI, WebView, window, menu or tray operation directly; worker-to-UI communication goes through the thread-safe event channel, never a direct native call from a worker.

Do not hold a lock while invoking a frontend callback or delivering an event. Snapshot what you need under the lock and perform the delivery outside it.

Shared runtime state that outlives startup — task records, the window, menu and tray registries, and the temporary authorization store — must be guarded by its own mutex. The command, capability, event and task registries are immutable after startup and are not locked. Application-owned state belongs to the application; the runtime never locks it.

Do not introduce a general-purpose scheduler or a hidden async runtime unless required by a concrete feature.

Do not hide thread transitions.

## RPC protocol

The RPC protocol is a stable contract between Odin and the frontend SDK.

Protocol changes must be:

* explicit;
* versioned;
* deterministic;
* tested on both sides.

Every invocation must have a unique request ID.

Malformed input, unknown commands and command failures must produce structured errors and must never crash the native application.

Only explicitly registered commands may be invoked.

Do not expose arbitrary native procedures, shell execution or unrestricted system access through the bridge.

## Frontend SDK

The frontend SDK must remain framework-agnostic.

It must not depend on React, Vue, Svelte or frontend state-management libraries.

Pending requests, timers and event listeners must always be cleaned up.

Do not add frontend abstractions that belong in application code.

## Assets

Production applications must not require Node.js, Vite or an external HTTP server at runtime.

Embedded asset output must be deterministic.

Never hardcode Vite-generated hashed filenames.

Asset routing must reject path traversal.

SPA fallback must not hide missing static assets.

Generated files must not be edited manually. Modify the generator instead.

## CLI

The CLI should orchestrate understandable build steps, not replace them with hidden magic.

Keep commands small and focused.

Do not introduce a large CLI framework without a concrete need.

The CLI must report the commands it runs and fail clearly when a step fails.

## Capabilities

Built-in operating-system features should begin as normal Odin packages.

Do not introduce a plugin system until multiple real capabilities demonstrate a concrete need for one.

Capabilities must expose the smallest cross-platform API that can be implemented consistently.

Do not expose unrestricted filesystem or shell access by default.

Every capability registers through the one shared capability descriptor. Do not add a parallel per-capability metadata structure or a capability-specific generator.

Every capability declares its availability, computed at runtime and distinct from permission. An enabled grant never implies availability. An unavailable or unsupported capability must fail explicitly with a structured error; it must never silently succeed or fake success.

Capability events use the shared typed event system. A native callback must never invoke arbitrary Odin or TypeScript, and a native handle must never cross the bridge.

Long-lived capability resources are owned by the application and released deterministically during shutdown.

Opening an external URL validates its scheme and hands the URL to the operating-system opener as data. Never construct a shell command to open it.

A path delivered by drag-and-drop is granted only temporary, revocable authorization, exactly as a dialog-selected path is.

Filesystem watchers respect the same scope containment as read and write access.

## Dependencies

Every dependency adds maintenance and portability cost.

Before adding one, verify that the requirement cannot reasonably be satisfied by:

* the Odin standard library;
* existing project code;
* a small native implementation;
* a small C library with a stable API.

Do not replace understandable local code with a large dependency for convenience alone.

## Errors

Never silently ignore failures.

Prefer structured errors over logging-only failures.

Development builds should expose enough context to diagnose problems.

Do not leak internal implementation details or stack traces into production bridge responses.

## Testing

Every protocol, asset, configuration or command-registry change must include focused tests.

Every bug fix should include a regression test when practical.

Prefer deterministic unit tests over fragile GUI automation.

A platform must not be described as supported unless it has been compiled and runtime-tested.

Use these platform states:

```text
tested
compiles but not runtime-tested
planned
```

## Repository consistency

Follow existing naming, package structure and conventions.

Do not introduce a second pattern when an existing one already solves the same problem.

Do not perform unrelated refactors while implementing a focused change.

Remove dead POC code once its replacement is working and tested.

## Comments and documentation

Comments should explain intent, constraints or non-obvious platform behavior.

Do not restate obvious code.

Update documentation when public behavior, configuration or build commands change.

Do not duplicate the same source of truth across multiple files.

## Decision rule

When several solutions are valid, choose the one that is:

1. smaller;
2. more explicit;
3. more idiomatic to Odin;
4. easier to test;
5. easier to debug;
6. easier for humans and coding agents to navigate.
