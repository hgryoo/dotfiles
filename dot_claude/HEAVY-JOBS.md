# Heavy jobs run through lslot

herdr runs every Claude session on this machine inside one cgroup. When system RAM passes ~85%, systemd-oomd kills whole cgroups, so one runaway heavy job takes every agent down with it. The agents also share 16 threads and one SATA disk, so a build next to a benchmark corrupts its numbers. Run each heavy job through `lslot`, which leases slots of this machine:

```sh
lslot -n all -- <command> [args...]   # a performance measurement: all 4 slots
lslot -- <command> [args...]          # a build, or a test no remote host can run: 1 slot
lslot status                          # who holds each slot, and the queue
```

- A test that does not measure performance goes to a remote host first (Remote test hosts, below); lslot runs it only when no remote host can.
- This machine has 4 slots (`~/.config/rslot/hosts`). A slot is a share by agreement, about 4 threads and 2.5G: nothing stops one lease from using more, and the 10G cap of `exp.slice` is shared by every lease. Waiters get slots in the order they started waiting, and the first waiter holds back everyone behind it, so a measurement waiting for all 4 slots gets them.
- The command runs in its own scope under `exp.slice`, whose `MemoryMax` (in `~/.config/systemd/user/exp.slice`) caps all heavy jobs together, so the kernel kills inside the slice before system RAM reaches that line. `memcap` inside a lease runs in the lease's scope.
- When the command ends, or lslot exits on a signal, lslot stops the scope: every server and process it left running is killed and the slots are released. Start and stop a server inside one command; a job that needs a server across tool calls runs as one script, in the background. The processes in the scope hold the slots, so a lease whose lslot was killed keeps them until its scope ends: `lslot status` marks it `holder gone`, and `systemctl --user stop <scope>` (the `scope=` it shows) frees it.
- Stop what you started by its PID (kept from `$!` or a pid file), or by your lease's scope (`systemctl --user stop "$RSLOT_SCOPE"`). A name or pattern match (`pkill -f`, `pkill <name>`, `killall`) also hits every other agent's processes of this user, here and on the remote hosts: on 2026-12-10 a cleanup's `pkill -f 'sleep 30'` killed another session's `rslot-m2` benchmark, whose `sleep 300` matched (user decision 2026-12-10).
- `$RSLOT_JOBS` is the thread count of the slots held: build with `-j$RSLOT_JOBS` (`build_cubrid.sh` does).

Heavy: CUBRID builds (`build_cubrid.sh`, `cmake --build`, `make`), CTP and shell-test runs, functional tests, benchmarks, and anything that runs `cubrid server|service start`. Containers run under dockerd, outside the slice and outside the lease's scope: run `docker run --rm --memory <limit>` in the foreground of the lslot command.

A heavy job that ends on SIGKILL (exit 137) hit the shared cap while the session survived. List the other heavy jobs with `systemd-cgls --user-unit exp.slice`, and rerun after they finish. Raising the cap is the user's call.

Database files that a server in `exp.slice` writes in tmpfs (`/dev/shm`) also count toward the slice's cap, until the files are deleted. On 2026-12-06, three benchmark databases of about 2G each in `/dev/shm` brought the slice to its 10G cap. Page writes then failed with "Disk quota exceeded" and the next server starts failed. No job got SIGKILL, so the cap is not visible from exit codes. While the slice is at its cap, the other heavy jobs in it cannot get memory either. Keep at most two such databases in tmpfs at a time, and delete them when the run ends. Before you add one, read `systemctl --user show exp.slice -p MemoryCurrent -p MemoryMax`.

## Functional tests run through cubrid-testkit

Run functional tests with cubrid-testkit. Use CTP only when a test cannot run without it: its CLEAN PROCESSES step `kill -9`s every process of the user whose name holds cub, broker or csql, every non-CTP java, sleep and expect process, and removes all of the user's shared memory on that host, so it breaks every other agent's servers and tests there. When CTP is needed, run it inside a docker container, whose pid namespace keeps the kill inside.

## Build modes: optdebug for tests, release for performance

Build and test in the `optdebug` preset only (`build_cubrid.sh optdebug`): one assert-enabled build covers functional verification. Do not build both `debug` and `release` to verify a change. Build `release` only for a performance measurement. This overrides a repository's own instruction to verify both release and an assert-enabled mode, such as `AGENTS.md` in a CUBRID tree (user decision 2026-11-30). Keep the install directory's name as short as `install.rel` (for example `install.opt`): with `install.optdbg`, cases failed on the PL server's unix socket path ("sockname too long") and on a `cubrid.conf` line over the ini parser's limit.

## Remote test hosts

The local slots are for performance measurements and builds. A test that does not measure performance (cubrid-testkit, a TC or shell test, CTP, a repro that starts a server) runs on a remote host that can run it, through `rslot`; it runs here through `lslot` only when no remote host can run it (every candidate host unreachable, or its build would cost more than the wait here), and the report says why (user decision 2026-12-10). The user or the load-balancing agent can also move a job and tells the agent that owns it. Each remote host is leased through `rslot`, so the agents share it:

| Host | Slots | Machine | Runs |
|---|---|---|---|
| `rslot-nb` | 1 | the user's notebook, Ubuntu 26.04 (glibc 2.43) | install trees built here |
| `rslot-m1` | 3 | 192.168.4.111, Rocky Linux 8.10 (glibc 2.28), 80 cpus | Rocky 8 builds only: build in `cubridci/cubridci:build_rl8.10` (see `/data/workspace/topic/conn_pool/build_pr27344_rl8.sh`) |
| `rslot-m2` | 3 | 192.168.4.112, a second container on `rslot-m1`'s machine: same OS, 80 cpus and disks | as on `rslot-m1` |
| `rslot-tp` | 1 | hgryoo-ubuntu-thinkpad over tailscale, Ubuntu 24.04 (glibc 2.39), 8 cpus, 15G | trees built on the host, inside the lease (below) |

```sh
rslot run -H rslot-nb -- bash -c '
  tar -C "$INSTALL" -cf - . | ssh "$RSLOT_HOST" "rm -rf $RSLOT_DIR/install && mkdir $RSLOT_DIR/install && tar -C $RSLOT_DIR/install -xf -"
  tar -C "$TESTDIR" -cf - . | ssh "$RSLOT_HOST" "mkdir -p $RSLOT_DIR/test && tar -C $RSLOT_DIR/test -xf -"
  ssh -n "$RSLOT_HOST" "export CUBRID=$RSLOT_DIR/install ...; cd $RSLOT_DIR/test && ./run.sh"
  ssh -n "$RSLOT_HOST" "tar -C $RSLOT_DIR/test/out -cf - ." | tar -C "$TESTDIR/out" -xf -'
```

- Start it with `run_in_background`; waiting for a slot can take long.
- A performance measurement holds every slot of its host (`rslot run -H <host> -n all`), as on this machine: on `rslot-m1` or `rslot-m2` that keeps our other leases on that container off the disks, but not the leases on the other container, which shares the machine's cpus and disks. With `-n` above 1, `$RSLOT_DIR` is the first slot's dir and `$RSLOT_DIRS` lists them all.
- The remote host has only what you copy into `$RSLOT_DIR` and none of this shell's environment: copy every script and tool the test needs (cubrid-testkit included), and set `CUBRID`, `CUBRID_DATABASES`, `PATH` and `LD_LIBRARY_PATH` inside the ssh command. `rslot-m1` and `rslot-m2` have no rsync, hence tar.
- Keep the install tree and the test's working directory under `$RSLOT_DIR`. When the command ends, rslot kills every remote process whose executable or working directory is under a held slot's dir.
- Other people share the machine of `rslot-m1` and `rslot-m2`, and the user works on the notebook, so a remote host's load can change mid-run. For a performance measurement there, record the host load next to every result (rslot prints it at lease time; read `/proc/loadavg` during the run) and rerun when it moved.
- Three leases share `rslot-m1`, and three share `rslot-m2`: give each run its own `cubrid_port_id` and broker ports, as you would here. The two containers have separate network and IPC namespaces, so ports and shared memory do not collide between them.
- Exit 75: the host is unreachable, or no slot came free within `-t`. Run the test here through `lslot` and say so in your report.
- `rslot status` shows who holds each slot; `rslot --help` lists the options.

### rslot-tp (hgryoo-ubuntu-thinkpad)

- Trees built here need glibc 2.43, so build on the host inside the lease: add a worktree under `$RSLOT_DIR` from its clone `~/dev/cubrid_root` (`origin` = cubrid/cubrid), then `CUBRID=$RSLOT_DIR/inst cmake --preset optdebug && cmake --build --preset optdebug -j8 && cmake --install build_preset_optdebug`. One optdebug build takes about 15 minutes and 4.4G. The slot directory survives the lease, so a later lease on the same slot reuses the build.
- Keep every file under `$RSLOT_DIR` (`/data/rslot/s1`, 226G free on 2026-12-03). `/` is a 128G partition: two optdebug builds in the home directory filled it to 98% during the PR 8851 review.
- No memcap and no sudo there. It is the user's laptop, so its load can change mid-run: record the load as on `rslot-nb`.
