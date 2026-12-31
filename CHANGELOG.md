# Changelog

All notable changes to Bonito.jl are documented here. The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project follows [semantic versioning](https://semver.org/).

## [Unreleased]

### Fixed

- An SVG element with a `class` can be sent as an update, and an observable can drive any of its attributes. Both threw in the browser, since the properties of an SVG element are read-only.

## [5.4.0]

### Added

- An app can be exported as a static site that runs Julia in the browser as WebAssembly, without a Julia server (#442). `export_static` goes through the session, so [Whisk](https://github.com/SimonDanisch/Whisk.jl) supplies the exporter (`WasmConnection`, `WasmAssetServer`, `WasmHost`). Julia runs in a `WebWorker()` by default, which uses Bonito's frontend protocol and works with JavaScript integrations such as WGLMakie and Monaco, or on the `MainThread()`, where it updates the DOM itself in batches. `record_states` exercises the widgets during the export so their code is compiled into the module.
- `Callback(f; js)` as the value of an event attribute (`onclick = Callback(value -> run!(table))`) calls a Julia function, directly where Julia runs in the page and through the connection otherwise. `Notify`, `SetText` and `StopPropagation` describe common event reactions without JavaScript.
- A Bonito app of another Julia process is mounted through the session proxy (`RemoteAppRef`, `listen_proxy`, `serve_proxy`, `register_app!`, `release_remote_app!`). Closing the subsession it is rendered in releases the remote session and its assets.
- A typed array the browser sends (`obs.notify(new Uint8Array(...))`) arrives as a Julia vector of its element type.

### Changed

- Requires Observables 0.5.7. Session listeners are scoped with its `ObservableLifetime` (#441).
- An open-ended byte range (`bytes=0-`, what a `<video>` asks for) is answered with at most 8 MB instead of the whole file. The browser asks for the next piece itself.
- The bookkeeping of a `KeyedList` (locking, diffing, queueing of updates) is compiled once and precompiled, not for every item type and key function. The first render of a page with one list takes 0.2 s in a fresh process, 0.47 s before (#448).
- Compile time no longer counts toward the slow-message warning, which now also reports it (#439).

### Fixed

- `on(session, session.on_close)` listeners of a replaced sub-session run when it closes. They were removed before `on_close` fired, so a WGLMakie figure in a replaced sub-session kept polling (#441).
- A late or duplicate `KeyedList` insert for a row that was removed or re-added in the meantime is discarded instead of leaving a stale row (#439).
- A value sent from the browser is converted to the observable's element type before it is stored and its listeners run. `Observable{Any}` keeps the decoded value (#249).
- `FileInput` is rendered through its session, so file selections reach Julia and `multiple = false` is respected (#300).
- An offline export records the widget's starting value as well, so an exported plot redraws when the reader returns to the default (#407).

## [5.3.1]

### Changed

- `DOM.div(...)` and every other `DOM`/`SVG` element, `DOM.m` and `DOM.m_unesc` build their node through one method that is compiled and inferred once, and `on(f, session, obs)` and `map!(f, session, ...)` are no longer compiled for each callback. Each call site with its own mix of children, attributes or callback used to be compiled and inferred again: in a large app thousands of copies. BonitoAgents' precompile goes from 54 to 43 s and from 4.6 to 4.0 GB of memory, Bonito's own from 18.0 to 16.8 s. The nodes are the same. `DOM.m` is now Bonito's own function with Hyperscript's signatures.

## [5.3.0]

### Added

- `Bonito.Sessions.on_free(session_id, f)` (JS): runs `f` once when the session is freed, for what a session's code built that Bonito does not track (an editor, a WebGL context). JS `Observable.off(callback)` removes a listener `on` added.
- `Bonito.on_refused(handler)` (JS): called when the server turns a payload request away (a redirect to a login page, 401, 403). The payload is fetched again once the promise `handler` returns resolves, so an app can wait for its login to come back.
- `Server(...; handler = HTTPServer.delegate)` accepts existing Bonito handler wrappers, such as `ProtectedRoute`, around all routes, assets and WebSocket upgrades.
- A message from a page that the server takes half a second or more to handle is logged with its type, the page and, for an observable update, where its listeners are defined. A page's messages are handled one after another, so such a message holds up everything after it, the page's pings included.

### Fixed

- A message that can't be packed, such as an array of `N0f8`, now fails when it is sent. It used to count as a lost connection, so it stayed queued for the life of the page and the browser never received it, with nothing logged above debug level. A failed observable update is now logged as an error and shown by the connection indicator.
- Proxied apps reuse the host's Bonito runtime, so a relative asset URL or hostname alias cannot load a second runtime and leave the host unready.
- The precompile serving workload waits for session readiness instead of assuming initialization finishes within 200 ms.
- Pin the browser queue dependency so rebuilding bundles does not pick up incompatible upstream releases.
- Dual-websocket sessions wait for both sockets before becoming ready and replay queued updates when either socket reconnects.
- Server shutdown and precompile cleanup explicitly close and join the session cleanup timer, instead of leaving a sleeping task pending at process exit (#430).
- Server-side DOM updates preserve a disconnected page's reconnect grace period instead of treating it as a page that never connected. A failed websocket write also leaves the session eligible for soft-close cleanup. Stale read loops cannot close a replacement connection.
- Mobile pages replace stalled websocket handshakes and keep retrying while visible after the initial retry window ends; network-online and page-resume events trigger recovery too.
- A browser that stops reading its websocket (a frozen phone tab) no longer stalls every websocket upgrade on the server: `isopen` no longer waits on the lock a blocked send holds, which the session cleanup did while holding the route table.
- A reconnect no longer waits for a send wedged on the dead connection it replaces: after 2 seconds that connection is ended and the message queued for replay. The replaced connection is closed.
- A page whose session the server no longer has stops retrying instead of flapping between "connected" and "connecting": the server closes with 4404 and the page gets the new status `"expired"`.
- A page shown again after the browser froze it (`visibilitychange`, `pageshow`) replaces a socket that stays silent and restarts a retry loop that ran out.
- A websocket closed without a close frame (1006) is no longer logged as an error.
- A sub-session replaced before the browser finished loading it (an Observable updated several times in quick succession) no longer loses its assets while the browser still fetches them: its init payload returned a 404, surfacing as an unhandled promise rejection. A closed sub's asset server now stays open until the browser reports that sub loaded.
- A failed load of a sub-session that is already closed no longer marks the page as failed, so `isready` no longer throws for it.
- Deferred subsessions retain current Observable values after the last visible owner closes. Initialization reuses existing browser Observables.
- Observable updaters survive the first subsession that registered them and are removed when their last owner closes.
- Abandoned asset loads expire through a root-owned timer, including in proxied sessions. Root shutdown releases their assets immediately.
- Boolean `aria-*` and `data-*` attribute values serialize as strings and update correctly.
- Content that is out of the document when its session starts (a virtual-list row, a detached pane) keeps its `onclick` handlers and onload code: node lookups also find the nodes Bonito created that are not in the document.
- `update_session_dom!` whose target is out of the document still waits until the target is back, so content generated by an older Bonito (an eval worker's project) keeps finding its nodes. If Julia closes that session while it waits, the update is dropped instead of starting a session the page already freed.
- Leaving a page no longer reports the payload fetches it aborts as session errors.
- A dropped websocket no longer logs a console error; its close code is logged instead.
- A payload request the server turned away no longer hands the login page it was redirected to to the decoder ("Extra N byte(s) found at buffer[1]"). It fails with "turned away by the server", or waits for `on_refused`.
- Generated CSS classes are named by the rule they carry, so two sessions on one page (a proxied worker app, several apps in a notebook) no longer give one class name two different rules.
- `CSS` keeps its declarations in the order given, and so does `merge` (the second rule's declarations come last). A `Dict` wrote them in hash order, so a rule like `"border" => ..., "border-top-color" => ...` could come out with the shorthand last, and a spinner built that way showed a still grey ring. Nested rules keep their order too. A `CSS` built from a plain `Dict` is taken in sorted order.

## [5.2.0]

### Added

- `HierarchicalMenu` widget with `HierarchicalMenuItem` and `HierarchicalSubMenu` for nested, collapsible menus. The clicked leaf's value is pushed to `menu.selected_value`. Themed via the `--bonito-widget-*` CSS variables (dark-mode aware) and styleable through the `style` keyword.

## [5.0.0]

The biggest release since the package was renamed from JSServe. Most of the work went into networking, session handling, asset serving and serialization, making communication with the browser substantially faster and more stable. See the [release blog post](https://bonito.sh/dev/v5-release.html) for the full write-up and benchmarks.

### Breaking

- **Requires Julia 1.11** (was 1.10).
- **Now depends on HTTP.jl 2.4** (was 1.x). Any environment or downstream package that pins HTTP to 1.x must upgrade. Code touching HTTP/WebSocket internals through Bonito may need adjusting.
- **Session model rework.** `Session` was split into a `RootSession` (one per real connection) and lightweight per-render sub-sessions, and `SubConnection` was removed. Code that constructed `Session`/`SubConnection` directly, or dispatched on `Session{SubConnection}`, no longer compiles. Use the documented `App`/`Page` API; test for the connection root with the new `isroot(session)`.
- **`isready(session)` no longer force-closes the session on a recorded init/render error.** It still throws that error by default (`throw=true`) to surface the real cause, but now leaves the WebSocket open so the error reaches the browser through the reconnect indicator. The new `throw=false` keyword returns a pure connection-state check without consuming or raising a recorded error. Callers that want the old behavior must `close(session)` explicitly.

### Added

- New `Bonito.DocumenterBonito()` Documenter format: a VitePress-style, fully Bonito-rendered docs site (landing page, sidebar, search, version switcher and an experimental blog with RSS) with no extra static-site generator or Node build.
- `LoadingPage` is now exported.
- `KeyedList` for efficient keyed list rendering.
- Terminal/markdown rendering helpers: `RichText`, `TerminalOutput`, `ANSI_CSS`, `ansi_to_html`, `has_ansi_codes`, `append_html!`, `bonito_parser`, `commonmark_to_dom` (ANSI escapes + CommonMark in terminal output).
- Remote apps: drive an app running in one Julia process from another.
- Dark-mode-aware built-in widgets via `--bonito-widget-*` CSS variables with a `prefers-color-scheme` default mapping.
- HTTP asset server gained range requests for media, `Cache-Control` headers, automatic registration of interpolated ES6 modules, and precompile-time tracking of its source/bundle dependencies.

### Changed

- Object and asset lifetimes are managed with reference counting instead of finalizers (no more finalizers running inside locks).
- App rendering has a single error boundary: render and init errors are caught and surfaced through the reconnect indicator's `error[]` observable and a minimal error page, instead of taking down the session.
- Reactive wrappers no longer break `flex`/`grid` layout when an Observable sits in the middle of a layout.
- Testing and display run on [ElectronCall](https://github.com/IanButterworth/ElectronCall.jl) (the old Electron backend still works).
- Faster serialization via a reusable per-session pack buffer (`SessionIO`) and upstream MsgPack.jl improvements.

### Fixed

- Numerous connect/close and reconnect races, reconnect deadlocks and stale-error reconnects, and thread-safety issues across the session lifecycle.
- `port = 0` (ephemeral port) now works; `proxy_url` fixes.
- msgpack packing scratch buffers (`SessionIO`) are now pooled per session *tree* on the `RootSession` instead of allocated per `Session`. One buffer is checked out per in-flight message and returned afterwards, so idle memory is bounded by concurrency (≈1 buffer) rather than by sub-session count, and the re-entrant pack path no longer allocates a throwaway buffer. A buffer that a one-off large message (e.g. a WGLMakie scene) grew past 1 MiB is dropped back to a small buffer on return, so a long-lived session no longer pins tens of MB of idle packing scratch.
- Fixed an unbounded asset leak on the page root: `push_dependencies!` copied every sub-session's imports into `root.imports` and never released them, so the root pinned each closed sub's `Asset` (and its bundle bytes) for the whole page lifetime. A sub's asset tags live in its own swappable fragment (not the page `<head>`), so they are removed when the sub closes; the root no longer retains them. Asset *serving* remains refcounted by the asset server, which keeps a shared asset available while any holder is open and frees it once the last one closes.
- `Asset` now compares and hashes by value (file path + load mode) instead of object identity, so import de-duplication is consistent with the path-keyed asset server.

[5.0.0]: https://github.com/SimonDanisch/Bonito.jl/releases/tag/v5.0.0
