# Testing Portal

Tests define coverage. Do not duplicate their inventory here.

## Verifying work

1. Run the [default loop](../CONTRIBUTING.md#default-loop) while working:
   CTest, Bun and Python tests, lint and type checks, then the view and input
   graphical scripts. Run the [full set](../CONTRIBUTING.md#full-set) once
   before merging. For native view, keyboard or launcher changes, also run
   the relevant standalone checks below.
2. Graphical checks open real windows, take keyboard focus and can crash.
   Run them in a logged-in desktop session and leave it alone meanwhile, or
   [in a VM](#graphical-checks-in-a-vm).
3. Report commands, results and skipped checks, and which tier ran. Report
   graphical checks you could not run as not run.

For this Homebrew Emacs build, set its native compiler library path before
running checks from a shell. CLI launches do not inherit the app's environment:

```sh
export LIBRARY_PATH="$(/usr/libexec/PlistBuddy -c Print:LSEnvironment:LIBRARY_PATH /Applications/Emacs.app/Contents/Info.plist)"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
```

`SDKROOT` also lets a Homebrew GCC built against Command Line Tools use the
selected Xcode's SDK when the guest has no separate Command Line Tools install.
For an SSH-only test account, set these in its `~/.zshenv` so non-interactive
builds inherit them. Verify actual native compilation, not only
`native-comp-available-p`, before saving a prepared VM.

On Linux, where Portal has views, terminals, pages and hosted apps, the
checks are those [Contributing](../CONTRIBUTING.md#building-on-linux) lists,
with [two graphical ones](#linux-graphical-checks) of their own.

## Writing tests

- Test at the narrowest useful boundary. Use the real core with a fake platform
  for shared rules. Use native integration tests for behavior controlled by
  AppKit, WebKit or Emacs's command loop.
- Test what the app host serves in Bun, beside it in `host/*.test.ts`: routes,
  headers, Markdown previews, local images, the offline editor bundle and its
  dependency releases. They call `respond` with a `Request`, without a
  listener or Emacs.
  `test/portal-server-tests.el` tests only the Emacs seam: how Emacs starts the
  host, reads its handshake, restarts it and cleans up after it.
- Graphical tests prove the seam between Emacs and what it embeds: that keys,
  pages, files and questions cross it. Keep one such proof per feature.
  Matrices of rules live in the C core's tests, command behavior in batch
  Lisp, and the host's bundle and dependency releases in its Bun tests. Leave
  Ghostty's parser, WebKit's rendering, Excalidraw's importers and stylesheet
  colors to their own projects; give a drawing its content as a file.
- Launcher tests may drive Vertico, Orderless and Marginalia. The panel must
  fit what Emacs draws for the completion stacks people use, which only a
  graphical Emacs shows; the tests check the panel, not those packages.
- Assert observable results, not incidental caches, hook names or call counts.
  Platform contracts include resource ownership and ordering.
- Drive input and focus tests through the event loop. Direct handler calls do
  not prove keyboard access.
- Mark web fixture fields that tests type into `spellcheck=false`. Otherwise
  macOS may show its correction panel, whose nested event loop holds Emacs's
  main thread until a key arrives, so the next injected key never comes.
- After giving a web view the keyboard, wait until its page has focus before
  typing. WebKit tells the page asynchronously; an earlier key reaches the page
  but not its field.
- A page is hidden to WebKit while other apps' windows cover its frame, even
  with the keyboard in it, and WebKit refuses it fullscreen then. Wait for
  `document.visibilityState` to be `visible` before relying on it. Where
  WebKit refuses fullscreen outright, as on GitHub's macOS runners, the
  fullscreen tests skip; run them in the VM.
- Isolate fixtures. Clean up buffers, processes, files and registrations, even
  after failure. Leave user configuration and existing sessions untouched.
- CTest runs suites in parallel. Keep each one to its own temporary files and
  dynamically chosen ports; mark a suite that cannot share the machine
  `RUN_SERIAL`.
- Serve and connect by address, never by looking a name up. On macOS a
  lookup, even of 127.0.0.1's name, can ask for the Local Network
  permission: on GitHub's runners nobody answers its prompt, every lookup
  after it waits 35 s, and it stays on screen over the graphical checks.
  Python's `http.server.HTTPServer` looks up its own address as it binds.
- Keep default checks headless and credential-free. Register them in the
  [CMake suite](../CMakeLists.txt) or [core suite](../native/Core/CMakeLists.txt).
  Keep special setup beside the test. Use
  [native failure helpers](../test/native-checks.swift) to avoid assertion
  failures that trigger macOS crash dialogs.

## Test tiers

ERT tags place each test in a tier. Tag a test `:gui` when it needs graphical
Emacs. Tag it `:expensive` when it is a long soak or a matrix of variants
whose plain case another test covers: the full set runs it, the default loop
does not. Every runner narrows its selector through
[portal-test-tiers.el](../test/portal-test-tiers.el): `:expensive` tests run
only when `PORTAL_TEST_EXPENSIVE` is set and not empty, and batch Emacs never
selects `:gui` tests. `test/vm.sh` passes the variable on to the VM. Register
a new batch suite with `${ert_batch}` in CMake, and start a graphical one
through `portal-gui-ert-start`, so that it honours the tiers too.

The Checks workflow sets `PORTAL_TEST_EXPENSIVE` only on the full set's
runs, those started by hand (unless `-f full=false`) and those on a
`release/` branch; a push to
`main` runs the default tier, and leaves out `test/package-gui.sh`
([Contributing](../CONTRIBUTING.md#checks) lists both). So a feature's one
graphical proof must stay in the default tier, and an `:expensive` test is
one whose loss on `main` costs nothing a release would not catch.

## Evidence and safety

Fake-backend tests cannot prove native window behavior. Injected AppKit or Carbon
events cannot prove physical-key delivery, Accessibility, Spaces or fullscreen
behavior. Verify those manually.

An Emacs without an Accessibility grant cannot post a chord, and nothing can
grant one from a shell. The Accessibility alert can be checked in the VM: TCC
attributes an Emacs started from the runner's shell to sshd, a
platform binary it never prompts for, so start Emacs with `open -n -W -a` in
the runner's command, reset with `tccutil reset Accessibility org.gnu.Emacs`,
and read the alert's lifetime from `log show` (`universalAccessAuthWarn`
launches and WindowServer's `AppVisible` assertion on it).

Run GUI checks in disposable graphical Emacs or standalone processes; they
take focus and can crash. Keep launcher subroutine trampolines enabled.
Report skips and manual checks separately from passes. Record the native acceptance
environment; old results are not current evidence. Support claims follow the
[platform acceptance checks](platforms.md#acceptance-checks).

## Graphical checks in a VM

Graphical checks take the desktop's focus. To run them in a logged-in macOS
VM instead, set up passwordless SSH to it and name its SSH alias once per clone:

```sh
git config portal.testVm portal-vm
```

Every worktree of the clone shares the setting. The graphical scripts then
rerun themselves in the VM through `test/vm.sh`, so `sh test/views-gui.sh`
builds and runs there, and [`sh test/gui-all.sh`](#every-graphical-suite) runs
every suite there after one build. `git config --unset portal.testVm` runs them
locally again. For other commands, such as standalone checks, call the runner from the
checkout under test:

```sh
bash test/vm.sh
bash test/vm.sh sh test/launcher-daily-use.sh
```

Each run copies tracked and untracked non-ignored files, including uncommitted
changes, into a new `~/portal-test-runs/run.XXXXXXXX/repo` directory. Deleted
files, Git metadata and ignored build outputs stay out. Once it has the VM's
desktop, the run moves them to `~/portal-test-runs/work`, replacing the
previous run's tree, builds there, then runs the command there.
Pass `sh -c 'command…'` for compound commands.

When the previous run's build is complete, its `build/portal-build.eld`
records the [source identity](install.md#what-portal-checks) of the new files,
and the files the build reads beyond those, its license notices' sources and
the C core's tests, are unchanged too, the run keeps that build, with the host's packages, and says it is skipping
`./build.sh`. Changes to Lisp, tests and documentation need no rebuild. The
identity covers neither the guest's Emacs nor Xcode: after changing either,
delete `~/portal-test-runs/work` so that the next run builds afresh.

Commands inherit the installed Emacs app's native compiler library path, which
direct SSH launches miss. Trampolines stay enabled. `PORTAL_TEST_VM` names the
VM for one run, ahead of the setting; graphical scripts run there even in a
clone without it.
`PORTAL_TEST_TIMEOUT` sets a positive integer limit in seconds per build/test stage
(default: 1,200). Timing starts after acquiring the desktop lock.
Requires Bash, macOS's built-in `lockf`, SSH and rsync. No Python or extra npm
packages.

Runs have separate files but share the desktop and VM resources. One guest-wide
file lock queues builds and GUI commands. The guest build prepares the GUI test
artifacts; it does not replace host verification.
Always use the runner for GUI work; manual tests bypass its lock.
Keep commands in the foreground. The runner terminates their process group on
completion or timeout. SSH disconnects can leave runs active until timeout.
Reconnect to inspect saved logs.

Remote output goes to `build.log` and `test.log` in the run directory. Commands
can save more `*.log` files in `PORTAL_TEST_LOGS`, the run directory, or in its
subdirectories. Logs and `exit-status` files, at the top and one directory
down, copy back to `.cache/vm/<run>/`. Command failure status reaches the
caller.
The next run replaces the work tree, so a failed run also keeps an APFS clone
of it in its `repo/` for diagnosis; it takes space once the work tree
changes, and [retention](#retention-of-runs) bounds how many there are.
Keep at least 5 GiB free per fresh guest build. Leave host disk space for VM
image growth.

Guest preparation (the runner works with any macOS VM reachable over SSH):

- Use a virtual display and shared/NAT networking. With Tart, run
  `tart run --no-graphics portal-test`: this hides the host viewer, while the
  guest still has a graphical desktop. Keep that process running during tests.
- Enable Remote Login. Install the host's SSH public key, verify the guest host
  key, and configure an SSH alias. Keep private keys on the host.
  Use the same account for SSH and the guest desktop.
- Install Xcode with Swift 6.2 or newer. Select its developer directory and
  complete first-launch setup. Install Homebrew, then CMake, Ninja and Bun.
  Keep Homebrew tools under `/opt/homebrew/bin`.
- Match the host's graphical Emacs and its compiler libraries. Check the
  revision and native compilation against [launcher prerequisites](launcher.md).
  Do not use a terminal-only formula. Homebrew updates/upgrades can change the
  build; recheck the host/guest match before upgrading.
- Keep the guest desktop logged in and unlocked. Disable sleep, display sleep,
  screen saver and automatic logout. Keep display size and scale stable.
  The runner also holds a `caffeinate` assertion.
- Verify GUI tests with the VM viewer closed. SSH access alone does not prove
  AppKit, WebKit or Ghostty works.

Default: launcher daily-use acceptance check, not the full GUI suite.
Pass other graphical Emacs or standalone AppKit checks as needed.

### Retention of runs

Each run, once it has the desktop and before the free-space check, prunes
the finished runs in `~/portal-test-runs` with `test/vm-retention.sh`:

- Among failed runs, the five newest by completion keep their `repo/`; older
  ones lose it and keep their logs and `exit-status`. Every failure counts,
  one whose `repo/` is gone and one that failed before its build too, so
  five failed checks in a row leave no built tree.
- A run goes entirely, snapshot and all, more than 30 days after it
  completed.
- A run's completion is when its top-level `exit-status` was written. A run
  without one holding a single status from 0 to 255 is incomplete: still
  syncing, waiting or running, or cut off. Retention keeps and lists it,
  however old.
- A pinned run stays whole until unpinned, and takes none of the five
  places.

The limits are fixed in the script. Pruning touches only `run.*`
directories directly in `~/portal-test-runs`, never `work`, the lock or the
current run, and follows no symbolic link. The run prints one summary line
and lists each removal in its `retention.log`, which copies back with the
other logs. A cleanup error is a warning there and the run goes on; only the
free-space check stops a run. A checkout from before the script does not
prune.

To look, prune or pin from the host, with the VM the runner would use
(`PORTAL_TEST_VM`, then `portal.testVm`):

```sh
bash test/vm-retention.sh preview
bash test/vm-retention.sh prune
bash test/vm-retention.sh pin run.XXXXXXXX
bash test/vm-retention.sh unpin run.XXXXXXXX
```

The command pipes the script to the guest's `/bin/bash`; nothing is
installed there. `preview` lists what `prune` would remove and changes
nothing. `prune`, `pin` and `unpin` take the desktop lock, so they wait,
saying so, while a test run holds it, and exit non-zero on a cleanup error.
`RUN` is the name the runner prints. Snapshots are APFS clones that share
blocks, so their apparent sizes do not add up to the space a prune frees in
the guest, still less to what the host gets back.

### Managing the Tart guest

For a rebuild, use the [versioned VM recipe](test-vm.md) in `scripts/tart/`.
It stages the matching toolchain, creates a new guest, provisions its settings
and checks native compilation. Keep images and staged binaries outside Git.

On an Apple Silicon Mac, install Tart with `brew install openai/tools/tart`.
Create a fresh guest from Apple's installer, then configure it as above:

```sh
tart create portal-base --from-ipsw latest --disk-size 100
tart set portal-base --cpu 4 --memory 8192 --display 1920x1200px --no-display-refit
tart run portal-base
```

On macOS 26 or newer, `--disk-format asif` at creation uses Apple's sparse disk
format. Keep the guest on a macOS version supported by the host. On a macOS 27
host and guest, Tart's `--provisioning-opts` can create the account, enable
automatic login and enable SSH on first boot; see `tart run --help`.

After preparation, shut down macOS cleanly inside the guest. Preserve
`portal-base` and create a working copy:

```sh
tart clone portal-base portal-test
tart run --no-graphics --no-audio --no-clipboard portal-test
```

Keep one working VM between runs so the runner can reuse its build. Cloning a
fresh VM for every suite loses that cache. APFS clones initially share disk
blocks, with changed blocks consuming additional space.

Point the `portal-vm` SSH alias at the working VM. This example uses the guest
account `portal` and resolves Tart's current IP instead of hard-coding a DHCP
address; adjust the executable path if Homebrew is installed elsewhere:

```sshconfig
Host portal-vm
  HostName portal-tart
  User portal
  HostKeyAlias portal-tart
  ProxyCommand /bin/sh -c 'exec /usr/bin/nc "$(/opt/homebrew/bin/tart ip portal-test)" 22'
  BatchMode yes
  ConnectTimeout 10
  ServerAliveInterval 15
  ServerAliveCountMax 3
```

Install the host's public key in the guest and verify its SSH host key before
running tests. A stopped VM must be started before using the alias. Run
`sh test/views-gui.sh` and `sh test/input-gui.sh` with the viewer closed to
check native rendering and focus before relying on the environment. If macOS
interrupts a fresh guest with the [printer-discovery permission prompt](test-vm.md#resolve-the-first-print-permission-prompt), resolve it in the viewer and
repeat the affected suite with the viewer closed; a passing SSH check alone
does not establish a working GUI session.

Export the prepared, shut-down base to a backup destination:

```sh
tart export portal-base /path/to/backups/portal-base.tvm
tart import /path/to/backups/portal-base.tvm portal-restored
```

Boot the restored copy and check it before relying on the archive. Keep a copy
on another disk for protection against host disk loss. A local clone is useful
for resetting test state, but is not an independent backup. Shut down the guest
cleanly before cloning or exporting; do not copy a running disk image. Local
VMs live under `~/.tart/vms/` by default.

## Every graphical suite

To run every graphical suite in the [full set](../CONTRIBUTING.md#full-set),
each in a fresh Emacs:

```sh
PORTAL_TEST_EXPENSIVE=1 sh test/gui-all.sh
```

On Linux it runs [the two Linux checks](#linux-graphical-checks) instead, as
`linux`, `linux-follow`, `linux-follow-terminal` and `linux-follow-fed`, the
follow check with a terminal and with a Rex block's, and the real-server
tier, `rex-server`, each on its own desktop.
In the VM, the runner
builds once and the suites run one after another in the same run. A failing suite does not stop the others; the wrapper ends with each
suite's result and fails if any failed. The [real-server tier](#against-a-real-rex-server)
is "not run" where no Rex Server is installed, and fails nothing. Each suite logs to a directory of its
own in `PORTAL_TEST_LOGS`, or `build/gui-all` outside the runner: `views`,
`input`, `launcher`, `terminal-shell-startup`, `rex-server` and `package`, each with the
suite's output in `test.log`, its `exit-status` and its diagnostics, such as
`gui-progress.log`. In the VM they copy back below `.cache/vm/<run>/`. The
wrapper raises `PORTAL_TEST_TIMEOUT` to 3,600 seconds, as one stage runs every
suite and `test/package-gui.sh`'s own build. Calling the runner directly keeps
its default, so set the limit too:

```sh
PORTAL_TEST_TIMEOUT=3600 bash test/vm.sh sh test/gui-all.sh
```

## Rendering smoke test

The one short check of a built runtime: does a terminal draw in its pane
and take input, for a given build, in the graphical session it runs in?

```sh
sh test/render-smoke.sh                       # the checkout's build/
sh test/render-smoke.sh /path/to/runtime      # a build elsewhere
```

The directory is what `portal-build-directory` would name: `portal.bundle`,
`portal-host`, `licenses` and `portal-build.eld` on macOS, and `portal.so`,
`ghostty-linux`, `licenses` and `portal-build.eld` on Linux. The Lisp is the
checkout's, which must be the build's version. The directory need not be
the checkout's build: an archive unpacked elsewhere, or a copy, is what it
is for. In the VM the directory is a path in the guest.

[The test](../test/portal-render-smoke.el) opens one terminal alone in a
fresh Emacs. The terminal runs a program of the test's own through your
login shell, as every terminal starts. The program asks for a token, which
the test types, then sets the background orange and draws a red block at the
grid's top left and a blue one right of it and below. It draws the blue
block only when it finds Ghostty's resources and terminfo. The test captures
the window as the window server shows it and checks the pane to the device
pixel: orange at its four corners and not beside them, none of the pane's
green inside, red at its top left, and the marker upright. Then it splits
the pane under output and checks again. A blank, shifted, cropped, flipped
or mirrored pane fails one of these.

Only the adapter differs between places: how it captures, types and tells
that the window has the keyboard. On macOS everything runs in process: the
[injector](#input-graphical-checks) types, and
[window-capture.m](../test/window-capture.m) captures Emacs's own window with
ScreenCaptureKit. Capturing a process's own window needs no Screen Recording
permission: none was asked for in the VM or on GitHub's
`xcode-27` runner, where the Checks workflow runs it on the checkout's build,
then on [the runtime archive](releasing.md#the-runtime-archive) unpacked
elsewhere. The script compiles both with Xcode's Clang. On a Mac with no
compiler, as when checking a [downloaded runtime](install.md#downloaded-runtimes)
on a machine that has never built Portal, build them first on a Mac with the
same Emacs, with the two `xcrun clang` lines of the script, and name their
directory with `PORTAL_SMOKE_HELPERS`.

On Linux, Emacs built with pgtk on Wayland, the frame fills its output and
the compositor captures it and types into it, as a person's screenshot and
keys go. The adapter is the session's: Hyprland when
`HYPRLAND_INSTANCE_SIGNATURE` is set, otherwise GNOME or Plasma as
`XDG_CURRENT_DESKTOP` says; `--adapter hyprland`, `gnome` or `plasma`
chooses one. The test checks first that the place offers a way to capture
and to type, and is not run without one.

- **Hyprland**: `grim` captures the frame's window at its monitor's scale
  and `wtype` types; `hyprctl` says which window is active. To keep it off
  your screen and your keyboard, run it on [a desktop of its
  own](#linux-graphical-checks), a second Hyprland with a headless output
  at scale 2, which you start by naming it:

  ```sh
  sh test/linux-desktop.sh sh test/render-smoke.sh [RUNTIME-DIRECTORY]
  ```

  Run plainly, it runs on your desktop: its window goes fullscreen on the
  monitor it opens on for about 4 seconds, and the token is typed into it.
- **GNOME**: Mutter's own D-Bus services, which Emacs calls itself:
  `org.gnome.Mutter.ScreenCast` records the frame's monitor, of which
  GStreamer's `pipewiresrc` (`gst-launch-1.0`, with PipeWire's GStreamer
  plugin) reads one frame, and `org.gnome.Mutter.RemoteDesktop` types. No
  permission is asked; GNOME Shell shows its screen-sharing icon while it
  captures. GNOME Shell does not give a window a script started the
  keyboard, so when the window has not had it for 3 seconds the test asks
  for a click on it in the echo area and waits `PORTAL_SMOKE_CLICK_WAIT`
  seconds (30). Run it from a terminal in the GNOME session, and click the
  window when asked:

  ```sh
  sh test/render-smoke.sh [RUNTIME-DIRECTORY]
  ```

- **Plasma**: Spectacle captures the active window, the frame's, through
  KWin's `org.kde.KWin.ScreenShot2`, which answers only the programs KWin's
  desktop files authorise, Spectacle among them. The test types through
  KWin's EIS with [a libei client](../test/linux-ei-type.c), which the
  script builds into the record's directory with `cc` and the development
  files of `libei-1.0` and `dbus-1`; without them it says so and is not
  run. The client sends key codes, which KWin reads with your layout's
  keymap, so a layout that does not put the letters where US English does
  types another token, and the token check fails. Run it from a terminal in
  the Plasma Wayland session, as on GNOME, with no click.

Each Linux adapter has run on a downloaded runtime, three times passing and
once failing for each `--fault`. Hyprland's on an Apple M1 Pro under Asahi
Linux, in a Hyprland of its own (Hyprland 0.56.2, scale 2, Mesa's Asahi
driver). GNOME's and Plasma's in logged-in sessions, GNOME Shell 50.1 and
Plasma 6.6.7 with KWin 6.6.7, of an Ubuntu 26.04.1 KVM guest on that
machine, at scale 1 and drawn by Mesa's llvmpipe, on no GPU. There the
frame's window had the keyboard without a click in every GNOME run, and
KWin asked no authorisation for its EIS. [Supported
platforms](platforms.md#the-downloaded-runtime) records the runs.

It exits 0 when every check passed and 1 when one failed. It also exits 1
when the test did not finish within `PORTAL_SMOKE_TIMEOUT` seconds
(default 60). It exits 77, not run, without a graphical session or without a
way to capture or type in it, when no check had failed before it stopped. A
not-run is never a pass. It never starts a
desktop or compositor of its own, nor another in place of the session's. The record, `render-smoke.log`, goes to `render-smoke/`
in `PORTAL_TEST_LOGS`, or in `build/`, and is printed at the end. It
records the machine, the system, the GPU, the build's record and its
module's SHA-256, each check with its time, and what failed with its pixels.
On Linux it also records the compositor and its version, each render node's
driver, Ghostty's engine as the module reports it, the OpenGL drivers Emacs
loaded and the GPU devices it holds open: a terminal drawn on the GPU
holds a render node open, one drawn by software need not.
The captures stay beside it as PPM, and PNG on the Mac, with Emacs's
output. A build
Portal refuses, such as one with a resource missing, fails with Portal's
message.

`--fault blank` hides the view after the token is typed, and `--fault shift`
moves it a pixel right and down, to check that the test finds both.
`--adapter NAME` chooses an adapter in place of the session's. It takes about
5 seconds from Emacs's start on the Mac and 4 on Hyprland. It takes the
keyboard for that time, so leave the desktop alone, or run it in the VM,
where `sh test/render-smoke.sh` goes when the clone names one, or on
Hyprland on a desktop of its own, as above. It is not in `gui-all.sh`: the suites cover more,
and this covers a runtime they do not.

## View graphical checks

For ordinary terminal and web views (WebKit loading, terminals, their
coexistence, Markdown previews and Excalidraw) in one fresh Emacs:

```sh
sh test/views-gui.sh
```

Pass an ERT selector regexp to run part of its tier. It fails on any skip.
The [platform matrix](platforms.md) uses the suite as the view acceptance check.

Its tests of [commands that end](terminals.md#when-a-command-ends) run real
shells, each a disposable zsh with a `ZDOTDIR` of its own, so none reads your
startup files. Ghostty loads its shell integration by itself only when the
terminal's command is a shell it knows, and these start through `env`, so the
shell's `.zshrc` loads it from `GHOSTTY_RESOURCES_DIR`, as Ghostty's manual
setup does; the shell without integration has a `.zshrc` that does not.

`PORTAL_TEST_WEBKIT_FEATURES` sets features of WebKit's private list on every
web view the graphical suites make, before it makes its page: keys with 0 or
1, as `Key=0,Other=1`. The test module sets them; Portal never does. It also
writes `webkit-features.txt` to `PORTAL_TEST_LOGS`, the features about the
GPU, accelerated drawing, IOSurface and compositing with what each was. The
Checks workflow's Mac job sets `UseGPUProcessForCanvasRenderingEnabled=0`, so
that canvases are drawn in the web process: on GitHub's runners, macOS 27.0.1
in a VM, WebKit's GPU process now and then hangs making a canvas's buffer, the
page waits 15 s for it and WebKit kills the process, and the Excalidraw tests
that show slides failed in more than half their rounds. There WebKit already
draws the page itself in the web process; on a Mac, and in the test VM, it
draws both in the GPU process, and the suites run with WebKit's defaults.

## Input graphical checks

Graphical ERT suites run through [gui-ert.sh](../test/gui-ert.sh). It compiles
and loads the test-only event injector, adds `build/elpa` to Emacs's load path,
and runs the suite in one fresh Emacs. The injector needs no Accessibility
permission. Reuse it for other GUI suites, as
[input-gui.sh](../test/input-gui.sh) does; keep dependency versions in CMake.

For keyboard input checks in a fresh Emacs process (the terminal
and coexistence tests run in the [view suite](#view-graphical-checks)):

```sh
sh test/input-gui.sh
```

It passes only with every selected test as expected and none skipped. Give
`input-gui.sh` an ERT selector regexp to run part of its tier.

### Diagnosing a stalled GUI run

`gui-ert.sh` prints each test's start, result and duration to standard error
as it happens, and appends a start and end record to `gui-progress.log` in
`PORTAL_TEST_LOGS`, or `build/` without it. In the VM, standard error goes to
`test.log`; watch a run with the path `bash test/vm.sh` prints:

```sh
ssh "$(git config portal.testVm)" tail -f '~/portal-test-runs/run.XXXXXXXX/test.log'
```

A stuck native call can stop every Lisp timer, including `with-timeout`, so a
shell watchdog bounds each test. When no test starts or ends for
`PORTAL_GUI_TEST_TIMEOUT` seconds (default: 60), it samples Emacs into
`emacs-sample.log`, kills Emacs and its subprocesses, reports which test did
not finish, and exits 124. Emacs gives each subprocess its own process group,
so the runner's cleanup alone would leave them holding the desktop lock. Both logs copy back with `test.log`. The runner's stage timeout still
bounds the whole command. To rerun only the stalled test, in the tier that
stalled:

```sh
PORTAL_TEST_EXPENSIVE=1 sh test/views-gui.sh '^portal-integration-focus-'
```

In the sample, read the main thread below the test's Lisp frames. A nested
AppKit event loop there, such as `NSCorrectionPanel _interceptEvents`, waits
for an event that the blocked test would have injected. Failed VM runs keep
their `repo/`; [pin the run](#retention-of-runs) to keep it past retention.

On 2026-10-11, all 39 selected cases passed in each of two fresh Emacs
processes, with none skipped. The guest ran macOS 27.0.1 (26A434) arm64, with
macOS's default text correction on, and the `emacs-plus-app` cask's Emacs 31.1,
build `31.1-349`. A deliberately stalled test, blocked in a synchronous
`call-process`, exited 124 after 66 seconds and named itself; the next suite
then ran. These cases inject AppKit events into Emacs; they do not prove
physical-key delivery.

The standalone focus check below also verifies live escape rebinding.
Physical-key delivery on the affected macOS version still needs a manual check.

## Linux graphical checks

```sh
sh test/linux-gui.sh
sh test/linux-follow.sh
sh test/linux-follow.sh terminal
sh test/linux-follow.sh fed
sh test/linux-follow.sh page
```

Both run after `./build.sh`, each on **a desktop of its own**:
[linux-desktop.sh](../test/linux-desktop.sh) starts a second Hyprland inside
your Wayland session, gives it one headless output, 2560 by 1600 device
pixels at scale 2 and 60 Hz, and runs the check there. Its windows are on no
screen of yours, and what it types and clicks goes to that Hyprland's own
seat, never to the window you are working in, so you can keep working. The
second Hyprland needs a window on your desktop to start; where your desktop
is Hyprland too, that window goes to a special workspace out of sight, and
it is closed within a moment either way. The scripts exit 77, "could not run
here", without Hyprland 0.56 or newer and a Wayland session to start it in.
It is the compositor the views were written against: no other has run them.

`linux-gui.sh` runs [the views' suite](../test/portal-linux-gui-tests.el),
[the terminals'](../test/portal-linux-terminal-tests.el),
[the fed terminals'](../test/portal-linux-fed-tests.el),
[the pages'](../test/portal-linux-web-tests.el) and
[the Rex suite of the fake server](../test/portal-rex-gui-tests.el) in one
fresh Emacs through `gui-ert.sh`; then
[the desktop scheme's suite](../test/portal-linux-scheme-tests.el), a
terminal with a pair of themes following the desktop's light or dark, in
another Emacs on a session bus of its own that `dbus-run-session` starts,
where that Emacs plays the XDG desktop portal, so your desktop is never
asked to change (without `dbus-run-session` it says it did not run); then
a page drawing in memory, in an Emacs with `PORTAL_TEST_WEB_MEMORY` set,
since only a process's first page decides how pages draw; then a web view
where WPE WebKit is not installed, in an Emacs that `bwrap` gives an
empty file in place of WPE WebKit's library, which must say what to
install while a terminal works; and then Emacs quitting with a view open,
a test pattern, a terminal printing as fast as it can and a page drawing
every frame, after which no process it started may run on. Pass an ERT
selector regexp to run part of it. It needs `grim`, which reads the
output's pixels, `wtype`, which types, and `wf-recorder` with `ffmpeg` and
Python 3 for a recording; it points and clicks with
`build/linux/portal-test-pointer`, which the build makes from
[linux-pointer.c](../test/linux-pointer.c). The views' content is the test
pattern of `native/Linux/pattern.c`: a red edge one device pixel wide around
a magenta fill, over a pane that is green underneath, so a view exactly over
its pane shows a red corner at each of the pane's and no green anywhere.
Keys, clicks and the pointer go through the compositor and GDK, as a
person's do, and the tests read what the pattern says it was given.

The terminals' tests run your own login shell in a terminal with the theme
Great Pumpkin, whose background is a flat orange: typed into, following its
pane, running on while hidden, drawing while Lisp is busy, where they print
how many frames a second Ghostty made, the presenter committed and the
compositor showed, and two terminals side by side with one closed while the
other prints 256 MB. That one is recorded, and
[linux-torn.py](../test/linux-torn.py) reads the recording: the output
keeps every cell red, then blue, so a frame with both is one drawn into
while it was shown. It also counts the DMABUFs Emacs has open, which must
be none once both terminals are closed. And one times a Rex server's
events reaching Lisp, [the fake](#rex-checks) stamping each as it sends
it, with a terminal idle and then printing as fast as it can: the
message socket's wake and the terminal's frames share GLib's context at
the default priority. It prints the median, the 90th percentile and the
longest of each.

The pages' tests load a page of the terminals' orange, a new shade within
a few levels of it at every animation frame, which writes what it saw to
its title as JSON: shown in its pane and through a split; its web process
and network process gone with its view; its web process killed, and Emacs
and the page living on; a video of its own directory playing under
WebKit's sandbox; half a second of busy Lisp and a collection leaving it
no gap of 50 ms between animation frames; a terminal under output beside
it, both at 60 frames a second; text and a dead key in its field, a chord
it uses kept and one it does not handed to Emacs, and a chord the page was
too busy to answer in time not answering a later one; the pointer's shape,
a click on a link, a double click, and three notches of the wheel as three
of WebKit's steps. Then the web primitives, with pages that a small HTTP
server in the test serves where a page needs a site: a hosted app's page
posting and receiving over the bridge while a frame of another site in it
cannot, a link to a file handed to Emacs, and another site, by a click or
by the page's script, opened in the browser instead; a see-through app's
opacity, read from the output's pixels over the green pane; finding,
forward, backward and around the page's ends, with and without case, past
the most a page counts, and the selection kept when finding ends; zoom and
the appearance; windows by a link to `target=_blank` and by
`window.open`, with their opener, one closing itself; a window asked for
while Emacs's thread waits on WebKit's, refused; downloads by a link's
`download` and by an attachment, under new names, and one cancelled with
its page, which leaves no file; printing, the camera and a message to a
page that is no hosted app, refused, saying so; and a Markdown preview and
a drawing, saved over the bridge, on the app host the build made. What a
page would open in the browser goes to the file `PORTAL_TEST_BROWSER`
names, which `linux-gui.sh` sets, and no browser opens. They need
`portal-web.so` and WPE WebKit, and skip without them.

A second page asks what a toolkit would draw, each answered through
`portal-web.el` with the minibuffer's readers standing in for the user,
and once typed into the minibuffer itself: an alert, a confirm, a prompt
and leaving the page; a `<select>`'s menu and the context menus of a link
and of the page; files to choose; the camera and microphone, from WebKit's
stand-ins for them, which `linux-gui.sh` asks for with
`PORTAL_TEST_WEB_MOCK_CAPTURE`; a question that waits while its page is
hidden. And what the page copies in the kill ring and on the clipboard as
`wl-paste` reads it, and what Emacs and `wl-copy` put there pasted by the
page; its own cursor image; a dead key as `Dead` and the character; and a
key's `code` and `key` on a German layout, which the test's Hyprland sets
and types with as a keyboard does, since `wtype` brings a keymap of its
own.

`linux-follow.sh` is the check that a view is never out of place.
[A fresh Emacs](../test/portal-linux-follow.el) changes a view's pane, one
command every 0.4 s: splits, a pane made larger, one pane again, its buffer
switched away and back, a second frame, and another program's window that
halves the first. `wf-recorder` records the output meanwhile, lossless at 60
frames a second, and [linux-recording.py](../test/linux-recording.py) reads
every frame, never more than one at a time: the view must be over all of
its pane and nothing else, to the pixel along one column and one row. It
prints each frame that is not, and exits 1 if there is one.
`PORTAL_FOLLOW_ROUNDS` repeats the steps (default 3),
`PORTAL_FOLLOW_STEPS` chooses them, the argument `fill` uses a pattern
of one pixel stretched over the pane, the argument `page` a page drawing
every frame, each a shade of the terminals' orange, and the argument
`terminal` a terminal
whose shell prints blank lines all the while, so that its renderer makes
frames as the pane changes, each its theme's flat orange. The argument `fed`
shows a Rex block of [the fake server](#rex-checks) instead, fed blank lines
all the while: its terminal holds the block's grid, from the pane's
top-left corner over the theme's background, so the pane is that orange
whatever grid it holds. The recording stays in
`PORTAL_TEST_LOGS`, or `build/linux-follow`. It needs `wf-recorder`,
`ffmpeg` and Python 3.

One kind of frame is counted apart, not as out of place: a window the
compositor has just resized shows its last frame at the new size, stretched
by the compositor and then cut or padded by GTK, until Emacs has drawn one
of that size. Emacs's own pixels are not where it drew them then, and no
view could be over its pane. The check tells such a frame by the fringes
beside the echo area and says how many there were: one or two for each
resize, on this compositor without its animations.

Run both after changing `native/Linux` or `portal-view.el`, the follow check
with `terminal` too after changing the presenter, with `page` after
changing it or a page, and with `fed` after changing a fed terminal or
where a view's frames go in its pane, and
say which machine and compositor ran them: a pass says what that compositor
does.

## App host checks

The `app-host` CTest suite runs `bun test` in `host/`, and `app-host-seam` runs
the Emacs side. Both need a build: the Bun tests read the generated editor
bundle and start the compiled `build/portal-host` (or `$PORTAL_BUILD/portal-host`).
On Linux, which builds no host, `app-host-seam` is not registered, the test of
the compiled host is skipped, and `app-host` runs where CMake found a Bun
(`BUN`, or `bun` on `PATH`), whose build then installs the host's packages and
generates the bundle; without one, CTest reports it skipped.
After `./build.sh`, run them directly:

```sh
(cd host && bun test)
```

## Rex checks

Tests of the [Rex client](rex.md) never connect to a real Rex server, and so
never to yours. They use [a fake one](../test/fake-rex-server.py): a Python
program that speaks Rex's control protocol on a Unix socket in a temporary
directory, answers a hello and the methods a connection calls, and does what
a test tells it on its standard input: its sessions and their blocks, canned
results and errors per method, events on demand, answers held back or never
sent, dropped connections, refused upgrades, fragments, pings and garbage.
It also shows a block as a real server does: it attaches, claims and sizes
it, gives tickets and serves a block's data stream, with a snapshot, the
program's output a test sends, split as the test asks, or a flood of it at
the pace the client reads, and Rex's own messages, and paints from a
screen the test sets, in parts when asked. It holds up as a real server
does: it keeps a stream that drops for a RESUME and a control client that
drops for its reconnect token, and on command drops only control
connections or one block's stream, forgets a stream as one that overflowed,
or comes back as a server that restarted with other sessions.
It changes nothing by itself: a test that sends `block_created` also says
what `session.list_blocks` returns from then on. It reports each command
done, and `portal-fake-rex-command` returns only then, so the next thing a
client asks meets the command. It frames WebSocket itself,
so it can break the framing too. Its docstring lists the commands and what
it reports; [portal-fake-rex.el](../test/portal-fake-rex.el) starts and
scripts it from any Emacs, batch or graphical, and any other harness can
run it as a subprocess. Extend it there as the client grows.

Four suites use it or the fake platform, on macOS and on Linux, the
graphical one too:

- `rex-core` runs the core's connection rules against the fake platform's
  sockets, with no server at all: its requests and answers, and every step
  of showing a block in a fed terminal, the stream's framing split
  anywhere, typing in order and the reports it drops; a backlog holding the
  stream unread, a resume, a refused one and a new stream; and a lost
  connection's tries, coming back as the same client and as a new one.
- `message-socket` runs the message socket of both backends,
  `native/Shared/message-socket.c`, with no Emacs and no backend, against a
  server the test plays on real Unix sockets
  ([portal-message-socket-tests.c](../test/portal-message-socket-tests.c)):
  messages both ways, fragments, pings, text that is not UTF-8, every way a
  server breaks the framing or refuses the upgrade, the bound on a binary
  socket's unread bytes holding a flood back, a close through a held
  socket, and the descriptors a socket leaves. It includes the file to
  reach its SHA-1, base64 and UTF-8, which it checks against published
  values. Build it with `-fsanitize=thread`, and with
  `-fsanitize=address,undefined`, after changing the socket, on macOS and
  on Linux: its threads share a lock, a pipe and a count, and the two
  systems' sockets differ, macOS's buffering 16 KiB between the ends where
  Linux's holds hundreds. Each is one command:

  ```sh
  cc -std=c11 -Wall -Wextra -Werror -fsanitize=thread -g \
      -I native/Core/include -I native/Shared \
      test/portal-message-socket-tests.c -o build/message-socket-tsan
  build/message-socket-tsan
  ```
- `fed-core` runs a fed terminal's rules, `native/Core/fed.c`, against the
  fake platform ([portal-fed-tests.c](../test/portal-fed-tests.c)): the
  test plays the platform's side, telling the core the pane, the cell, the
  grid taken and the backlog's crossings, and compares the fake's log of
  the primitives the core called and the timers it started, line by line,
  with what should have happened. The order with a grid between outputs, a
  grid taken late and grids in a row; the rectangle and the pane's grid at
  scales 1 and 2, with the Mac's padding and with Linux's; what a platform
  tells while it creates the view; a backlog crossing both marks, its
  crossings heard out of order. Build it with
  `-fsanitize=address,undefined` after changing the rules.
  `shared-macos` compiles the socket for macOS, on Apple silicon and Intel,
  with Zig.
- `rex` runs `portal-rex.el` on the built module against the fake server, in
  batch Emacs: message sockets need no window. Batch Emacs runs no main run
  loop, so the module's `rex ID` record never arrives there, and nor do its
  timers, so a lost connection stays lost; these tests take messages by
  waiting, as `portal-rex-call` does.
- `test/portal-rex-gui-tests.el`, part of `sh test/views-gui.sh` on macOS
  and of `sh test/linux-gui.sh` on Linux, proves the record: events,
  answers and a closed connection reaching an idle Emacs, blocks' buffers
  following a server meanwhile, and what a block's program says. Those
  tests come first in the file and wait for no block's screen; the rest
  show a block in a
  real Ghostty view: the first paint, the stream, a pane's new size, a
  hidden buffer kept current, keys typed in order with one write out at a
  time, and queries in the block's output that the view leaves unanswered.
  And who sizes the block: the claims Emacs sends as a pane is placed,
  selected, resized, given the view or typed in and as Emacs loses and
  regains the keyboard, while another client, which the fake plays, takes
  the block at a size of its own that the view then holds.
  And it holds up: a stream that drops resumes, a new stream paints afresh,
  a lost connection comes back by itself as the same client, a restarted
  server's buffers replace the old with one message, and a flood, shown or
  buried, leaves Emacs's timers on time.

The fake follows what a real server was seen to send, from a preview
protocol that moves every few days, so tests against it prove only that
Portal matches that reading. The real-server tier checks the reading.

A real server usually sends the events of a change before its answer to
the request that made it, and sometimes after. A client that renamed a
session 300 times on a throwaway server saw `session_label_changed` after
the answer to `session.set_label` 20, 93, 30, 12 and 16 times in five runs
of the Mac's pinned 0.1.0-preview.14, 3, 3 and 6 times on
0.1.0-preview.21, and 112 times on Linux's 0.0.1795116584. On the pinned
server the event's `seq` was above the answer's either way. The fake sends them first unless told
`{"events": "after"}`, which `PORTAL_TEST_REX_EVENTS=after` tells every
fake a runner starts; `test/vm.sh` passes it on to the VM. CTest runs the
`rex` suite both ways, the second as `rex-events-after`. A command that
returns once Emacs has followed a change takes neither order for granted:
it waits for the event, or asks the server.

### Against a real Rex server

```sh
sh test/rex-server-gui.sh
```

It runs [the real-server tests](../test/portal-rex-server-gui-tests.el) in one
fresh graphical Emacs. Each test starts a Rex server of its own through
[portal-real-rex.el](../test/portal-real-rex.el): `rex server run` on a socket
in a temporary directory, which is also the server's home and state, with no
configuration and nothing restored or saved. The `rex` commands a test runs,
as another client would, reach that server alone. Stopping it ends its
blocks, and the script fails if one outlives the run. Your own Rex server and
its sessions are never touched.

Rex is private beta software, so the tier runs only where a Rex Server is
installed: the `rex` program that `PORTAL_TEST_REX` names, or else the test
VM's `/Applications/Rex Server.app`, which [the VM recipe](test-vm.md#rex-server)
pins, or the one Rex's Mac app keeps, or on Linux the `rex` on `PATH`, which
is the server too. Elsewhere it says so, exits 77 and
counts as not run; report it so. It prints the Rex version it ran against.

On Linux it runs on [a desktop of its own](#linux-graphical-checks), every
test of it, and types with `wtype` through
[portal-linux-keys.el](../test/portal-linux-keys.el), which `gui-ert.sh`
loads there in place of the macOS injector's calls. A server's home there has
an empty `.zshrc` and no `ZDOTDIR`: without the first, a zsh built with its
new-user module, as Arch's is, opens each shell on a question, and with the
second a block's zsh would read your own startup files.

It belongs to the [full set](../CONTRIBUTING.md#full-set), not the default
loop. Run it too after changing what Portal sends a Rex server or reads from
one, and after [moving the Rex pin](test-vm.md#move-the-rex-pin). With
`portal.testVm` set it runs in the VM, against the pinned Rex.

[portal-rex-parity.el](../test/portal-rex-parity.el) holds checks that run
against both servers: the handshake, `server.version`, `session.list`,
`session.list_blocks` with the buffers made of it, an unknown method, the
calls the core makes to show a block, with the shapes of their answers,
a block's status records when its program has reported none, how
a block's size follows its owner as Emacs and a second client of the
test's own claim and size it, and an idle block ended by killing its
buffer, with the two replies that say it is idle, and a buffer finding its
block again by ID after Emacs reconnects. The `rex` suite runs them against the fake, the tier against
a real server. When only the tier's run fails, the real server has moved:
bring the fake, and Portal, into line with it. Add a check there when the fake
can answer it as cheaply as the real server.

A change whose correctness depends on what a real server does adds a test to
the tier, with `portal-real-rex-cli` for what another client does.

## Package installation checks

The `package` CTest suite installs a copy of the checkout through
[the installation guide](install.md)'s use-package examples in empty home
directories, with and without Consult and Embark. The copy is a Git repository
whose branch `stable`, which the examples name, is at the copied commit, and
the installation must be on that branch. It fails on any compilation
error or warning, even when package-vc reports success; a copy with a planted
compilation error proves that. It also upgrades an older copy with
`package-vc-upgrade` from an Emacs that has loaded it, to the commit a release
moved `stable` to and not past it, and installs a copy whose
build fails as it installs, which package-vc only warns about. The default
loop runs only the plain installation and loading from a clone; the variants are
`:expensive`.
`test_resolve_bun.py` covers Bun selection with stand-in executables and
archives. Neither builds native code nor downloads anything.
`test_release.py` makes releases of a stand-in repository with the
[release script](releasing.md#making-a-release), a bare repository standing in
for GitHub and a script for `gh`.

The `runtime` CTest suite installs downloaded runtimes, as
[the installation guide](install.md#downloaded-runtimes) describes, from
fixture releases. Each is packed by `scripts/runtime-archive.py` from the C
core's test module and a stand-in host, and served over HTTPS on 127.0.0.1 by
`test/runtime-assets.py` with a certificate authority made for the run. The
script also serves a self-signed certificate, one for another name and one
that only Emacs's Network Security Manager objects to, misbehaving
responses, and archives changed to escape the runtime. Nothing reaches the
network. It needs Python 3 and openssl, and skips the installs on a system
with no runtime to download. Its `:expensive` test installs the build
CTest runs in, packed as Checks packs it, and compares the result with the
script's own unpacking.

For first use in graphical Emacs (the offered build, then a terminal and a web
view in a fresh Emacs), run:

```sh
sh test/package-gui.sh
```

It installs and builds its own copy of Portal. In the VM the runner's build
comes first, so the script raises `PORTAL_TEST_TIMEOUT` to 2,400 seconds.
It belongs to the full set: the Checks workflow runs it only on a full run,
as its second build takes about two minutes.

## Launcher graphical checks

For the launcher's graphical suite in one fresh Emacs, with the daily-use
check of live views (the configured-completion check runs in
`test/launcher-daily-use.sh`, with the configuration it is given):

```sh
sh test/launcher-gui.sh
```

Pass an ERT selector regexp to run part of its tier. Tests that need a second
display skip. Set `PORTAL_LAUNCHER_SCREENSHOTS` to a directory to save the panel's
drawings there. The next VM run replaces the work tree, so save them in the run
directory, then copy them back from the printed run directory:

```sh
bash test/vm.sh sh -c 'mkdir -p "$PORTAL_TEST_LOGS/screenshots" &&
  PORTAL_LAUNCHER_SCREENSHOTS="$PORTAL_TEST_LOGS/screenshots" sh test/launcher-gui.sh'
```

## Combined graphical suite

Test coexistence in one fresh graphical Emacs. Load `portal.el`,
the injector, `test/portal-tests.el` and `test/portal-terminal-tests.el` before
`test/portal-integration-tests.el`. Add relevant `test/*-gui-tests.el` files.
Run `M-x ert` with selector `^portal-`. Batch Emacs cannot test native windows.

## Standalone AppKit checks

These checks isolate native integration from Emacs bindings and Ghostty.
No build target exists. After `./build.sh`, run these commands. To build and
run them in the VM, pass the same `sh -c` command to `bash test/vm.sh`:

```sh
sh -c '
set -eu
for core in channel views input terminals fed web shortcuts status rex json; do
  xcrun clang -std=c11 -Wall -Wextra -Werror -I native/Core/include \
    -c native/Core/$core.c -o build/$core.o
done
xcrun clang -std=c11 -Wall -Wextra -Werror -I native/Core/include \
  -c native/Shared/message-socket.c -o build/message-socket.o
xcrun swiftc -swift-version 6 -warnings-as-errors \
  -I native/Core/include -I native/Shared -import-objc-header test/native-core.h \
  native/Backend.swift native/CoreCalls.swift native/NativeHost.swift native/NativeInput.swift \
  native/Launcher.swift native/Hotkeys.swift native/KeyPost.swift native/StatusPanel.swift \
  native/Views.swift native/WebView.swift \
  test/native-checks.swift test/native-terminal-stub.swift test/native-views.swift \
  test/native-focus.swift build/channel.o build/views.o build/input.o build/terminals.o \
  build/fed.o build/web.o build/shortcuts.o build/status.o build/rex.o build/json.o build/message-socket.o \
  -framework AppKit -framework WebKit -framework Carbon -o build/check-focus
build/check-focus
'
```

Swap `test/native-launcher.swift`,
`test/native-shortcuts.swift` or `test/native-status.swift` for
`test/native-focus.swift`. Rename the output to match. These checks open real
windows or register real hot keys.

## C core checks

Run this standalone build for shared rules without the native backend, on
macOS or Linux. The pipe's writes raise no SIGPIPE on either, by a setting of
the descriptor on macOS and by masking the signal around each write on Linux
(`native/Core/channel.c`).

```sh
cmake -S native/Core -B build/core
cmake --build build/core
ctest --test-dir build/core --output-on-failure
```
