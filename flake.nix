{
  description = "Mobile NixOS port for Xiaomi POCO M2 Pro (gram, SM7125 / miatoll family)";

  # This repository is a fork of Mobile NixOS: the Mobile NixOS sources it
  # builds against are the ones in this tree (./lib, ./modules, ./overlay, ...).
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      # Where flake outputs are built/used from (laptop + nixos-server).
      buildSystem = "x86_64-linux";
      # Host-side helpers (dev shell, image packing): plain x86_64.
      pkgs = import nixpkgs { system = buildSystem; };

      # The phone system is evaluated *natively* for aarch64 so userland comes
      # from cache.nixos.org (the server builds anything else via binfmt).
      # Cross-compiling Phosh meant ~950 source builds (webkitgtk, mutter...).
      devicePkgs = import nixpkgs { system = "aarch64-linux"; };

      # Kernel + U-Boot are big compiles: cross-build those from x86_64
      # instead of running them under emulation. Same overlays mobile-nixos uses.
      crossPkgs = import nixpkgs {
        localSystem = buildSystem;
        crossSystem = "aarch64-linux";
        overlays = [
          (import ./overlay/overlay.nix)
          (import ./overlay/mruby-builder/overlay.nix)
        ];
      };

      mkSystem = configuration: import ./lib/eval-with-configuration.nix {
        pkgs = devicePkgs;
        device = ./devices/xiaomi-gram;
        configuration = [
          configuration
          { _module.args.crossPkgs = crossPkgs; }
        ];
      };

      gram = mkSystem ./configuration.nix;
      cfg = gram.config;
    in
    {
      inherit gram;

      packages.${buildSystem} = {
        # boot partition: U-Boot as an Android boot.img
        u-boot = cfg.system.build.u-boot-bootimg;
        u-boot-debug = cfg.system.build.u-boot-debug-bootimg;
        u-boot-ums = cfg.system.build.u-boot-ums-bootimg;
        u-boot-voice-cvd23 = cfg.system.build.u-boot-voice-cvd23-bootimg;
        u-boot-voice-legacy = cfg.system.build.u-boot-voice-legacy-bootimg;
        # cache partition: FAT32 ESP holding the EFI kernel (UKI)
        esp = cfg.mobile.outputs.uefi.boot-partition;
        # userdata partition: ext4 rootfs (NIXOS_SYSTEM)
        rootfs = cfg.mobile.generatedFilesystems.rootfs.output;
        kernel = cfg.mobile.boot.stage-1.kernel.package;
        efiKernel = cfg.mobile.outputs.uefi.efiKernel;
        # The NixOS system (stage-2); scripts/deploy pushes this over SSH.
        toplevel = cfg.system.build.toplevel;
        qseecom-lite = cfg.system.build.qseecom-lite;
        qseecom-cli = cfg.system.build.qseecom-cli;

        # rootfs as an Android sparse image (zero blocks dropped), zstd-compressed,
        # so the slow server->laptop copy only moves real data.
        # Laptop: zstd -d rootfs.simg.zst && fastboot flash userdata rootfs.simg
        rootfs-sparse = pkgs.runCommand "xiaomi-gram-rootfs-sparse" {
          nativeBuildInputs = [ pkgs.android-tools pkgs.zstd ];
        } ''
          mkdir -p $out
          img2simg ${cfg.mobile.generatedFilesystems.rootfs.output}/*.img rootfs.simg 4096
          zstd -T0 -19 rootfs.simg -o $out/rootfs.simg.zst
        '';

        # Everything flashable in one directory.
        images = pkgs.runCommand "xiaomi-gram-images" { } ''
          mkdir -p $out
          ln -s ${cfg.system.build.u-boot-bootimg}/u-boot.img $out/u-boot.img
          ln -s ${cfg.mobile.outputs.uefi.boot-partition} $out/esp.img
          ln -s ${cfg.mobile.generatedFilesystems.rootfs.output}/*.img $out/rootfs.img
        '';

        default = self.packages.${buildSystem}.images;
      };

      devShells.${buildSystem}.default = pkgs.mkShell {
        packages = with pkgs; [ android-tools rsync openssh jq sshpass mtools dosfstools xz cpio pkgsCross.aarch64-multiplatform.buildPackages.binutils ];
        shellHook = ''
          export PATH="$PWD/scripts:$PATH"
          echo "miatoll dev shell — rbuild <pkg>   (builds on nixos-server, fetches to ./out/<pkg>)"
          echo "                    flash-gram      (see scripts/flash-gram)"
        '';
      };
    };
}
