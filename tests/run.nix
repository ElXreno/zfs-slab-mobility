# One measurement pass, as a NixOS test.
#
# The guest builds a pool, fills the ARC, squeezes it, drops the caches and
# compacts, taking a snapshot of every pageblock at each step. The snapshots
# land in $out and a separate derivation compares them, so a run is cached on
# its own and CI reruns only what changed.
#
# The load is many small files rather than one big one. Object count is what
# grows the caches that hold pageblocks hostage: dnode_t per dnode,
# dmu_buf_impl_t per dbuf, arc_buf_hdr_t_full per buffer. One large file gives
# the ARC plenty of data and leaves those caches nearly empty, and then there is
# nothing for the patches to act on. The set is deliberately larger than guest
# memory so the ARC has to evict rather than hold everything at once.
{
  pkgs,
  lib,
  variants,
  fragload,
  fragcheck,
  fragspike,
}:

{
  variant,
  seed ? 1,
  recordSize ? "128k",
  compression ? "off",
  readJobs ? 0,
  burstJobs ? 0,
  compactWhileWarm ? false,
  cloneWhileWarm ? false,
  cloneJobs ? 4,
  cloneSeconds ? 90,
  # The machine this reproduces has an encrypted pool, dedup on the dataset
  # being cloned into, and a snapshot every fifteen minutes. Each of those puts
  # code in the path that a plain pool never runs, so each is a knob rather
  # than an assumption.
  encrypted ? false,
  dedupDest ? false,
  snapshotWhileCloning ? false,
  writeWhileCloning ? false,
  # Whether cloning waits for a dirty block's transaction group or hands the
  # caller a shortened range to fall back on. The two take different paths out
  # of zfs_clone_range, and only one of them has ever been exercised here.
  bcloneWaitDirty ? null,
  hugeDemand ? 0,
  anonHogMB ? 0,
  hogSeconds ? 60,
  expectSwap ? null,
  verifyAfter ? false,
  soakSeconds ? 0,
  l2arc ? false,
  raidz ? false,
  arcFreezeMB ? 3072,
  compactRounds ? 12,
  compactSeconds ? 90,
  # Anonymous memory held for the whole compact phase, so a folio that has to
  # move finds no free block of its order and the kernel splits it instead.
  hogWhileCompacting ? 0,
  # A floor the ARC may not give way below while that hog runs.
  arcPinMB ? 0,
  # Readers during the compact phase, in threads rather than one at a time.
  readerJobs ? 0,
  # Reclaim meets a chunk of the header's other buffer already locked, which
  # is what a migration batch does on its own only rarely.
  holdOtherInject ? false,
  # ARC floor held at its size from the page cache drop until the hog is over.
  arcFloorPinned ? false,
  files ? 50000,
  fileSize ? 131072,
  memoryMB ? 6144,
  # One vCPU unless a run needs contention: per-CPU allocator lists on four
  # cost separation eleven percent of spread between two runs, one costs two.
  cores ? 1,
  # A deadlock leaves the counters and every phase below untouched, so the run
  # has to be told to look for tasks that stopped rather than failed.
  hungTaskSeconds ? 0,
  # Shared memory taken in one burst while the next model is loaded through
  # mmap, over a page cache still holding the previous one.
  spikeMB ? 0,
  spikeOldFiles ? 5,
  spikeNewFiles ? 3,
  spikeFileMB ? 1024,
  spikeJobs ? 8,
  spikeSeconds ? 600,
  spikePrimaryCache ? "metadata",
  spikeArcMaxMB ? 0,
  spikeReaderJobs ? 0,
  spikeRounds ? 1,
  spikeNewCachedFrac ? "0.33",
  spikeSwapMB ? 2048,
  spikeDirect ? false,
  spikeWriters ? false,
  spikePin ? false,
  spikeExpectShrink ? false,
  spikeToleratesStall ? false,
  thp ? "never",
  preempt ? null,
  diskMB ? 24000,
  arcFloorMB ? 512,
  quietSeconds ? 60,
  hotFiles ? 2048,
  defragMode ? null,
  workingsetProtection ? null,
}:

let
  name =
    "${variant}-${recordSize}-${compression}-seed${toString seed}"
    + lib.optionalString compactWhileWarm "-compactwarm"
    + lib.optionalString cloneWhileWarm "-clonewarm";
  jobsArg = lib.optionalString (readJobs > 0) " -jobs ${toString readJobs}";

  # The read pass ends with memory full and the high orders nearly gone, which
  # is the state a cache growing through vmalloc has to be asked to grow in.
  # Right after the squeeze it was asked with a thousand order 10 blocks free,
  # and any request succeeded. A different seed so the set is cold again.
  burstCmd =
    "fragload -mode read -dir /tank/data/set"
    + " -files ${toString files} -size ${toString fileSize}"
    + " -seed ${toString (seed + 1)} -jobs ${toString burstJobs}";
  setBytes = files * fileSize;

  # The pool takes the first empty images, swap and the cache vdev come after.
  poolDisks = if raidz then 3 else 1;
  letters = "bcdefg";
  poolVdevs = if raidz then "raidz /dev/vdb /dev/vdc /dev/vdd" else "/dev/vdb";
  swapDev = "/dev/vd${builtins.substring poolDisks 1 letters}";
  l2Dev = "/dev/vd${builtins.substring (poolDisks + 1) 1 letters}";
in
# Never substituted: a run is a sample, not a function of its inputs.
(pkgs.testers.runNixOSTest (
  {
    name = "fragmentation-${name}";

    nodes.machine = {
      virtualisation = {
        memorySize = memoryMB;
        inherit cores;
        diskSize = 4096;
        emptyDiskImages =
          map
            (size: {
              inherit size;
              driveConfig.driveExtraOpts.cache = "unsafe";
            })
            (
              (if raidz then lib.replicate 3 (diskMB / 2) else [ diskMB ])
              ++ lib.optional (anonHogMB > 0 || soakSeconds > 0 || l2arc || spikeMB > 0) spikeSwapMB
              ++ lib.optional l2arc 2048
            );
      };

      boot = {
        kernelPackages = variants.${variant};
        supportedFilesystems = [ "zfs" ];
        extraModulePackages = lib.optional (
          variants.${variant}.slabwho != null
        ) variants.${variant}.slabwho;
        # The guest's own dice: kernel placement and khugepaged. The allocator's are in nix/variants.nix.
        kernelParams = [
          "nokaslr"
          "transparent_hugepage=${thp}"
        ]
        ++ lib.optional (preempt != null) "preempt=${preempt}"
        ++ lib.optionals (anonHogMB > 0 || soakSeconds > 0 || spikeMB > 0) [
          "zswap.enabled=1"
          "psi=1"
        ];
        kernel.sysctl = {
          "kernel.randomize_va_space" = 0;
        }
        // lib.optionalAttrs (defragMode != null) {
          "vm.defrag_mode" = defragMode;
        }
        // lib.optionalAttrs (workingsetProtection != null) {
          "vm.workingset_protection" = workingsetProtection;
        }
        # The test driver panics the guest on OOM; a hog run wants the counters instead.
        // lib.optionalAttrs (anonHogMB > 0 || soakSeconds > 0 || spikeMB > 0) {
          "vm.panic_on_oom" = lib.mkForce 0;
        }
        # What the machine that hung runs with.
        // lib.optionalAttrs (spikeMB > 0) {
          "vm.vfs_cache_pressure" = 3000;
          "vm.swappiness" = 100;
          "vm.compaction_proactiveness" = 40;
        }
        // lib.optionalAttrs (hungTaskSeconds > 0) {
          "kernel.hung_task_timeout_secs" = lib.mkForce hungTaskSeconds;
          "kernel.hung_task_warnings" = 1000;
        };
      };

      networking.hostId = "deadbeef";
      environment.systemPackages = [
        fragload
      ]
      ++ lib.optional (
        anonHogMB > 0 || soakSeconds > 0 || verifyAfter || hogWhileCompacting > 0
      ) fragcheck
      ++ lib.optional (spikeMB > 0) fragspike;

      documentation.enable = false;
      services.udisks2.enable = false;
    };

    testScript = ''
      import os
      from datetime import timedelta

      # A transient unit inherits none of the login shell's PATH.
      UNIT_PATH = "/run/current-system/sw/bin:/run/wrappers/bin"

      # A load whose commands are missing leaves its unit active and its shell
      # loop spinning, so every phase below passes while nothing runs.
      def load_is_running(unit):
          machine.succeed("sleep 1")
          said = machine.succeed(
              f"journalctl -u {unit} --no-pager"
              " | grep -E 'command not found|No such file' || true"
          )
          assert not said.strip(), f"{unit} could not run what it was given:\n{said}"
          state = machine.succeed(f"systemctl is-active {unit} || true").strip()
          assert state == "active", f"{unit} is {state} right after it was started"

      machine.start()
      machine.wait_for_unit("multi-user.target")

      machine.succeed("modprobe zfs")
      if ${if holdOtherInject then "True" else "False"}:
          machine.succeed("echo 1 > /sys/module/zfs/parameters/zfs_abd_lru_hold_other")
      ${lib.optionalString (variants.${variant}.slabwho != null) ''machine.succeed("modprobe slabwho")''}
      # Not a secret and not pretending to be one: the point is that the pool
      # runs the encrypted read path, where a dnode block has to be decrypted
      # before anything can be read out of it.
      if ${if encrypted then "True" else "False"}:
          machine.succeed("echo stand-not-a-secret > /run/zfskey")
      machine.succeed(
          "zpool create -f -o ashift=12"
          "${lib.optionalString encrypted " -O encryption=aes-256-gcm -O keyformat=passphrase -O keylocation=file:///run/zfskey"}"
          " tank ${poolVdevs}"
      )
      machine.succeed(
          "zfs create -o recordsize=${recordSize} -o compression=${compression}"
          " -o atime=off tank/data"
      )${
        lib.optionalString l2arc (
          "\n"
          + ''
            machine.succeed("zpool add tank cache ${l2Dev}")
            for p in ("l2arc_write_max", "l2arc_write_boost"):
                machine.succeed(f"echo 268435456 > /sys/module/zfs/parameters/{p}")
            machine.succeed("echo 0 > /sys/module/zfs/parameters/l2arc_noprefetch")
            machine.succeed("echo 8 > /sys/module/zfs/parameters/l2arc_headroom")
          ''
        )
      }

      # ZFS keeps its own tuning: holding the ARC down leaves memory free, and
      # then the allocator never runs short of the high orders being measured.
      ceiling = int(machine.succeed("awk '$1==\"c_max\"{print $3}' /proc/spl/kstat/zfs/arcstats"))

      machine.succeed("echo 0 > /sys/module/zfs/parameters/zfs_bclone_enabled")

      machine.succeed(
          "fragload -mode write -dir /tank/data/set"
          " -files ${toString files} -size ${toString fileSize} -seed ${toString seed}",
          timeout=timedelta(seconds=1800),
      )
      machine.succeed("sync")

      # Holes or clones here would make every number after this point worthless.
      alloc = int(machine.succeed("zpool list -Hp -o alloc tank"))
      want = ${toString setBytes}
      assert alloc > want - want // 8, f"only {alloc} bytes on disk for a {want} byte set"${
        lib.optionalString arcFloorPinned (
          "\n"
          + lib.removeSuffix "\n" ''
            def arc_floor_to_size():
                size, c_max = (
                    int(machine.succeed(f"awk '$1==\"{k}\"{{print $3}}' /proc/spl/kstat/zfs/arcstats"))
                    for k in ("size", "c_max")
                )
                pin = min(size, c_max)
                machine.succeed(f"echo {pin} > /sys/module/zfs/parameters/zfs_arc_min")
                got = int(machine.succeed("awk '$1==\"c_min\"{print $3}' /proc/spl/kstat/zfs/arcstats"))
                assert got == pin, f"the ARC floor stayed at {got} instead of {pin}"

            c_min_before = int(machine.succeed("awk '$1==\"c_min\"{print $3}' /proc/spl/kstat/zfs/arcstats"))
            arc_floor_to_size()
          ''
        )
      }

      machine.succeed("echo 3 > /proc/sys/vm/drop_caches")

      # A snapshot taken while kswapd, kcompactd, the evict thread or a
      # transaction group is still at work records a moment, and two runs never
      # share a moment. Wait until the counters those actors move have stood
      # still for a second. Bounded: a guest that never settles is reported,
      # not waited for.
      def settle(where, seconds=30):
          machine.succeed("sync; zpool sync tank")
          probe = (
              "awk '$1 ~ /^(compact_stall|compact_daemon_wake|compact_isolated"
              "|pgscan_kswapd|pgsteal_kswapd|pgscan_direct|pgmigrate_success"
              "|pgmigrate_fail)$/ { s = s $2 \",\" } END { print s }' /proc/vmstat;"
              " awk '$1 ~ /^(memory_direct_count|memory_indirect_count"
              "|evict_skip)$/ { s = s $3 \",\" } END { print s }'"
              " /proc/spl/kstat/zfs/arcstats"
          )
          last = None
          for _ in range(seconds):
              now = machine.succeed(probe)
              if now == last:
                  return
              last = now
              machine.sleep(duration=timedelta(seconds=1))
          print(f"{where}: memory was still moving after {seconds}s")

      def snapshot(phase):
          settle(phase)
          d = f"/tmp/proc/{phase}"
          machine.succeed(f"mkdir -p {d}/spl/kstat/zfs {d}/sys/kernel")
          for f in ("iomem", "buddyinfo", "pagetypeinfo", "slabinfo", "meminfo", "vmstat"):
              machine.succeed(f"cat /proc/{f} > {d}/{f}")
          machine.succeed(f"cat /proc/spl/kstat/zfs/arcstats > {d}/spl/kstat/zfs/arcstats")
          # Chunk orders and the relocation counters. Without these there is no
          # way to tell whether a run exercised the compound path at all, and a
          # guest small enough for a runner may only ever produce order 0.
          machine.succeed(f"cat /proc/spl/kstat/zfs/abdstats > {d}/spl/kstat/zfs/abdstats")
          machine.succeed(f"cat /proc/spl/kstat/zfs/dbufstats > {d}/spl/kstat/zfs/dbufstats")
          machine.succeed(f"cat /proc/spl/kmem/slab > {d}/spl/kmem-slab")
          for f in ("hostname", "osrelease"):
              machine.succeed(f"cat /proc/sys/kernel/{f} > {d}/sys/kernel/{f}")
          machine.succeed(f"cat /proc/slabwho > {d}/slabwho || true")
          # Which caches SLUB folded together, so a name in the report is never
          # taken for the only thing living in that cache.
          machine.succeed(
              f"find /sys/kernel/slab -maxdepth 1 -type l -printf '%f %l\\n' > {d}/slabmerge"
          )
          for f in ("kpageflags", "kpagecount"):
              machine.succeed(f"gzip -1 -c /proc/{f} > {d}/{f}.gz")

      # A kernel that corrupts a list during migration keeps running afterwards
      # and every phase below still passes, so the run has to be told to look.
      # Printing what it said beats a bare failure: the difference between a
      # double free and a bad list walk is the whole diagnosis.
      def kernel_is_quiet(where):
          said = machine.succeed(
              "dmesg | grep -E 'BUG:|Oops:|kernel BUG at|list_del corruption"
              "|list_add corruption|refcount_t|WARNING: .*(mm/|zfs/|spl/)"
              "${
                lib.optionalString (
                  hungTaskSeconds > 0 && !spikeToleratesStall
                ) "|blocked for more than|blocked in I/O wait|blocked on a mutex"
              }' || true"
          )
          assert not said.strip(), f"the kernel complained during {where}:\n{said}"

      # Chunks of more than one page, right now rather than since boot: the
      # counter is bumped on allocation and bumped down on free.
      def compound_chunks():
          return int(machine.succeed(
              "awk '$1 ~ /^scatter_order_[1-9]/ { n += $3 } END { print n+0 }'"
              " /proc/spl/kstat/zfs/abdstats"
          ))

      # Absent on a build without the relocation patches, which reads as zero.
      def abdstat(name):
          return int(machine.succeed(
              f"awk '$1 == \"{name}\" {{ n = $3 }} END {{ print n+0 }}'"
              " /proc/spl/kstat/zfs/abdstats"
          ))

      # Whatever the diagnostic patch said. Nothing else records the failure
      # being hunted: it reaches userspace as a bare EIO with no ereport and no
      # entry in the pool's error log, so this ring buffer is the only witness.
      def zfs_said(pattern):
          return machine.succeed(
              f"grep -E '{pattern}' /proc/spl/kstat/zfs/dbgmsg || true"
          ).strip()

      # The dbuf relocation probe counts in dbufstats. Absent without the probe
      # patch, which reads as zero.
      def dbufstat(name):
          return int(machine.succeed(
              f"awk '$1 == \"{name}\" {{ n = $3 }} END {{ print n+0 }}'"
              " /proc/spl/kstat/zfs/dbufstats"
          ))

      # Seeded shuffle: read in order, the prefetcher answers most of it.
      with subtest("warm"):
          machine.succeed(
              "fragload -mode read -dir /tank/data/set"
              " -files ${toString files} -size ${toString fileSize} -seed ${toString seed}"
              "${jobsArg}",
              timeout=timedelta(seconds=1800),
          )
          snapshot("warm")${
            lib.optionalString l2arc (
              "\n"
              + ''
                with subtest("l2arc-warm"):
                    l2_size = int(machine.succeed(
                        "awk '$1==\"l2_size\"{print $3}' /proc/spl/kstat/zfs/arcstats"
                    ))
                    print(f"l2arc holds {l2_size} bytes after the warm pass")
                    assert l2_size > 0, "nothing reached the cache device, so the l2arc write path did not run"
              ''
            )
          }

      if ${if cloneWhileWarm then "True" else "False"}:
          with subtest("clone-warm"):
              machine.succeed(
                  "zfs create -o recordsize=${recordSize}"
                  " -o compression=${compression} -o atime=off"
                  "${lib.optionalString dedupDest " -o dedup=blake3"}"
                  " tank/clone"
              )
              # Off for the write phase above, because a clone there would leave
              # the set sharing blocks and the size check would not mean what it
              # says. On now, which is the whole point of this phase.
              machine.succeed("echo 1 > /sys/module/zfs/parameters/zfs_bclone_enabled")
              ${lib.optionalString (bcloneWaitDirty != null) ''
                machine.succeed(
                    "echo ${toString bcloneWaitDirty} >"
                    " /sys/module/zfs/parameters/zfs_bclone_wait_dirty"
                )''}

              machine.succeed(
                  "systemd-run --unit=clone-load"
                  " fragload -mode clone -dir /tank/data/set -dest /tank/clone"
                  " -files ${toString files} -size ${toString fileSize}"
                  " -jobs ${toString cloneJobs} -secs ${toString cloneSeconds}"
              )

              # A build does not stop compiling while it installs. Both earlier
              # attempts cloned against an otherwise idle pool, which leaves out
              # every path that needs a write in flight: a block with a pending
              # clone written before the txg syncs goes to DB_UNCACHED, and
              # anyone waiting on it wakes to EIO.
              if ${if writeWhileCloning then "True" else "False"}:
                  machine.succeed(
                      "systemd-run --unit=write-load"
                      " fragload -mode write -dir /tank/clone/churn"
                      " -files 4096 -size ${toString fileSize}"
                      " -seed ${toString (seed + 7)} -jobs 4"
                  )

              # The machine that hit this takes one every fifteen minutes, and
              # one landed seven minutes before the failure. A snapshot ends a
              # transaction group, which is the boundary cloning cares about.
              if ${if snapshotWhileCloning then "True" else "False"}:
                  # A systemd-run unit gets none of the login shell's PATH.
                  machine.succeed(
                      "systemd-run --unit=snap-load --property=Type=simple"
                      f" --setenv=PATH={UNIT_PATH}"
                      " /bin/sh -c 'i=0; while true; do"
                      " zfs snapshot tank/data@s$i 2>/dev/null;"
                      " zfs destroy tank/data@s$((i-8)) 2>/dev/null;"
                      " i=$((i+1));"
                      " sleep 2; done'"
                  )
                  load_is_running("snap-load")

              # Same three levers that made the last relocation bug show itself:
              # a real high order request rather than the sysctl alone, repeated
              # rounds, and load in flight the whole time.
              for round in range(${toString compactRounds}):
                  machine.execute("echo 512 > /proc/sys/vm/nr_hugepages")
                  machine.execute("echo 1 > /proc/sys/vm/compact_memory")
                  machine.sleep(duration=timedelta(seconds=5))
                  machine.execute("echo 0 > /proc/sys/vm/nr_hugepages")
                  kernel_is_quiet(f"clone round {round}")

              machine.wait_until_fails(
                  "systemctl is-active clone-load",
                  timeout=timedelta(seconds=${toString (cloneSeconds + 120)}),
              )
              if ${if snapshotWhileCloning then "True" else "False"}:
                  machine.succeed("systemctl stop snap-load || true")
              if ${if writeWhileCloning then "True" else "False"}:
                  machine.succeed("systemctl stop write-load || true")
              status = machine.succeed(
                  "systemctl show -p ExecMainStatus --value clone-load"
              ).strip()
              said = machine.succeed(
                  "journalctl -u clone-load --no-pager -o cat || true"
              ).strip()
              print(f"clone unit exited {status}: {said}")

              # The diagnostic patch names the block whenever a read dies on the
              # way out of the dbuf layer, whether or not the clone noticed.
              diag = zfs_said("indirect read failed|woke to DB_UNCACHED"
                              "|dbuf_hold gave nothing")
              if diag:
                  print(f"zfs said:\n{diag}")

              kernel_is_quiet("cloning against a moving ARC")
              assert status == "0", (
                  f"cloning failed while relocation was running (exit {status}):"
                  f"\n{said}\nzfs said:\n{diag or '(nothing)'}"
              )
              snapshot("clone-warm")

      # Compaction has to run while the ARC still holds the chunks it allocated.
      # The compact phase further down runs after the squeeze and a cache drop,
      # by which point almost nothing of ours is left to move, which is why it
      # never exercised relocation however often it ran.
      if ${if compactWhileWarm then "True" else "False"}:
          with subtest("compact-warm"):
              compound = compound_chunks()
              assert compound > 1000, (
                  f"only {compound} chunks larger than a page are allocated, so"
                  " compaction has nothing of ours to move and passing here"
                  " would prove nothing"
              )

              # The dbuf relocation probe answers here, where compaction runs
              # against a full ARC, not in the later compact phase where the ARC
              # has been squeezed and there are few dbufs left to offer. Read as
              # a delta across the rounds below: the reasons are why a dbuf could
              # not be moved, and move_would is the share that could, which is
              # the whole question. Absent without the probe patch, reads zero.
              dbuf_reasons = [
                  "move_offered", "move_would", "move_no_lock", "move_stale",
                  "move_bonus", "move_held", "move_user", "move_dirty",
                  "move_state",
              ]
              dbuf_before = {r: dbufstat(r) for r in dbuf_reasons}

              # kcompactd, not just the synchronous pass a sysctl write drives.
              # The report this reproduces came from the background daemon, and
              # it runs in a different migration mode against a different target
              # order, so driving only the sysctl leaves that path untouched.
              machine.succeed("echo 100 > /proc/sys/vm/compaction_proactiveness")

              # Readers in flight. Relocation refuses a chunk that is being read
              # and that refusal is a path of its own; on the machine this came
              # from, exactly one chunk was refused that way before it died.
              # Without load the guest compacts an ARC nothing is touching.
              machine.succeed(
                  "systemd-run --unit=abd-readers --collect"
                  " fragload -mode hot -dir /tank/data/set"
                  " -files ${toString files} -size ${toString fileSize}"
                  " -seed ${toString seed} -slice ${toString hotFiles}"
                  "${lib.optionalString (readerJobs > 0) " -jobs ${toString readerJobs}"}"
                  " -secs ${toString compactSeconds}"
              )

              if ${toString arcPinMB} > 0:
                  machine.succeed(
                      "echo ${toString (arcPinMB * 1024 * 1024)} >"
                      " /sys/module/zfs/parameters/zfs_arc_min"
                  )

              if ${toString hogWhileCompacting} > 0:
                  machine.succeed(
                      "systemd-run --unit=compact-hog --collect"
                      " fragcheck -mode hog -mb ${toString hogWhileCompacting}"
                      " -secs ${toString compactSeconds}"
                  )
                  load_is_running("compact-hog")

              # Deliberately not succeed(). Writing here runs compaction in the
              # caller's own context, so the corruption being looked for kills
              # this shell, and a dead shell reads as a failed command rather
              # than as what the kernel actually said about it.
              for round in range(${toString compactRounds}):
                  # A genuine high order request. This is what wakes the daemon
                  # on a machine that is merely short of contiguous memory, and
                  # it carries a target order, which decides a branch that both
                  # proactive compaction and the sysctl skip by passing -1.
                  machine.execute("echo 512 > /proc/sys/vm/nr_hugepages")
                  machine.execute("echo 1 > /proc/sys/vm/compact_memory")
                  machine.sleep(duration=timedelta(seconds=5))
                  machine.execute("echo 0 > /proc/sys/vm/nr_hugepages")
                  kernel_is_quiet(f"compaction round {round} against a busy ARC")

              machine.succeed("systemctl stop abd-readers || true")
              if ${toString hogWhileCompacting} > 0:
                  machine.succeed("systemctl stop compact-hog || true")
              if ${toString arcPinMB} > 0:
                  machine.succeed("echo 0 > /sys/module/zfs/parameters/zfs_arc_min")
              kernel_is_quiet("compaction with a full ARC")

              dbuf_delta = {r: dbufstat(r) - dbuf_before[r] for r in dbuf_reasons}
              if dbuf_delta["move_offered"] > 0:
                  print("dbuf probe, across the compaction rounds:")
                  for r in dbuf_reasons:
                      print(f"  {r:14s} {dbuf_delta[r]}")
                  share = 100 * dbuf_delta["move_would"] / dbuf_delta["move_offered"]
                  print(f"  -> {share:.1f}% of offered dbufs were relocatable")

              asked = abdstat("page_isolate_asked")
              moved = abdstat("page_migrated")
              busy = abdstat("page_migrate_busy")
              woke = machine.succeed(
                  "awk '$1 == \"compact_daemon_wake\" { print $2 }' /proc/vmstat"
              ).strip()
              print(
                  f"compound chunks {compound}, offered {asked}, moved {moved},"
                  f" refused busy {busy}, kcompactd woke {woke}"
              )
              assert asked > 0, (
                  "compaction never offered a chunk for relocation, so the path"
                  " under test did not run and this proves nothing"
              )
              snapshot("warm-compacted")

      # What the patches are for, asked as a question the allocator answers in
      # one number: with the ARC holding its chunks, how much contiguous memory
      # can the machine still hand out? Counted while the pages are held, since
      # releasing them first would leave nothing to count.
      if ${toString hugeDemand} > 0:
          with subtest("highorder"):
              before = compound_chunks()
              # Both builds hold the same ARC and kswapd may not shrink it, so
              # the count is about the layout of what is free, not about eviction.
              freeze = ${toString (arcFreezeMB * 1024 * 1024)}
              machine.succeed(f"echo {freeze} > /sys/module/zfs/parameters/zfs_arc_max")
              # A lower ceiling evicts nothing by itself: the ARC gives way on
              # the next allocation, so read a little until it has.
              for _ in range(60):
                  size = int(machine.succeed("awk '$1==\"size\"{print $3}' /proc/spl/kstat/zfs/arcstats"))
                  if size <= freeze:
                      break
                  machine.succeed(
                      "fragload -mode hot -dir /tank/data/set"
                      " -files ${toString files} -size ${toString fileSize}"
                      " -seed ${toString seed} -slice 256 -secs 2",
                      timeout=timedelta(seconds=60),
                  )
              assert size <= freeze + freeze // 20, (
                  f"the ARC is still {size} bytes against a ceiling of {freeze}"
              )
              machine.succeed("echo 1 > /sys/module/zfs/parameters/zfs_arc_shrinker_limit")
              machine.succeed("echo 1 > /proc/sys/vm/compact_memory")
              snapshot("frozen")
              free10 = machine.succeed("awk '{ n += $NF } END { print n+0 }' /proc/buddyinfo").strip()
              free = int(machine.succeed("awk '/^MemFree/{print $2}' /proc/meminfo")) * 1024
              print(f"frozen: ARC {size}, free {free}, order-10 free blocks {free10}")
              want = ${toString hugeDemand} * 2 * 1024 * 1024
              assert free >= want, (
                  f"{free} bytes free against a demand of {want}: the demand"
                  " could only be met by evicting, which is not what is measured"
              )
              machine.succeed("echo ${toString hugeDemand} > /proc/sys/vm/nr_hugepages")
              got = int(machine.succeed("awk '/^HugePages_Total/{print $2}' /proc/meminfo"))
              print(
                  f"asked ${toString hugeDemand}, got {got},"
                  f" compound chunks {before},"
                  f" kernel evicted {abdstat('lru_release')}"
              )
              assert before > 1000, (
                  f"only {before} chunks larger than a page, so the ARC is not"
                  " holding the memory this is meant to compete with"
              )

              snapshot("highorder")
              machine.succeed("echo 0 > /proc/sys/vm/nr_hugepages")
              machine.succeed("echo 0 > /sys/module/zfs/parameters/zfs_arc_shrinker_limit")
              kernel_is_quiet("the high order demand")${
                lib.optionalString (anonHogMB > 0) (
                  "\n"
                  + ''
                    # Thresholds fixed before any run: a folio backend swaps nothing and stalls
                    # under three seconds; stock has to swap, or the pressure was not real.
                    hog = {}
                    if True:
                        with subtest("hog"):
                            def vmstat(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}\" {{ print $2 }}' /proc/vmstat"
                                ).strip() or 0)

                            def meminfo(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}:\" {{ print $2 }}' /proc/meminfo"
                                ).strip()) * 1024

                            def psi_full():
                                return int(machine.succeed(
                                    "awk '$1 == \"full\" { sub(\"total=\", \"\", $5); print $5 }'"
                                    " /proc/pressure/memory"
                                ).strip() or 0)

                            def arcstat(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}\" {{ print $3 }}' /proc/spl/kstat/zfs/arcstats"
                                ).strip() or 0)

                            machine.succeed("mkswap ${swapDev} && swapon ${swapDev}")
                            machine.succeed("echo 1 > /sys/module/zswap/parameters/enabled")

                            # Into the kernel log every two seconds, so the numbers outlive the guest:
                            # what reclaim asked of the ARC, what it got, where the folios sit by generation.
                            hogstat = "\n".join([
                                "#!/bin/sh",
                                "PATH=/run/current-system/sw/bin",
                                "while true; do",
                                "  a=$(awk '$1 ~ /^(lru_folios|lru_release|lru_release_busy|lru_release_lock_miss|lru_release_refused|lru_grab_retry)$/ { printf \"%s=%s \", $1, $3 }' /proc/spl/kstat/zfs/abdstats)",
                                "  b=$(awk '$1 ~ /^(size|c|c_max|lru_evict|lru_evict_skip|lru_evict_held|l2_size|l2_writes_sent|evict_skip|evict_l2_skip|mutex_miss|memory_direct_count|memory_indirect_count)$/ { printf \"%s=%s \", $1, $3 }' /proc/spl/kstat/zfs/arcstats)",
                                "  c=$(awk '$1 ~ /^(zswpout|pswpout|nr_active_file|nr_inactive_file|nr_free_pages|pgscan_kswapd|pgscan_direct|pgsteal_kswapd|pgsteal_direct|pgactivate|pgdeactivate)$/ { printf \"%s=%s \", $1, $2 }' /proc/vmstat)",
                                "  g=$(awk 'NR>2 && NR<=6 { printf \"gen%s=%s/%s \", $1, $3, $4 }' /sys/kernel/debug/lru_gen 2>/dev/null)",
                                "  echo \"hogstat $(date +%s) $a$b$c$g\" > /dev/kmsg",
                                "  sleep 2",
                                "done",
                            ])
                            machine.succeed(f"cat > /run/hogstat.sh <<'EOF'\n{hogstat}\nEOF\nchmod +x /run/hogstat.sh")
                            machine.succeed(
                                "systemd-run --unit=hog-sampler --collect --property=Type=simple"
                                " /run/hogstat.sh"
                            )

                            hog["arc_size"] = arcstat("size")
                            hog["lru_bytes"] = abdstat("lru_bytes")
                            hog["lru_folios"] = abdstat("lru_folios")
                            hog["mem_free"] = meminfo("MemFree")
                            hog["mem_available"] = meminfo("MemAvailable")
                            before = {
                                "zswpout": vmstat("zswpout"),
                                "pswpout": vmstat("pswpout"),
                                "psi_full": psi_full(),
                                "lru_evict": arcstat("lru_evict"),
                            }${
                              lib.optionalString arcFloorPinned (
                                lib.replaceStrings [ "\n" ] [ "\n        " ] (
                                  "\n"
                                  + lib.removeSuffix "\n" ''
                                    def arcline(when):
                                        keys = ("size", "c", "arc_raw_size", "memory_direct_count",
                                                "memory_indirect_count", "lru_evict", "lru_evict_skip",
                                                "lru_evict_busy", "lru_evict_held")
                                        print(f"{when}: " + ", ".join(f"{k} {arcstat(k)}" for k in keys))

                                    arcline("before the hog")
                                    arc_floor_to_size()
                                  ''
                                )
                              )
                            }

                            machine.succeed(
                                "systemd-run --unit=anon-hog --collect"
                                " fragcheck -mode hog -mb ${toString anonHogMB}"
                                " -secs ${toString hogSeconds}"
                            )
                            machine.wait_until_fails(
                                "systemctl is-active anon-hog",
                                timeout=timedelta(seconds=${toString (hogSeconds + 600)}),
                            )${
                              lib.optionalString arcFloorPinned (
                                lib.replaceStrings [ "\n" ] [ "\n        " ] (
                                  "\n"
                                  + lib.removeSuffix "\n" ''
                                    arcline("after the hog")
                                    machine.succeed(f"echo {c_min_before} > /sys/module/zfs/parameters/zfs_arc_min")
                                  ''
                                )
                              )
                            }
                            machine.succeed("systemctl stop hog-sampler || true")
                            status = machine.succeed(
                                "systemctl show -p ExecMainStatus --value anon-hog"
                            ).strip()
                            assert status == "0", f"the hog exited {status}"

                            hog["zswpout"] = vmstat("zswpout") - before["zswpout"]
                            hog["pswpout"] = vmstat("pswpout") - before["pswpout"]
                            hog["psi_full_us"] = psi_full() - before["psi_full"]
                            hog["lru_evict"] = arcstat("lru_evict") - before["lru_evict"]
                            hog["arc_size_after"] = arcstat("size")
                            print(
                                f"hog of ${toString anonHogMB} MiB for ${toString hogSeconds} s:"
                                f" ARC {hog['arc_size']} -> {hog['arc_size_after']},"
                                f" page cache folios {hog['lru_folios']} holding {hog['lru_bytes']},"
                                f" MemAvailable {hog['mem_available']} against MemFree {hog['mem_free']},"
                                f" zswpout {hog['zswpout']}, pswpout {hog['pswpout']},"
                                f" memory full {hog['psi_full_us']} us,"
                                f" kernel evicted {hog['lru_evict']} buffers"
                            )
                            kernel_is_quiet("the anonymous hog")

                            if ${if expectSwap == false then "True" else "False"}:
                                assert hog["lru_folios"] > 0, (
                                    "the ARC holds no page cache folios, so the backend under"
                                    " test is not running"
                                )
                                assert hog["mem_available"] - hog["mem_free"] >= hog["lru_bytes"] * 8 // 10, (
                                    f"MemAvailable counts {hog['mem_available'] - hog['mem_free']} bytes"
                                    f" beyond MemFree, the ARC holds {hog['lru_bytes']} in the page cache"
                                )
                                # with the floor pinned, round robin over cgroups may take a little from the hog
                                zswap_allowed = ${toString (if arcFloorPinned then anonHogMB * 256 / 100 else 0)}
                                assert hog["zswpout"] <= zswap_allowed and hog["pswpout"] == 0, (
                                    f"{hog['zswpout']} pages went to zswap (allowed {zswap_allowed}) and"
                                    f" {hog['pswpout']} to the swap device while the ARC held reclaimable memory"
                                )
                                assert hog["psi_full_us"] <= 3000000, (
                                    f"everything stood still for memory {hog['psi_full_us']} us"
                                    " of the hog"
                                )
                            if ${if expectSwap == true then "True" else "False"}:
                                assert hog["zswpout"] + hog["pswpout"] > 0, (
                                    "nothing was swapped: the hog did not press on memory hard"
                                    " enough for a comparison to say anything"
                                )
                            snapshot("hogged")
                            machine.succeed("swapoff ${swapDev}")
                  ''
                )
              }${
                lib.optionalString (soakSeconds > 0) (
                  "\n"
                  + ''
                    if True:
                        with subtest("soak"):
                            soak = ${toString soakSeconds}
                            machine.succeed("mkswap ${swapDev} && swapon ${swapDev}")
                            machine.succeed("echo 1 > /sys/module/zswap/parameters/enabled")
                            machine.succeed(
                                "zfs create -o recordsize=${recordSize}"
                                " -o compression=${compression} -o atime=off tank/clone"
                            )
                            machine.succeed("echo 1 > /sys/module/zfs/parameters/zfs_bclone_enabled")
                            machine.succeed("echo 100 > /proc/sys/vm/compaction_proactiveness")

                            machine.succeed(
                                "systemd-run --unit=soak-readers --collect"
                                " fragload -mode hot -dir /tank/data/set"
                                " -files ${toString files} -size ${toString fileSize}"
                                " -seed ${toString seed} -slice ${toString hotFiles}"
                                f" -secs {soak}"
                            )
                            machine.succeed(
                                "systemd-run --unit=soak-cloners --collect"
                                " fragload -mode clone -dir /tank/data/set -dest /tank/clone"
                                " -files ${toString files} -size ${toString fileSize}"
                                f" -jobs 2 -secs {soak}"
                            )
                            machine.succeed(
                                "systemd-run --unit=soak-writers --collect --property=Type=simple"
                                f" --setenv=PATH={UNIT_PATH}"
                                " /bin/sh -c 'i=0; while true; do"
                                " fragload -mode write -dir /tank/clone/churn"
                                " -files 2048 -size ${toString fileSize} -seed $((1000+i)) -jobs 2;"
                                " rm -rf /tank/clone/churn; i=$((i+1)); done'"
                            )
                            load_is_running("soak-writers")
                            machine.succeed(
                                "systemd-run --unit=soak-hogs --collect --property=Type=simple"
                                f" --setenv=PATH={UNIT_PATH}"
                                " /bin/sh -c 'while true; do"
                                " fragcheck -mode hog -mb ${toString (memoryMB / 2)} -secs 60;"
                                " sleep 30; done'"
                            )
                            load_is_running("soak-hogs")

                            start = int(machine.succeed("date +%s"))
                            round = 0
                            while int(machine.succeed("date +%s")) - start < soak:
                                machine.execute("echo 512 > /proc/sys/vm/nr_hugepages")
                                machine.execute("echo 1 > /proc/sys/vm/compact_memory")
                                machine.sleep(duration=timedelta(seconds=20))
                                machine.execute("echo 0 > /proc/sys/vm/nr_hugepages")
                                machine.sleep(duration=timedelta(seconds=10))
                                round += 1
                                if round % 10 == 0:
                                    kernel_is_quiet(f"soak round {round}")
                                    said = machine.succeed(
                                        "awk '$1 ~ /^(size|lru_evict|lru_evict_skip)$/ { s = s $1 \"=\" $3 \" \" }"
                                        " END { print s }' /proc/spl/kstat/zfs/arcstats;"
                                        " awk '$1 ~ /^(lru_|page_)/ { s = s $1 \"=\" $3 \" \" } END { print s }'"
                                        " /proc/spl/kstat/zfs/abdstats;"
                                        " awk '$1 ~ /^(zswpout|pswpout|compact_success|pgmigrate_success)$/"
                                        " { s = s $1 \"=\" $2 \" \" } END { print s }' /proc/vmstat;"
                                        " for u in soak-readers soak-cloners soak-writers soak-hogs; do"
                                        " printf '%s=%s ' $u $(systemctl is-active $u); done"
                                    ).replace("\n", " ")
                                    print(f"soak round {round}, {int(machine.succeed('date +%s')) - start}s: {said}")

                            # What each load actually did, because a unit that ran without
                            # running anything is exactly the failure this soak once hid.
                            for unit in ("soak-readers", "soak-cloners", "soak-writers", "soak-hogs"):
                                said = machine.succeed(
                                    f"journalctl -u {unit} --no-pager -o cat | tail -3 || true"
                                ).strip().replace("\n", " | ")
                                cpu = machine.succeed(
                                    f"systemctl show -p CPUUsageNSec --value {unit} || true"
                                ).strip()
                                print(f"{unit} cpu {cpu} ns, last said: {said}")
                                # A unit that finished on its own leaves no accounting behind,
                                # so what it said is the evidence for that one.
                                assert (cpu.isdigit() and int(cpu) > 10**9) or said, (
                                    f"{unit} left neither cpu time ({cpu}) nor a word in its"
                                    " journal, so it was not doing the work it was started for"
                                )

                            for unit in ("soak-readers", "soak-cloners", "soak-writers", "soak-hogs"):
                                machine.execute(f"systemctl stop {unit}")
                            for unit in ("soak-readers", "soak-cloners"):
                                status = machine.succeed(
                                    f"systemctl show -p ExecMainStatus --value {unit}"
                                ).strip()
                                print(f"{unit} exited {status}")
                                assert status in ("0", ""), f"{unit} failed with {status}"
                            machine.succeed("swapoff ${swapDev}")
                            kernel_is_quiet("the soak")
                            snapshot("soaked")
                  ''
                )
              }${
                lib.optionalString (spikeMB > 0) (
                  "\n"
                  + ''
                    if True:
                        with subtest("spike"):
                            def vmstat(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}\" {{ print $2 }}' /proc/vmstat"
                                ).strip() or 0)

                            def meminfo(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}:\" {{ print $2 }}' /proc/meminfo"
                                ).strip()) * 1024

                            def arcstat(name):
                                return int(machine.succeed(
                                    f"awk '$1 == \"{name}\" {{ n = $3 }} END {{ print n+0 }}'"
                                    " /proc/spl/kstat/zfs/arcstats"
                                ).strip())

                            machine.succeed("mkswap ${swapDev} && swapon ${swapDev}")
                            machine.succeed("echo 1 > /sys/module/zswap/parameters/enabled")
                            machine.succeed(
                                "zfs create -o recordsize=1M -o compression=lz4"
                                " -o primarycache=${spikePrimaryCache} -o atime=off tank/models"
                            )
                            for d, n, s in (("old", ${toString spikeOldFiles}, 1), ("new", ${toString spikeNewFiles}, 2)):
                                machine.succeed(
                                    f"fragspike -mode write -dir /tank/models/{d} -files {n}"
                                    f" -mb ${toString spikeFileMB} -seed {s} -jobs 4",
                                    timeout=timedelta(seconds=1800),
                                )
                            machine.succeed("sync; zpool sync tank; echo 3 > /proc/sys/vm/drop_caches")
                            if ${toString spikeArcMaxMB} > 0:
                                machine.succeed(
                                    "echo ${toString (spikeArcMaxMB * 1024 * 1024)} >"
                                    " /sys/module/zfs/parameters/zfs_arc_max"
                                )

                            # Into the kernel log every two seconds, so the numbers outlive a guest that stops.
                            spikestat = "\n".join([
                                "#!/bin/sh",
                                "PATH=/run/current-system/sw/bin",
                                "d=0",
                                "while true; do",
                                "  m=$(awk '$1 ~ /^(MemFree|Cached|Mapped|Shmem|SwapFree|Dirty|Active[(]file[)]|Inactive[(]file[)]|Active[(]anon[)]|Inactive[(]anon[)]):$/ { printf \"%s%d \", $1, $2/1024 }' /proc/meminfo)",
                                "  a=$(awk '$1 ~ /^(size|c|lru_evict|lru_evict_skip|lru_evict_busy|lru_evict_held|evict_skip|mutex_miss|arc_prune|memory_direct_count|memory_throttle_count)$/ { printf \"%s=%s \", $1, $3 }' /proc/spl/kstat/zfs/arcstats)",
                                "  b=$(awk '$1 ~ /^(lru_folios|lru_release|lru_release_busy|lru_release_lock_miss|lru_release_refused|lru_prelock_busy|page_migrated|page_migrate_busy|lru_grab_retry)$/ { printf \"%s=%s \", $1, $3 }' /proc/spl/kstat/zfs/abdstats)",
                                "  v=$(awk '$1 ~ /^(pgscan_kswapd|pgscan_direct|pgsteal_kswapd|pgsteal_direct|allocstall_normal|compact_stall|pgmigrate_success|pgmigrate_fail|zswpout|pswpout)$/ { printf \"%s=%s \", $1, $2 }' /proc/vmstat)",
                                "  nd=$(grep -l '^State:.D' /proc/[0-9]*/task/[0-9]*/status 2>/dev/null | wc -l)",
                                "  echo \"spikestat $(date +%s) $m$a$b$v dstate=$nd txg=$t\" > /dev/kmsg",
                                # Every blocked task's stack once the sync thread has stood still for ten seconds.
                                "  cc=$(awk '$1 == \"c\" { print $3 }' /proc/spl/kstat/zfs/arcstats)",
                                "  if [ -z \"$cmin\" ] || [ \"$cc\" -lt \"$cmin\" ]; then cmin=$cc; echo $cmin > /run/spike-cmin; fi",
                                "  t=$(awk '{ print $3 }' /proc/$(pgrep -x txg_sync | head -1)/stat 2>/dev/null)",
                                "  if [ \"$t\" = D ]; then d=$((d+1)); else d=0; fi",
                                "  if [ $d -eq 5 ]; then echo w > /proc/sysrq-trigger; fi",
                                "  sleep 2",
                                "done",
                            ])
                            machine.succeed(f"cat > /run/spikestat.sh <<'EOF'\n{spikestat}\nEOF\nchmod +x /run/spikestat.sh")
                            machine.succeed(
                                "systemd-run --unit=spike-sampler --collect --property=Type=simple"
                                " /run/spikestat.sh"
                            )

                            # Readers keeping the ARC's own folios churning under the cap while the burst runs.
                            if ${toString spikeReaderJobs} > 0:
                                machine.succeed(
                                    "systemd-run --unit=spike-readers --collect"
                                    " fragload -mode read -dir /tank/data/set"
                                    " -files ${toString files} -size ${toString fileSize}"
                                    " -seed ${toString seed} -jobs ${toString spikeReaderJobs} -passes 1000000"
                                )

                            # Everything on the machine that hung lives on the pool, the journal included,
                            # so writes and their transaction groups never stop while the burst runs.
                            if ${if spikeWriters then "True" else "False"}:
                                machine.succeed(
                                    "systemd-run --unit=spike-journal --collect --property=Type=simple"
                                    f" --setenv=PATH={UNIT_PATH}"
                                    " /bin/sh -c 'while true; do"
                                    " dd if=/dev/urandom of=/tank/data/journal bs=64k count=4"
                                    " oflag=append conv=notrunc,fsync 2>/dev/null;"
                                    " sleep 0.2; done'",
                                    "systemd-run --unit=spike-writer --collect --property=Type=simple"
                                    f" --setenv=PATH={UNIT_PATH}"
                                    " /bin/sh -c 'i=0; while true; do"
                                    " fragload -mode write -dir /tank/data/churn"
                                    " -files 2048 -size ${toString fileSize} -seed $((2000+i)) -jobs 2;"
                                    " rm -rf /tank/data/churn; i=$((i+1)); done'",
                                )
                                load_is_running("spike-journal")
                                load_is_running("spike-writer")

                            counters = ("pgsteal_kswapd", "pgsteal_direct", "allocstall_normal",
                                        "compact_stall", "pgmigrate_success", "zswpout")
                            scans_before = arcstat("memory_direct_count") + arcstat("memory_indirect_count")
                            for round in range(${toString spikeRounds}):
                                # The previous model streamed and let go: its pages stay cached with nothing mapping them.
                                machine.succeed(
                                    "fragspike -mode map -dir /tank/models/old -files ${toString spikeOldFiles}"
                                    " -jobs ${toString spikeJobs}",
                                    "fragspike -mode map -dir /tank/models/new -files ${toString spikeNewFiles}"
                                    " -jobs ${toString spikeJobs} -frac ${spikeNewCachedFrac}",
                                    timeout=timedelta(seconds=1800),
                                )
                                cached, mapped = meminfo("Cached"), meminfo("Mapped")
                                print(f"round {round}: previous model streamed and let go: Cached {cached}, Mapped {mapped}")
                                assert cached > ${toString (memoryMB * 1024 * 1024 / 2)}, (
                                    f"only {cached} bytes cached after the stream, so the burst"
                                    " would not meet a full page cache and passing proves nothing"
                                )

                                before = {k: vmstat(k) for k in counters}
                                before["lru_evict"] = arcstat("lru_evict")
                                before["lru_evict_busy"] = arcstat("lru_evict_busy")

                                # The next model read by many threads straight into a host arena taken
                                # at the same moment, and mapped by as many more.
                                burst = [
                                    ("spike-map", "fragspike -mode map -dir /tank/models/new"
                                                  " -files ${toString spikeNewFiles} -jobs ${toString spikeJobs} -secs 5"),
                                ]
                                if ${if spikeDirect then "True" else "False"}:
                                    # The loader's own reader: O_DIRECT in 8 MiB chunks into a lazy huge page
                                    # bank, beside host memory taken for the rest of the burst.
                                    burst += [
                                        ("spike-load", "fragspike -mode load -direct -dir /tank/models/new"
                                                       " -files ${toString spikeNewFiles} -mb ${
                                                         toString (spikeNewFiles * spikeFileMB)
                                                       }"
                                                       " -jobs 8 -secs 5${lib.optionalString spikePin " -pin"}"),
                                        ("spike-shm", "fragspike -mode shm -mb ${
                                          toString (spikeMB - spikeNewFiles * spikeFileMB)
                                        }"
                                                      " -jobs ${toString spikeJobs} -secs 5${lib.optionalString spikePin " -pin"}"),
                                    ]
                                else:
                                    burst += [
                                        ("spike-load", "fragspike -mode load -dir /tank/models/new"
                                                       " -files ${toString spikeNewFiles} -mb ${toString spikeMB}"
                                                       " -jobs ${toString spikeJobs} -secs 5"),
                                    ]
                                units = [u for u, _ in burst]
                                for unit, cmd in burst:
                                    machine.succeed(f"rm -f /run/{unit}.rc")
                                    machine.succeed(
                                        f"systemd-run --unit={unit} --property=Type=simple"
                                        f" --setenv=PATH={UNIT_PATH}"
                                        f" /bin/sh -c '{cmd}; echo $? > /run/{unit}.rc'"
                                    )
                                try:
                                    machine.wait_until_fails(
                                        "systemctl is-active " + " ".join(units),
                                        timeout=timedelta(seconds=${toString spikeSeconds}),
                                    )
                                except Exception:
                                    machine.execute("echo w > /proc/sysrq-trigger", timeout=60)
                                    _, stacks = machine.execute(
                                        "for t in /proc/[0-9]*/task/[0-9]*; do"
                                        " grep -q '^State:.D' $t/status 2>/dev/null || continue;"
                                        " echo \"== $(cat $t/comm) $t\"; cat $t/stack; done",
                                        timeout=120,
                                    )
                                    print(f"tasks in D state:\n{stacks}")
                                    raise Exception(
                                        f"round {round}: the load and the burst did not finish in ${toString spikeSeconds} s"
                                    )

                                for unit in units:
                                    said = machine.succeed(f"journalctl -u {unit} --no-pager -o cat | tail -1").strip()
                                    rc = machine.succeed(f"cat /run/{unit}.rc 2>/dev/null || true").strip()
                                    # Pinning most of memory may end in the OOM killer, which is the machine
                                    # recovering; what this check is after is the pool standing still before it.
                                    result = machine.succeed(f"systemctl show -p Result --value {unit} || true").strip()
                                    if not rc and result == "oom-kill":
                                        rc = "oom-kill"
                                        machine.succeed(f"systemctl reset-failed {unit} || true")
                                    print(f"round {round}: {unit} exited {rc}: {said}")
                                    assert rc in ("0", "oom-kill"), f"{unit} failed with {rc or 'nothing'}: {said}"

                                delta = {k: vmstat(k) - before[k] for k in counters}
                                delta["lru_evict"] = arcstat("lru_evict") - before["lru_evict"]
                                delta["lru_evict_busy"] = arcstat("lru_evict_busy") - before["lru_evict_busy"]
                                print(f"round {round}, across the burst: {delta}, Cached {cached} -> {meminfo('Cached')}")
                                assert delta["pgsteal_kswapd"] + delta["pgsteal_direct"] > 0, (
                                    "nothing was reclaimed during the burst, so it did not press"
                                    " on memory and passing proves nothing"
                                )
                                kernel_is_quiet(f"spike round {round}")

                            # Stalls here happen on stock ZFS as well, so they are reported rather than failed on.
                            stall = machine.succeed(
                                "dmesg | grep -oE 'blocked (in I/O wait )?for more than [0-9]+ seconds'"
                                " | grep -oE '[0-9]+' | sort -n | tail -1 || true"
                            ).strip() or "0"
                            print(f"longest hung task report across the spike: {stall} s")

                            if ${if spikeExpectShrink then "True" else "False"}:
                                # What the ARC owns: with its folios kept out of reclaim, it has to lower its own target.
                                cmin = int(machine.succeed("cat /run/spike-cmin").strip())
                                scans = arcstat("memory_direct_count") + arcstat("memory_indirect_count") - scans_before
                                cap = ${toString (spikeArcMaxMB * 1024 * 1024)}
                                print(f"ARC target lowest during the spike {cmin} of {cap}, shrinker scans {scans}")
                                assert cmin < cap and scans > 0, (
                                    f"the ARC kept its target at {cmin} of {cap} with {scans} shrinker scans"
                                    " while memory ran out, so nothing gave its page cache folios back"
                                )

                            machine.succeed("systemctl stop spike-sampler spike-readers spike-journal spike-writer || true")
                            kernel_is_quiet("the spike")
                            machine.succeed("swapoff ${swapDev}")
                  ''
                )
              }${
                lib.optionalString verifyAfter (
                  "\n"
                  + ''
                    with subtest("verify"):
                        machine.succeed(
                            "fragcheck -mode verify -dir /tank/data/set"
                            " -files ${toString files} -size ${toString fileSize} -seed ${toString seed}",
                            timeout=timedelta(seconds=1800),
                        )
                        kernel_is_quiet("verifying the set")
                  ''
                )
              }

      with subtest("squeeze"):
          machine.succeed(
              "echo ${toString (arcFloorMB * 1024 * 1024)} > /sys/module/zfs/parameters/zfs_arc_max"
          )
          machine.succeed(
              "fragload -mode hot -dir /tank/data/set"
              " -files ${toString files} -size ${toString fileSize} -seed ${toString seed}"
              " -slice ${toString hotFiles} -secs ${toString quietSeconds}",
              timeout=timedelta(seconds=1800),
          )
          snapshot("squeezed")

      with subtest("drop"):
          machine.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
          machine.sleep(duration=timedelta(seconds=5))
          snapshot("dropped")

      # Object mobility only acts inside compaction, and nothing above asks for it.
      with subtest("compact"):
          machine.succeed("echo 1 > /proc/sys/vm/compact_memory")
          machine.sleep(duration=timedelta(seconds=10))
          snapshot("compacted")

      # Memory fragmented and busy, unlike above. Writing zero would not restore
      # the ceiling: arc_c_max stays where the squeeze put it.
      with subtest("reread"):
          machine.succeed(f"echo {ceiling} > /sys/module/zfs/parameters/zfs_arc_max")
          machine.succeed(
              "fragload -mode read -dir /tank/data/set"
              " -files ${toString files} -size ${toString fileSize} -seed ${toString seed}"
              "${jobsArg}",
              timeout=timedelta(seconds=1800),
          )
          ${lib.optionalString (
            burstJobs > 0
          ) ''machine.succeed("${burstCmd}", timeout=timedelta(seconds=1800))''}
          snapshot("reread")${
            lib.optionalString l2arc (
              "\n"
              + ''
                with subtest("l2arc-reread"):
                    l2_hits = int(machine.succeed(
                        "awk '$1==\"l2_hits\"{print $3}' /proc/spl/kstat/zfs/arcstats"
                    ))
                    print(f"l2arc answered {l2_hits} reads")
                    assert l2_hits > 0, "no read came back from the cache device, so the l2arc read path did not run"
              ''
            )
          }

      kernel_is_quiet("the run")${
        lib.optionalString holdOtherInject (
          "\n"
          + ''
            busy = arcstat("lru_evict_busy")
            print(f"reclaim refused {busy} times with the other buffer held")
            assert busy > 0, (
                "no eviction met the held chunk, so the guard was never asked and"
                " a run that passes here proves nothing"
            )
          ''
        )
      }${
        lib.optionalString (anonHogMB > 0 || soakSeconds > 0) (
          "\n"
          + ''
            with subtest("unload"):
                machine.succeed("systemctl stop zfs-zed || true")
                machine.succeed("zpool export tank")
                machine.succeed("modprobe -r zfs")
                kernel_is_quiet("unloading the module")
          ''
        )
      }

      os.makedirs(os.environ["out"], exist_ok=True)
      machine.copy_from_machine("/tmp/proc", "")${
        lib.optionalString (anonHogMB > 0) (
          "\n"
          + ''
            import json
            with open(os.path.join(os.environ["out"], "hog.json"), "w") as f:
                json.dump(hog, f, indent=1)
          ''
        )
      }
    '';
  }
  // lib.optionalAttrs (soakSeconds > 0) {
    globalTimeout = 3600 + soakSeconds;
  }
  # A run watching for a deadlock reports one by not finishing, so it may not
  # take the default hour to say so.
  // lib.optionalAttrs (hungTaskSeconds > 0 && soakSeconds == 0) {
    globalTimeout = 1200;
  }
  // lib.optionalAttrs (spikeMB > 0) {
    globalTimeout = 1200 + spikeRounds * spikeSeconds;
  }
)).overrideTestDerivation
  ((import ./_vm.nix).ramTest { })
