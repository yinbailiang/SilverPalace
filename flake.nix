{
  description = "Silver Palace (白银之城) - reproducible DW-Proton Wine environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # DW-Proton 作为非 flake 输入：
    # - 内容哈希由 flake.lock 的 narHash 锁定，无需手写 SRI
    # - 更新：修改 URL 后执行 nix flake lock --update-input dwprotonSrc
    dwprotonSrc = {
      url = "https://github.com/dawn-winery/dwproton-mirror/releases/download/dwproton-11.0-18/dwproton-11.0-18-x86_64.tar.xz";
      flake = false;
    };

    # 启动器安装包（非 flake 输入）：哈希由 flake.lock 锁定
    silverPalaceInstaller = {
      url = "https://a3f9k2xq.leyuansu.com/lch/a176/f13f47549ade6efa/6OsYZGBL/SilverPalace_1.2.8_2416.exe";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, dwprotonSrc, silverPalaceInstaller, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # 仅用于目录名与 init 标记；升级时与上面 URL 同步修改
      dwprotonVersion = "11.0-18";

      dwproton = pkgs.stdenvNoCC.mkDerivation {
        pname = "dwproton";
        version = dwprotonVersion;
        src = dwprotonSrc;
        nativeBuildInputs = [ pkgs.xz ];
        dontStrip = true;
        dontPatchELF = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out"
          cp -a . "$out/"
          runHook postInstall
        '';
      };

      fonts = pkgs.wqy_zenhei;
      # steam-run-free = 与 steam-run 相同的 FHS 环境，但不包含 Steam 本体
      steamRun = "${pkgs.steam-run-free}/bin/steam-run";

      # 运行时定位项目根目录：优先环境变量，其次当前目录，最后默认位置。
      # 所有可变数据（prefix、游戏）都在 store 之外，因此可重定位。
      resolveRoot = ''
        ROOT="''${SILVERPALACE_ROOT:-}"
        if [ -z "$ROOT" ]; then
          if [ -f "$PWD/flake.nix" ] && [ -d "$PWD/silver_palace" ]; then
            ROOT="$PWD"
          else
            ROOT="$HOME/Desktop/SilverPalace"
          fi
        fi
        PREFIX="$ROOT/prefix"
      '';

      init = pkgs.writeShellScriptBin "silverpalace-init" ''
        set -euo pipefail
        ${resolveRoot}
        DW="${dwproton}"
        FONTS="${fonts}"
        MARKER="$PREFIX/.silverpalace-env"
        VERSION="dwproton-${dwprotonVersion}-r3"

        NEED_INIT=0
        if [ ! -f "$MARKER" ] || [ "$(cat "$MARKER")" != "$DW|$VERSION" ]; then
          NEED_INIT=1
        fi
        if [ "$NEED_INIT" = 1 ]; then
          chmod -R u+w "$PREFIX" 2>/dev/null || true
        fi

        if [ ! -f "$PREFIX/system.reg" ]; then
          echo "[init] 创建 prefix: $PREFIX"
          mkdir -p "$PREFIX"
          cp -a "$DW/files/share/default_pfx/." "$PREFIX/"
          chmod -R u+w "$PREFIX"
        fi

        echo "[init] 修正 Wine 符号链接..."
        find "$PREFIX" -type l ! -path "$PREFIX/dosdevices/*" -print0 | while IFS= read -r -d "" link; do
          target="$(readlink "$link" || true)"
          case "$target" in
            /*) continue ;;
          esac
          rel="''${link#"$PREFIX"/}"
          orig="$DW/files/share/default_pfx/$(dirname "$rel")"
          resolved="$(realpath -m "$orig/$target" 2>/dev/null || true)"
          case "$resolved" in
            "$DW"/*)
              if [ -e "$resolved" ]; then
                ln -sfn "$resolved" "$link"
              fi
              ;;
          esac
        done

        mkdir -p "$PREFIX/dosdevices"
        ln -sfn ../drive_c "$PREFIX/dosdevices/c:"
        ln -sfn / "$PREFIX/dosdevices/z:"

        if [ "$NEED_INIT" = 1 ]; then
          echo "[init] 初始化 Wine prefix（首次运行较慢）..."
          if ! WINEPREFIX="$PREFIX" ${steamRun} "$DW/files/bin/wine" wineboot -u; then
            echo "[init] wineboot 失败" >&2
            exit 1
          fi
          printf "%s" "$DW|$VERSION" > "$MARKER"
        fi

        echo "[init] 安装中文字体..."
        FONTDIR="$PREFIX/drive_c/windows/Fonts"
        mkdir -p "$FONTDIR"
        find "$FONTS/share/fonts" -type f \
          \( -iname "*.ttf" -o -iname "*.ttc" -o -iname "*.otf" \) \
          -exec cp -n {} "$FONTDIR/" \; 2>/dev/null || true

        echo "[init] 配置图形层（SILVERPALACE_DXVK=''${SILVERPALACE_DXVK:-0}）..."
        use_dxvk="''${SILVERPALACE_DXVK:-0}"
        set_graphics_dll() {
          dst="$1"; src="$2"
          if [ "$use_dxvk" = "1" ]; then
            [ -f "$src" ] || return 0
            if [ -f "$dst" ] && cmp -s "$src" "$dst"; then return 0; fi
            rm -f "$dst"
            cp -f "$src" "$dst"
          else
            if [ -f "$src" ]; then
              ln -sfn "$src" "$dst"
            else
              rm -f "$dst"
            fi
          fi
        }
        for spec in "system32 x86_64-windows" "syswow64 i386-windows"; do
          set -- $spec
          win="$1"; pe="$2"
          dst_dir="$PREFIX/drive_c/windows/$win"
          if [ "$use_dxvk" = "1" ]; then
            for f in d3d11 d3d10core d3d9 dxgi; do
              set_graphics_dll "$dst_dir/$f.dll" "$DW/files/lib/wine/dxvk/$pe/$f.dll"
            done
            for f in d3d12 d3d12core; do
              set_graphics_dll "$dst_dir/$f.dll" "$DW/files/lib/wine/vkd3d-proton/$pe/$f.dll"
            done
          else
            for f in d3d11 d3d10core d3d9 dxgi d3d12 d3d12core; do
              set_graphics_dll "$dst_dir/$f.dll" "$DW/files/lib/wine/$pe/$f.dll"
            done
          fi
        done

        echo "[init] 链接游戏本体..."
        GAME="$ROOT/silver_palace"
        LINK="$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN/Silver Palace"
        mkdir -p "$(dirname "$LINK")"
        if [ -d "$GAME" ] && { [ -L "$LINK" ] || [ ! -e "$LINK" ]; }; then
          ln -sfn "$GAME" "$LINK"
        fi

        echo "[init] 完成: prefix=$PREFIX"
      '';

      # 预解压资源包，规避游戏内解压器在 Wine 下报错 108。
      # 输入为 capture/ 下硬链接捕获的 *.zip.temp（按 <pack> 归组，取最大者）。
      # 只补齐空/缺失的目标目录，绝不覆盖已有内容；UrgentPatch 由游戏自行应用，跳过。
      extract = pkgs.writeShellScriptBin "silverpalace-extract" ''
        set -euo pipefail
        ${resolveRoot}
        PAKS="$ROOT/silver_palace/SilverPalace/Saved/PersistentDownloadDir/Paks"
        CAPTURE="$ROOT/capture"

        if [ ! -d "$CAPTURE" ]; then
          echo "[extract] 未找到 $CAPTURE，跳过"
          exit 0
        fi
        mkdir -p "$PAKS"
        shopt -s nullglob

        declare -A BEST SZ
        for f in "$CAPTURE"/*; do
          [ -f "$f" ] || continue
          b="''${f##*/}"
          if [[ "$b" =~ ^[0-9]+-(.+)$ ]]; then
            n="''${BASH_REMATCH[1]}"
          else
            n="$b"
          fi
          p="''${n%.zip.temp}"
          p="''${p%.zip}"
          case "$p" in
            *UrgentPatch*) continue ;;
          esac
          s=$(stat -c%s "$f")
          [ "$s" -gt 0 ] || continue
          if [ -z "''${BEST[$p]:-}" ] || [ "$s" -gt "''${SZ[$p]}" ]; then
            BEST[$p]="$f"
            SZ[$p]="$s"
          fi
        done

        total=0; extracted=0; skipped=0; failed=0
        for p in "''${!BEST[@]}"; do
          total=$((total + 1))
          target="$PAKS/$p"
          if [ -d "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
            skipped=$((skipped + 1))
            continue
          fi
          mkdir -p "$target"
          echo "[extract] $p"
          if ${pkgs.p7zip}/bin/7z x -y -o"$target" "''${BEST[$p]}" >/dev/null; then
            extracted=$((extracted + 1))
          else
            failed=$((failed + 1))
            echo "[extract] 失败: $p" >&2
          fi
        done
        echo "[extract] 完成: 解压 $extracted, 跳过 $skipped, 失败 $failed (共 $total)"
        [ "$failed" -eq 0 ]
      '';

      run = pkgs.writeShellScriptBin "silverpalace" ''
        set -euo pipefail
        ${resolveRoot}
        "${init}/bin/silverpalace-init"

        "${extract}/bin/silverpalace-extract" || echo "[run] 资源预解压未完成，继续启动" >&2

        LAUNCHER="$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN/Launcher.exe"
        if [ ! -f "$LAUNCHER" ]; then
          echo "未找到启动器: $LAUNCHER" >&2
          echo "请先运行: nix run .#install" >&2
          exit 1
        fi

        export WINEPREFIX="$PREFIX"
        if [ "''${SILVERPALACE_DXVK:-0}" = "1" ]; then
          export WINEDLLOVERRIDES="d3d11,d3d10core,d3d9,dxgi,d3d12,d3d12core=n"
        fi
        export WINEESYNC=1
        export WINEFSYNC=1

        exec ${steamRun} "${dwproton}/files/bin/wine" "$LAUNCHER" "$@"
      '';

      install = pkgs.writeShellScriptBin "silverpalace-install" ''
        set -euo pipefail
        ${resolveRoot}
        "${init}/bin/silverpalace-init"

        default_installer="${silverPalaceInstaller}"
        INSTALLER="''${1:-''${SILVERPALACE_INSTALLER:-$default_installer}}"
        if [ -z "$INSTALLER" ] || [ ! -f "$INSTALLER" ]; then
          INSTALLER=""
          for candidate in "$ROOT"/binarys/*.exe; do
            if [ -f "$candidate" ]; then
              INSTALLER="$candidate"
              break
            fi
          done
        fi
        if [ -z "$INSTALLER" ]; then
          echo "用法: nix run .#install -- /path/to/installer.exe" >&2
          echo "或设置 SILVERPALACE_INSTALLER，或把安装包放到 $ROOT/binarys/ 下" >&2
          exit 1
        fi

        export WINEPREFIX="$PREFIX"
        echo "运行安装器: $INSTALLER"
        ${steamRun} "${dwproton}/files/bin/wine" "$INSTALLER"

        # 若安装器只创建了空目录，删掉让 init 建立符号链接
        LINK="$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN/Silver Palace"
        if [ -d "$LINK" ] && [ ! -L "$LINK" ] && [ -z "$(ls -A "$LINK")" ]; then
          rmdir "$LINK"
        fi
        "${init}/bin/silverpalace-init"
      '';
    in
    {
      packages.${system} = {
        default = run;
        init = init;
        install = install;
        extract = extract;
      };

      apps.${system} = {
        default = {
          type = "app";
          program = "${run}/bin/silverpalace";
        };
        init = {
          type = "app";
          program = "${init}/bin/silverpalace-init";
        };
        install = {
          type = "app";
          program = "${install}/bin/silverpalace-install";
        };
        extract = {
          type = "app";
          program = "${extract}/bin/silverpalace-extract";
        };
      };
    };
}
