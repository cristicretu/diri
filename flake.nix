{
  description = "Diri: run and watch coding agents";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      # Only the platform this flake is built and run on. The app also supports
      # aarch64; add it here once someone verifies it.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # The compiler CI builds with, at the version and checksum its action pins:
      # another Odin release may not compile the app.
      odinRelease =
        let
          action = builtins.readFile ./.github/actions/odin/action.yml;
          found = builtins.match ".*(https://[^ ]*/odin-linux-amd64-(dev-[^/ ]*)\\.tar\\.gz)[^\"]*\"([0-9a-f]{64}) .*" action;
        in
        assert lib.assertMsg (found != null) "no Linux Odin release in .github/actions/odin/action.yml";
        {
          url = lib.elemAt found 0;
          version = lib.elemAt found 1;
          sha256 = lib.elemAt found 2;
        };

      odinPackage =
        {
          stdenvNoCC,
          fetchurl,
          makeBinaryWrapper,
          clang,
        }:
        stdenvNoCC.mkDerivation {
          pname = "odin";
          inherit (odinRelease) version;
          src = fetchurl { inherit (odinRelease) url sha256; };
          nativeBuildInputs = [ makeBinaryWrapper ];
          # The release is a static binary, and it links with clang: the wrapped
          # one, ahead of the bare clang that clangStdenv also puts on PATH.
          installPhase = ''
            runHook preInstall
            mkdir -p $out/bin $out/share
            cp -r . $out/share/odin
            makeBinaryWrapper $out/share/odin/odin $out/bin/odin \
              --prefix PATH : ${lib.makeBinPath [ clang ]}
            runHook postInstall
          '';
          dontFixup = true;
        };

      diri =
        {
          lib,
          clangStdenv,
          stdenvNoCC,
          runCommand,
          removeReferencesTo,
          callPackage,
          makeBinaryWrapper,
          zig_0_17,
          perl,
          pkg-config,
          imagemagick,
          python3,
          at-spi2-core,
          tesseract,
          fontconfig,
          freetype,
          harfbuzz,
          libGL,
          libx11,
          sqlite,
          curl,
          dconf,
          ffmpeg-headless,
          git,
          glib,
          gobject-introspection,
          gnutar,
          gsettings-desktop-schemas,
          libnotify,
          lsof,
          openssh,
          xdg-utils,
          zenity,
        }:
        let
          odin = callPackage odinPackage { };

          # No file in the repository names the release, so this is the version
          # build_linux.sh gives a build from source, dated by its commit.
          date = self.lastModifiedDate;
          version = "2.0.0-unstable-${lib.substring 0 4 date}-${lib.substring 4 2 date}-${lib.substring 6 2 date}";

          # The helpers the app copies to SSH hosts. The app checks them against
          # manifest.tsv, so nothing may touch their bytes after host/build.sh.
          hostHelpers = stdenvNoCC.mkDerivation {
            name = "diri-host-helpers";
            src = lib.fileset.toSource {
              root = ./diri-odin;
              fileset = lib.fileset.unions [
                ./diri-odin/host
                ./diri-odin/move
                ./diri-odin/rproto
                ./diri-odin/src/plat
                ./diri-odin/sysport
              ];
            };
            nativeBuildInputs = [
              odin
              perl # shasum
              zig_0_17
            ];
            dontConfigure = true;
            buildPhase = ''
              runHook preBuild
              export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
              patchShebangs host/build.sh
              host/build.sh
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              cp -r build/host $out
              runHook postInstall
            '';
            dontFixup = true;
          };

          cuaHelpers = stdenvNoCC.mkDerivation {
            name = "diri-cua-helpers";
            src = lib.fileset.toSource {
              root = ./diri-odin;
              fileset = ./diri-odin/cua;
            };
            nativeBuildInputs = [ odin python3 zig_0_17 ];
            dontConfigure = true;
            buildPhase = ''
              runHook preBuild
              export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
              patchShebangs cua/build.sh
              cua/build.sh --release --linux-helpers-only
              runHook postBuild
            '';
            installPhase = ''
              runHook preInstall
              cp -r build/cua-linux $out
              runHook postInstall
            '';
            dontFixup = true;
          };

          # The app asks gsettings for the system's dark mode and font. NixOS has
          # no global schemas, so this one brings its own.
          gsettings = runCommand "diri-gsettings" { nativeBuildInputs = [ makeBinaryWrapper ]; } ''
            makeBinaryWrapper ${lib.getExe' glib "gsettings"} $out/bin/gsettings \
              --prefix XDG_DATA_DIRS : ${glib.getSchemaDataDirPath gsettings-desktop-schemas} \
              --prefix GIO_EXTRA_MODULES : ${lib.getLib dconf}/lib/gio/modules
          '';

          # Only the engine's Python subprocesses need GI and the Atspi typelib.
          cuaPython = runCommand "diri-cua-python" { nativeBuildInputs = [ makeBinaryWrapper ]; } ''
            makeBinaryWrapper ${lib.getExe (python3.withPackages (ps: [ ps.pygobject3 ]))} $out/bin/python3 \
              --prefix GI_TYPELIB_PATH : ${lib.makeSearchPathOutput "lib" "lib/girepository-1.0" [
                at-spi2-core
                glib
                gobject-introspection
              ]}
          '';
          # The shim uses Tesseract's default English model.
          cuaTesseract = tesseract.override { enableLanguages = [ "eng" ]; };
        in
        clangStdenv.mkDerivation {
          pname = "diri";
          inherit version;
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./LICENSE
              ./NOTICE
              ./diri-odin/assets/fonts
              ./diri-odin/assets/icon.png
              ./diri-odin/build_linux.sh
              ./diri-odin/cua
              ./diri-odin/move
              ./diri-odin/packaging/linux
              ./diri-odin/plugins
              ./diri-odin/rproto
              ./diri-odin/scripts/helper_manifest.sh
              ./diri-odin/scripts/linux_symbols.sh
              ./diri-odin/src
              ./diri-odin/sysport
              ./docs/third-party
            ];
          };
          sourceRoot = "source/diri-odin";

          # The app runs these by absolute path, and NixOS has none of them there.
          postPatch = ''
            patchShebangs build_linux.sh cua/build.sh scripts/helper_manifest.sh scripts/linux_symbols.sh
            find src -name '*.odin' -exec sed -i \
              -e 's|"/usr/bin/curl"|"${lib.getExe curl}"|g' \
              -e 's|"/usr/bin/ssh"|"${lib.getExe openssh}"|g' \
              -e 's|"/usr/bin/tar"|"${lib.getExe gnutar}"|g' \
              -e 's|"/usr/sbin/lsof"|"${lib.getExe lsof}"|g' {} +
            substituteInPlace cua/shims/linux_cua_shim.c \
              --replace-fail 'find_in_path("python3",' 'find_in_path("${cuaPython}/bin/python3",' \
              --replace-fail 'find_in_path("tesseract",' 'find_in_path("${lib.getExe cuaTesseract}",'
          '';

          nativeBuildInputs = [
            imagemagick
            makeBinaryWrapper
            odin
            perl # shasum for helper_manifest.sh
            pkg-config
            python3
            removeReferencesTo
          ];
          buildInputs = [
            fontconfig
            freetype
            harfbuzz
            libGL
            libx11
            sqlite
          ];

          dontConfigure = true;
          env = {
            DIRI_BUILD_TAG = "g${self.shortRev or self.dirtyShortRev or "local"}";
            # Odin links the app's C code as -L/ -l:/build/..., and the linker
            # wrapper drops -L/ as impure.
            NIX_ENFORCE_PURITY = 0;
          };
          buildPhase = ''
            runHook preBuild
            ./build_linux.sh --release
            runHook postBuild
          '';

          # Match scripts/package_linux.sh. The app looks for host/ and cua/
          # next to its executable.
          installPhase = ''
            runHook preInstall
            install -Dm755 build/linux/diri-odin $out/lib/diri/diri-odin
            cp -r ${hostHelpers} $out/lib/diri/host
            install -Dm755 build/linux/cua/diri-cua $out/lib/diri/cua/diri-cua
            cp -r build/linux/cua/browser-extension $out/lib/diri/cua/
            install -Dm644 -t $out/lib/diri/licenses ../LICENSE ../NOTICE ../docs/third-party/*.txt
            install -Dm644 -t $out/share/applications packaging/linux/diri.desktop
            for s in 16 32 48 64 128 256 512; do
              d=$out/share/icons/hicolor/''${s}x$s/apps
              mkdir -p $d
              magick assets/icon.png -resize ''${s}x$s $d/diri.png
            done
            # What the app runs by name. Last on PATH, so the user's own come first.
            makeBinaryWrapper $out/lib/diri/diri-odin $out/bin/diri \
              --suffix PATH : ${
                lib.makeBinPath [
                  curl
                  ffmpeg-headless # videos in a chat
                  git
                  gnutar
                  gsettings
                  libnotify
                  xdg-utils
                  zenity
                ]
              }
            runHook postInstall
          '';

          # build_linux.sh strips the app; the helpers must stay as they are.
          dontStrip = true;

          # Opened with dlopen, for HTTP requests (webhooks and MCP servers). A
          # RUNPATH rather than LD_LIBRARY_PATH, which every terminal the app
          # starts would inherit.
          postFixup = ''
            # Source locations name Odin's library, and with it a whole clang.
            remove-references-to -t ${odin} $out/lib/diri/diri-odin
            remove-references-to -t ${odin} $out/lib/diri/cua/diri-cua
            patchelf --add-rpath ${lib.makeLibraryPath [ curl ]} $out/lib/diri/diri-odin
            # Install the unpatched SSH helpers after fixup to preserve their hashes.
            install -m755 -t $out/lib/diri/cua ${cuaHelpers}/diri-cua-linux-*
            install -m644 ${cuaHelpers}/manifest.tsv $out/lib/diri/cua/manifest.tsv
          '';

          disallowedReferences = [ odin ];

          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            scripts/helper_manifest.sh check $out/lib/diri/host $out/lib/diri/cua
            HOME=$(mktemp -d)
            XDG_RUNTIME_DIR=$(mktemp -d)
            export HOME XDG_RUNTIME_DIR
            unset DISPLAY WAYLAND_DISPLAY
            $out/bin/diri --handoff-caps
            test -f $out/lib/diri/cua/browser-extension/manifest.json
            ${cuaPython}/bin/python3 -c "import gi; gi.require_version('Atspi', '2.0'); from gi.repository import Atspi, Gio"
            ${lib.getExe cuaTesseract} --list-langs | grep -Fx eng
            $out/lib/diri/cua/diri-cua --version
            $out/lib/diri/cua/diri-cua call check_permissions '{}'
            runHook postInstallCheck
          '';

          passthru = { inherit hostHelpers; };

          meta = {
            description = "Run and watch coding agents";
            homepage = "https://diri.sh";
            license = lib.licenses.agpl3Only;
            mainProgram = "diri";
            platforms = [ system ];
          };
        };
    in
    {
      overlays.default = final: _prev: { diri = final.callPackage diri { }; };

      packages.${system} = {
        diri = pkgs.callPackage diri { };
        default = self.packages.${system}.diri;
      };

      # For ./build_linux.sh, with or without --test, and host/build.sh.
      devShells.${system}.default = pkgs.mkShell.override { stdenv = pkgs.clangStdenv; } {
        inputsFrom = [ self.packages.${system}.diri ];
        packages = with pkgs; [
          perl
          python3
          zig_0_17
        ];
        # libcurl for the dlopen, as in the package.
        env.NIX_LDFLAGS = "-rpath ${lib.makeLibraryPath [ pkgs.curl ]}";
      };
    };
}
