{
  pkgs,
  lib,
  variants,
  fragload,
  fragcheck,
}:

{
  variant,
  seed ? 1,
  memoryMB ? 6144,
  cores ? 4,
}:

let
  name = "lru-health-${variant}-seed${toString seed}";
in
(pkgs.testers.runNixOSTest {
  inherit name;

  nodes.machine = {
    virtualisation = {
      memorySize = memoryMB;
      inherit cores;
      diskSize = 4096;
      emptyDiskImages = [
        {
          size = 16384;
          driveConfig.driveExtraOpts.cache = "unsafe";
        }
      ];
    };

    boot = {
      kernelPackages = variants.${variant};
      supportedFilesystems = [ "zfs" ];
      kernelParams = [
        "nokaslr"
        "hung_task_panic=1"
        "hung_task_timeout_secs=45"
      ];
      kernel.sysctl."vm.panic_on_oom" = lib.mkForce 0;
    };

    networking.hostId = "deadbeef";
    environment.systemPackages = [
      fragload
      fragcheck
      pkgs.fio
    ];

    documentation.enable = false;
    services.udisks2.enable = false;
  };

  testScript = ''
    import json
    import os
    import time
    from datetime import timedelta

    BIN = "/run/current-system/sw/bin"
    out = os.environ["out"]
    os.makedirs(out, exist_ok=True)

    def abdstat(key):
        return int(machine.succeed(
            f"awk '$1 == \"{key}\" {{ n = $3 }} END {{ print n+0 }}' /proc/spl/kstat/zfs/abdstats"
        ).strip())

    def vmstat(key):
        return int(machine.succeed(
            f"awk '$1 == \"{key}\" {{ n = $2 }} END {{ print n+0 }}' /proc/vmstat"
        ).strip())

    def radix_nodes():
        parts = machine.succeed(
            "awk '$1 == \"radix_tree_node\" { print $2, $3, $4 }' /proc/slabinfo"
        ).split()
        return int(parts[0]), int(parts[1]), int(parts[2])

    def kernel_is_quiet(where):
        said = machine.succeed(
            "dmesg | grep -E 'BUG:|Oops:|WARNING: .*(mm/|zfs/|spl/)|kernel BUG at|list_del corruption"
            "|list_add corruption|refcount_t|blocked for more than' || true"
        )
        assert not said.strip(), f"kernel complained during {where}:\n{said}"

    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.succeed("modprobe zfs")
    machine.succeed("zpool create -f -o ashift=12 tank /dev/vdb")
    machine.succeed("zfs create -o recordsize=128k -o compression=off -o atime=off tank/rs128k")
    machine.succeed("zfs create -o recordsize=1M -o compression=off -o atime=off tank/rs1m")
    machine.succeed("zfs create -o recordsize=16k -o compression=off -o atime=off tank/rs16k")

    with subtest("populate"):
        machine.succeed(
            f"{BIN}/fragload -mode write -dir /tank/rs128k/set -files 24000 -size 131072 -jobs ${toString cores} -seed ${toString seed}",
            timeout=timedelta(seconds=900),
        )
        machine.succeed(
            f"{BIN}/fio --name=big --filename=/tank/rs1m/file --size=3G --rw=write --bs=1M"
            " --ioengine=psync --refill_buffers=1 --end_fsync=1 --output=/dev/null",
            timeout=timedelta(seconds=900),
        )
        machine.succeed(
            f"{BIN}/fragload -mode write -dir /tank/rs16k/set -files 32000 -size 16384 -jobs ${toString cores} -seed ${toString (seed + 1)}",
            timeout=timedelta(seconds=900),
        )
        machine.succeed("sync; zpool sync tank; echo 3 > /proc/sys/vm/drop_caches")

    with subtest("no-split-orphans"):
        machine.succeed(
            f"{BIN}/fio --name=r1m --filename=/tank/rs1m/file --size=3G --rw=randread --bs=1M"
            " --ioengine=psync --numjobs=4 --io_size=1G --output=/dev/null",
            timeout=timedelta(seconds=600),
        )
        machine.succeed(
            f"{BIN}/fragload -mode read -dir /tank/rs128k/set -files 24000 -size 131072 -jobs ${toString cores} -seed ${toString seed}",
            timeout=timedelta(seconds=600),
        )
        assert abdstat("lru_folios") > 1000, "ARC folios did not join page cache"
        machine.succeed(
            f"systemd-run --unit=compact-hog --collect {BIN}/fragcheck -mode hog -mb 2048 -secs 60"
        )
        for _ in range(12):
            machine.execute("echo 512 > /proc/sys/vm/nr_hugepages")
            machine.execute("echo 1 > /proc/sys/vm/compact_memory")
            time.sleep(2)
            machine.execute("echo 0 > /proc/sys/vm/nr_hugepages")
        machine.succeed("systemctl stop compact-hog || true")
        machine.succeed("sync; zpool sync tank")
        time.sleep(2)

        lru_bytes_before_drop = abdstat("lru_bytes")
        kfile_before_drop = vmstat("nr_kernel_file_pages") * 4096
        orphan_before = max(0, kfile_before_drop - lru_bytes_before_drop)

        machine.succeed("echo 3 > /proc/sys/vm/drop_caches")
        time.sleep(2)
        lru_bytes_after_drop = abdstat("lru_bytes")
        kfile_after_drop = vmstat("nr_kernel_file_pages") * 4096
        orphan_after = max(0, kfile_after_drop - lru_bytes_after_drop)

        print(
            f"split-orphan check: before drop kfile={kfile_before_drop} lru={lru_bytes_before_drop} diff={orphan_before};"
            f" after drop kfile={kfile_after_drop} lru={lru_bytes_after_drop} diff={orphan_after}"
        )
        if kfile_before_drop > 0:
            assert orphan_before <= 16 * 1048576, (
                f"{orphan_before} bytes of kernel file pages left outside abdstats.lru_bytes after compaction"
            )
            assert orphan_after <= 8 * 1048576, (
                f"{orphan_after} bytes of orphan kernel file pages survived drop_caches"
            )
        kernel_is_quiet("no-split-orphans")

    with subtest("radix-tree-bounded"):
        machine.succeed("echo 536870912 > /sys/module/zfs/parameters/zfs_arc_max")
        for r in range(4):
            machine.succeed(
                f"{BIN}/fragload -mode read -dir /tank/rs16k/set -files 32000 -size 16384 -jobs ${toString cores} -seed {r + 10}",
                timeout=timedelta(seconds=600),
            )
            machine.succeed(
                f"{BIN}/fragload -mode read -dir /tank/rs128k/set -files 24000 -size 131072 -jobs ${toString cores} -seed {r + 20}",
                timeout=timedelta(seconds=600),
            )
        machine.succeed("sync; zpool sync tank; echo 3 > /proc/sys/vm/drop_caches")
        time.sleep(2)
        rt_active, rt_total, rt_objsize = radix_nodes()
        rt_bytes = rt_total * rt_objsize
        joins = abdstat("lru_join")
        folios_live = abdstat("lru_folios")
        print(
            f"radix_tree_node after {joins} joins (live folios {folios_live}):"
            f" active={rt_active} total={rt_total} bytes={rt_bytes}"
        )
        assert joins > 100000, f"only {joins} joins during churn, test did not churn enough"
        assert rt_bytes <= 64 * 1048576, (
            f"radix_tree_node grew to {rt_bytes} bytes ({rt_total} objects) after {joins} joins"
        )
        kernel_is_quiet("radix-tree-bounded")

    with subtest("runtime-kill-switch"):
        machine.succeed("echo 0 > /sys/module/zfs/parameters/zfs_abd_lru_enable")
        machine.succeed("echo 3 > /proc/sys/vm/drop_caches")
        time.sleep(2)
        joins_off_before = abdstat("lru_join")
        machine.succeed(
            f"{BIN}/fragload -mode read -dir /tank/rs128k/set -files 4000 -size 131072 -jobs ${toString cores} -seed 99",
            timeout=timedelta(seconds=300),
        )
        joins_off_after = abdstat("lru_join")
        assert joins_off_after == joins_off_before, (
            f"lru_join increased from {joins_off_before} to {joins_off_after} while zfs_abd_lru_enable=0"
        )
        machine.succeed("echo 1 > /sys/module/zfs/parameters/zfs_abd_lru_enable")
        machine.succeed("echo 3 > /proc/sys/vm/drop_caches")
        machine.succeed(
            f"{BIN}/fragload -mode read -dir /tank/rs128k/set -files 4000 -size 131072 -jobs ${toString cores} -seed 100",
            timeout=timedelta(seconds=300),
        )
        joins_on_after = abdstat("lru_join")
        assert joins_on_after > joins_off_after, "lru_join did not resume after zfs_abd_lru_enable=1"
        kernel_is_quiet("runtime-kill-switch")

    with subtest("unload"):
        machine.succeed("systemctl stop zfs-zed || true")
        machine.succeed("zpool export tank")
        machine.succeed("modprobe -r zfs")
        kernel_is_quiet("unload")

    result = {
        "name": "${name}",
        "variant": "${variant}",
        "orphan_before": orphan_before,
        "orphan_after": orphan_after,
        "radix_active": rt_active,
        "radix_total": rt_total,
        "radix_bytes": rt_bytes,
        "joins": joins,
    }
    print(json.dumps(result))
    with open(os.path.join(out, "result.json"), "w") as f:
        json.dump(result, f, indent=1)
  '';
}).overrideTestDerivation
  ((import ./_vm.nix).ramTest { })
