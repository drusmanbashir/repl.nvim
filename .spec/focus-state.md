# REPL Focus State Architecture

Design authority and implementation record for moving buffer-derived work out
of the `<M-h>` focus path. The ready Slime route is implemented in
`repl.focus`; workflow coverage lives in `oracle/adapters/slime/WORKFLOWS.md`.

## Decision

Use three state layers:

1. `vim.b[buf].ub_repl_context`: in-memory context for each loaded buffer.
2. `repl_paths.state_file()`: one atomic JSON projection of the active buffer
   plus its current REPL binding, for OS helpers.
3. `<state-file>.routes/<platform-window-id>.<kitty-child-id>.json`: one atomic
   last-source route per REPL target, used by unnumbered `<M-l>` before the pair
   registry fallback.

Do not create one disk file per buffer or persist every loaded buffer. `<M-h>`
needs only the active source. A buffer map grows stale and makes source
selection ambiguous after buffer deletion or Neovim restart.

Each route payload contains schema version, family, diagnostic timestamp,
publishing Neovim pid, and the source editor's control socket, platform-window
id, and Kitty child id. The target ids come only from the filename. Route age
is ignored.

Keep buffer-derived specification separate from live binding:

```text
buffer path/config -> REPL specification -> launch or bind -> live binding -> focus
```

`<M-h>` owns only the last arrow. It must never resolve an environment,
discover or launch a REPL, update registries, inspect terminal text, or change
IPython mode.

## State schema

The active JSON projection should have three namespaced sections:

```text
schema_version, generation, updated_at
source:
  nvim_pid, buffer_id, path, filetype, project_root
  kitty_listen_on, kitty_window_id, platform_window_id
repl_spec:
  family, backend, namespace
  env_name, env_prefix, executable
  title_base, socket, launcher, start_command, window_class
  fingerprint
binding:
  status                       # unbound | ready | stale
  listen_on, window_id, platform_window_id, title
  fingerprint, bound_at
```

`repl_spec.fingerprint` identifies the buffer-derived contract. At minimum it
includes `family`, `backend`, `namespace`, `env_name`, `socket`, and
`title_base`. A binding is focusable only when its fingerprint equals the
active specification fingerprint.

`generation` increments whenever the active projection changes. Writers use
temporary-file plus atomic rename. Readers reject malformed, old-version,
stale, namespace-mismatched, or fingerprint-mismatched state.

## Ownership and timing

| Rule | Owner |
| --- | --- |
| Register the vim-slime hooks once and dispatch through module methods. Use `M._setup` for provider readiness. | `repl.slime.setup` |
| Confirm the interpreter in the exact Kitty child returned by the launcher. | `repl.kitty_launch` |
| Keep one inventory of Kitty processes and buffer memberships. Seed at the first eligible filetype, refresh on focus and send failure, and discard obsolete replies. | `repl.instances` |
| Project the active association to the buffer and disk. Skip identical commits and reconfirm the disk owner on FocusGained. | `repl.focus_state.publish` |
| Order changed-bind intents for each endpoint under one lock. Check the editor's process identity before replacing a pair and its indexes together. | `bin/kitty-focus-slime-target` |
| Dispatch focus from the current association, with sidecar and Lab precedence. | `repl.focus.focus` |
| Claim the reverse route after Kitty acknowledges the exact child focus request. A failed focus invalidates the binding without discovery. | `repl.focus.focus_ready_target` |
| Use the cached binding for a warm send. Refresh after a transport failure and retry once only if connection refusal confirms that delivery never began. | `repl.slime.send` |
| Name a quiet Kitty peek by Kitty PID and child ID. Deliver replies and fallback probes only to the captured association. | `repl.paths.peek_socket`, `repl.peek` |
| Reap unreachable peek sockets under the listener's lock. An interpreter removes its own socket identity on exit. | `python/repl_peek_server.py` |
| Register providers and standalone focus, peek and trace mappings at setup. Action dispatch depends only on policy and routing. | `repl.init`, `repl.actions` |
| Dispatch the debugger's send operator through its Lua module method. | `repl.dap_sidecar_backend.send_operator` |
| Route source sends to the debugger console only when the live adapter matches the source language. | `repl.router.resolve` |
| Resolve a launch specification and build the child environment for launches and restarts. | `repl.specs` |

### Association contracts

| Contract | Rule | Owner |
| --- | --- | --- |
| `launcher_stdout` | Accept exactly one positive launcher child ID from complete stdout. | `repl.kitty_launch.start` |
| `listing_after_launch` | Invalidate older socket listings on launch or restart confirmation. | `repl.instances` |
| `peek_replacement` | Compare the kernel-reported socket peer PID with the captured interpreter before sending a quiet expression. Refresh on mismatch without pasting. | `repl.peek` |
| `launcher_deadline` | One deadline releases all waiters and reaps the unfinished launcher group. | `repl.kitty_launch.start`, `repl.instances.initialize` |
| `newer_bind` | Delayed association results can publish only for the buffer's current request. | `repl.instances` |
| `fresh_bind` | Refresh eligible sockets before building the explicit Bind picker. | `repl.instances.bind_existing` |
| `failed_restart` | After failure, retain membership when the exact interpreter is still live. | `repl.instances.restart` |

Run each row with `nvim --headless -u NONE -l tests/repl_association_audit.lua <row>`, with
`REPL_NVIM_ROOT` pointing to the revision under test and fresh private XDG directories.

### Current `<M-h>` work: destination

| Current operation | Classification | Future owner |
| --- | --- | --- |
| `print-window-title` | Buffer/environment-derived; unused on the successful focus route | Remove from focus; `repl_spec.title_base` or Initialize fallback |
| `dl-repl-python-buffer-gate` | Buffer family/backend policy | Active-context publisher; focus validates stored backend/family |
| Two `dl_repl_paths.py` calls | Runtime/namespace configuration | Publish paths in `repl_spec`; resolve the state-file location without starting Python per keypress |
| Main Python startup/imports | Implementation overhead, not focus semantics | Eliminate from common focus path |
| Kitty socket scan and `kitty @ ls` | Target discovery/validation | Bind; direct focus uses stored IDs |
| Environment/process/title matching | Buffer spec plus target validation | Spec producer plus Bind |
| Main-state and pair-registry writes | Publication/lifecycle bookkeeping | Buffer publisher and Bind |
| Per-target reverse-route claim | Last bind/send/successful jump ownership | Explicit claim after Bind/send validation or final successful Focus callback |
| First kitty child selection | Live focus | Must remain after `<M-h>` |
| OS-window activation | Live focus | Must remain after `<M-h>` |
| Second kitty child selection | Platform focus correction | Must remain after `<M-h>` unless platform evidence removes it |
| Prompt `get-text`, `Esc`, `A` | Mode mutation unrelated to window focus | Remove; prompt_toolkit owns prompt input mode |

### Buffer-derived: publish before `<M-h>`

Compute on `FileType` and project/environment, backend, cwd and namespace invalidation.
`BufEnter` uses the cached specification:

- buffer path, filetype, project root;
- REPL family and configured backend;
- namespace and platform;
- conda environment name/prefix;
- absolute Python/IPython executable;
- REPL title base and window class;
- kitty socket, launcher, and start command;
- source kitty IDs already available in Neovim's environment;
- specification fingerprint.

These values depend on buffer/configuration, not a keypress. Publish them from
one method even when no REPL is bound. This lets external helpers fail closed
for Iron, Neopyter, R.nvim, non-REPL buffers, and wrong namespaces without
starting Python to rediscover policy.

### Invalidation matrix

| Event | Recompute | Preserve |
| --- | --- | --- |
| `FileType`, `BufFilePost` or `DirChanged` | Source fields and full `repl_spec` | Membership only when the new fingerprint matches |
| `BufEnter` | Differential projection of cached specification | Same-fingerprint inheritance records membership without creating a pair or claiming a route |
| Environment-pairing config reload | Environment, executable, title, launcher/start command, fingerprint | Source identity |
| Backend toggle | Backend and fingerprint | Target identity only as dormant history; active binding becomes unbound unless compatible Slime is explicitly rebound |
| Namespace/session change | Namespace, socket, fingerprint, source identity | Nothing from the foreign namespace |
| Kitty source window/tab change or `FocusGained` | Source kitty IDs and active projection | Matching .spec/binding |
| Initialize/Bind/restart | Binding identity/status/timestamp | Active source and spec |
| Target exit or direct-focus failure | Binding status becomes stale outside the hot path | Spec, so explicit Bind can recover |
| Buffer deletion | Delete only in-memory `vim.b` context | Active disk projection is replaced by the next valid active buffer |

### Lifecycle-derived: publish at launch or bind

Compute only when a target is created, discovered, selected, restarted, or
invalidated:

- target kitty socket/window/platform IDs;
- actual window title and optional process identity;
- binding status and binding fingerprint;
- source-to-target registry entry;
- bind timestamp.

Launch and bind may perform process discovery, socket scans, title filtering,
environment validation, user selection, and registry writes. None belong in
the repeated focus path.

### Must happen after `<M-h>`

The ready-binding path is limited to:

1. Read `vim.b.ub_repl_context` in memory. The JSON projection exists for
   external compatibility consumers, not for Neovim's keypress path.
2. Validate schema, namespace, backend, `binding.status == ready`,
   and matching fingerprints.
3. Use the minimum measured kitty-child/OS-window focus sequence. Compare
   child-before-raise-plus-reassert, raise-then-child, and already-active
   variants instead of assuming both child-selection calls are required.
4. Avoid `kitty @` subprocess startup in the hot path; use in-process remote
   control where supported. Measure macOS activation separately from Linux.

After the final child-focus callback succeeds, schedule one tiny atomic route
claim using the already-validated buffer context. A direct focus failure marks
the binding stale outside the critical path, preserves the prior route owner,
and directs the user to explicit bind/launch. It must not silently scan sockets
or launch a second REPL from `<M-h>`.

## Lifecycle separation

### Initialize a new REPL

Owner: `repl.instances.initialize` (`<leader>in` for Python Slime).

A custom launcher must emit one positive Kitty child ID for a new window or an
exact existing-title match, followed by a newline. Use stderr for diagnostics.
The editor confirms that child’s interpreter and Kitty identity on the configured
socket before binding.

1. Read the active `repl_spec`.
2. Launch the specified kitty window/process.
3. Confirm the reported child ID and interpreter.
4. Pass the resulting identity to Bind.

### Bind an existing REPL

Owner: `repl.instances.bind_existing` (`<leader>it`, Kitty `:SlimeConfig` and traceback).

1. Read the active `repl_spec`.
2. Discover only matching socket/title/family/environment targets.
3. Select when multiple matches exist.
4. Validate and publish a `ready` binding with the same fingerprint.

Bind selects an existing interpreter. Ensure (`<leader>rp` and sends) reuses the bound instance, selects a compatible instance or initializes one.

### Focus an already-bound REPL

Owner: `<M-h>`.

Read and validate the ready binding, then focus it directly. Unbound, stale,
wrong-backend, and wrong-namespace states are fail-fast outcomes, not alternate
launch algorithms.

## Existing Neovim methods and intersections

| Current method | Current responsibility | Design role |
| --- | --- | --- |
| `repl.python_env.resolve_for_buffer` | Project and conda environment resolution | Buffer-context producer; compute once per invalidation |
| `repl.specs.resolve` | Title, socket, launcher, executable/start command | Produce `repl_spec` from one environment resolution |
| `repl_backend.current` / `set_current` | Family backend policy and transitions | Producer plus invalidation trigger |
| `repl.focus_state.publish` | Projects the active spec and inventory member | Sole writer of active buffer and JSON projections |
| `repl.focus_state.claim_route` | Writes the target’s reverse ownership record | Used by binds, sends and the successful focus callback |
| `repl.instances.ensure` | Uses a matching association or creates one | Normal send and explicit Ensure |
| `repl.instances.initialize` | Creates a Kitty window | Explicit Initialize |
| `repl.instances.bind_existing` | Selects a compatible existing target | Explicit Bind |
| `kitty-focus-slime-target` | Relay desktop focus to the publishing editor and register exact pairs for numbered shortcuts | Desktop and Neovim share the same focus action |

State publication on `BufEnter` and `FocusGained` writes state/context only and
never create, overwrite, or remove a reverse route. The single explicit
`claim_route` API is used by changed binds, validated unchanged binds on the
send path, and `M-h` only after its final child-focus callback succeeds. A
failed focus preserves the prior owner. The centralized pager guard denies
both state publication and route claims. `VimLeavePre` removes routes naming
the exiting editor while leaving other targets and editors untouched. Cleanup
requires the route's publishing pid as well as its Kitty identity, so a nested
Neovim with inherited environment cannot delete its parent's route.

## LSP/import comparison

The pass found no persistent LSP/import buffer-state publisher to merge:

- `lspconfig.on_attach` installs buffer-local mappings and capabilities.
- `pymple.lua` supplies plugin configuration and root markers.
- `python/import_cleanup.lua` reads the current buffer on demand and caches a
  donor import map by path plus modification time.

Share the method pattern, not the REPL file:

- namespaced buffer-local tables;
- one producer per domain;
- explicit invalidation events;
- cached derived values keyed by stable inputs;
- persistence only when an external process needs the value.

Putting import maps, LSP capabilities, or diagnostics in the focus JSON would
couple unrelated invalidation rates, enlarge every focus read, and create stale
cross-domain state. A future generic `buffer_context` utility may provide
namespaced in-memory storage and atomic projection helpers, but the external
projection remains REPL-focus-specific.

## Locked invariants

1. Common `<M-h>` starts no policy/path/discovery interpreter, external kitty
   CLI, or socket scan; use stored IDs and in-process remote control.
2. `<M-h>` never creates, binds, starts, or restarts a REPL.
3. Buffer/environment/title/executable resolution occurs before `<M-h>`.
4. A target is focusable only when binding and active-spec fingerprints match.
5. Iron, R.nvim, Neopyter, non-REPL buffers, and namespace mismatches cannot
   reuse a stale Slime binding.
6. Linux and macOS share the schema and lifecycle; OS activation and its
   measured latency remain platform-specific.
7. No terminal transcript read or `Esc`/`A` mode mutation occurs during focus.
8. Workflow changes satisfy the Oracle contract in
   `oracle/adapters/slime/WORKFLOWS.md`.

## Measured focus sequence

Sinclair's accepted F01 Oracle run used one child selection after exact X11
window activation and measured 63.40–70.34 ms from mapping dispatch to
confirmed X input focus across targeted and full-suite runs (120 ms ceiling).
The earlier child-before-raise plus reassert
sequence is therefore unnecessary on Linux. macOS retains child select,
application activation, and child reassert because application activation can
change kitty's active OS window; its F02 latency remains a separate Mac-host
gate and must not be inferred from the Linux number.
