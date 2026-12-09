# Parallel Workspaces & Git Worktrees (One Developer, One Mac)

Simbr supports working on **multiple git worktrees** or **multiple project
clones** concurrently from your Windows/WSL or Linux workstation while pairing
with your single dedicated Mac (**1:1** — one developer per Mac; see
[LEGAL.md](LEGAL.md)).

There are two patterns depending on how you organize branches:

1. **Git worktrees inside one repository** — automatic, zero extra config.
2. **Separate repository clones / distinct projects** — one `~/.simbr-<profile>`
   config per clone, auto-selected by `$PWD`.

---

## Pattern 1: Git worktrees inside one repository (recommended)

Place git worktrees under `<repo>/<worktrees_dir>/<name>` (default `.worktrees`,
configurable via `workspace.worktrees_dir` in `~/.simbr/config.toml` or
`<repo>/.simbr.toml`):

```bash
git worktree add .worktrees/feature-a -b feature-a
cd .worktrees/feature-a
simbr make build-ios
```

Simbr handles everything automatically:

- **Isolated sync session:** The main checkout (`mb-<name>`) ignores
  `/.worktrees`. The first command run inside `.worktrees/feature-a` creates
  `mb-<name>--feature-a` mirroring only that worktree to
  `<mac_workspace>/<name>/.worktrees/feature-a`, and pauses it when idle.
- **Nested worktrees:** A worktree created inside another worktree resolves to
  its own innermost checkout and sync session.
- **Worktree-scoped reverse-pull:** `simbr pull` and `[reverse_pull]` targets
  write Mac-generated codegen back into `.worktrees/feature-a`, never into the
  main checkout.
- **Build serialization:** Simbr's built-in per-Mac build lock queues concurrent
  builds cleanly across worktrees so two terminals don't OOM your Mac.
- **Disk cleanup:** `simbr reclaim-disk --mirror .worktrees/feature-a` clears
  one worktree's Mac build output atomically without affecting builds in other
  worktrees. When you delete a worktree locally, `simbr sync gc` terminates its
  Mutagen session and `simbr reclaim-disk` removes its stale Mac mirror.

---

## Pattern 2: Separate clones or multiple projects

When you keep separate clones (e.g. `~/projects/myapp` and `~/projects/myapp-2`)
or separate mobile repos on the same workstation, give each clone its own Simbr
profile home (`~/.simbr` and `~/.simbr-<profile>`).

### What is isolated vs. shared

| Dimension | Isolated per profile? | Notes |
|---|---|---|
| Local source tree | Yes | Each clone's own `workspace.local_root` on ext4. |
| Mac-local mirror dir | Yes | Distinct `workspace.name` → separate subdir under `mac_workspace`. |
| Mutagen session(s) | Yes | `mb-<name>` (and `mb-<name>--<wt>`). |
| Config home (`MB_HOME`) | Yes | `~/.simbr`, `~/.simbr-myapp2` (own `config.toml`, `ssh_config`, `known_hosts`, ControlPath). |
| SSH identity key | **Shared** | Reuse `~/.simbr/id_ed25519` (one authorized key on the Mac). |
| Mac `adb_port` | **Shared** | Keep `adb_port = 5037` identical across profiles (one shared `simbr-agentd` adb server). |
| Mac build lock | **Shared** | Keyed by `<host>:<ssh_port>` so concurrent builds across profiles still serialize safely. |
| Device claims | **Shared** | Stored in `~/.simbr/claims/` on the Mac so one profile never shuts down another profile's active simulator. |
| Baguette stream port | Optional | Set `MB_BAGUETTE_PORT=8422` if opening two simulator stream forwards simultaneously. |

### Setting up a second profile

1. Create `~/.simbr-myapp2/config.toml`:

   ```toml
   [mac.myapp2]
   host          = "studio.local"          # same Mac as default
   user          = "simbr"
   ssh_port      = 22
   identity      = "~/.simbr/id_ed25519"   # reuse default SSH key
   mac_workspace = "/Users/simbr/simbr-workspaces"
   adb_port      = 5037                    # shared Mac adb server

   [workspace]
   local_root    = "~/projects/myapp-2"
   name          = "myapp-2"
   ```

2. Generate its `ssh_config` and `Include` line:

   ```bash
   MB_HOME=~/.simbr-myapp2 MB_PROFILE=myapp2 simbr init
   ```

3. Start using it — **no wrapper scripts or `direnv` required:**

   Whenever `MB_PROFILE` is unset, Simbr scans `~/.simbr` and `~/.simbr-*` and
   automatically picks the profile whose `workspace.local_root` contains `$PWD`
   (longest prefix wins):

   ```bash
   cd ~/projects/myapp-2
   simbr status     # automatically uses profile 'myapp2'
   simbr doctor
   ```

   An explicit `MB_PROFILE=<name> MB_HOME=~/.simbr-<name>` in the environment
   always overrides CWD auto-selection.
