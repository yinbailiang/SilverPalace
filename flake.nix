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
        VERSION="dwproton-${dwprotonVersion}-r4"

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

        echo "[init] 映射游戏盘符 D: -> $ROOT ..."
        # 旧的 C: 游戏目录是指向 $ROOT 的符号链接，SDK 的路径安全检查会拒绝
        # 在链接下方解压（游戏内报错 108）。改用独立盘符，Win32 侧看到的是真实目录。
        LINK="$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN/Silver Palace"
        if [ -L "$LINK" ]; then
          rm -f "$LINK"
        fi
        mkdir -p "$PREFIX/dosdevices"
        ln -sfn "$ROOT" "$PREFIX/dosdevices/d:"

        echo "[init] 将启动器游戏路径指向 D:/silver_palace ..."
        rewrite_game_path() {
          conf="$1"
          [ -f "$conf" ] || return 0
          first="$(head -n 1 "$conf")"
          case "$first" in
            *'"SilverPalacerPath":"D:/silver_palace"'*) return 0 ;;
          esac
          new="$(printf '%s' "$first" | sed -E 's#"SilverPalacerPath":"[^"]*"#"SilverPalacerPath":"D:/silver_palace"#')"
          [ "$new" != "$first" ] || return 0
          hash="$(printf '%s' "$new" | sha256sum | cut -d' ' -f1)"
          second="$(sed -n '2p' "$conf")"
          if printf '%s' "$second" | grep -Eq '^[0-9a-f]{64}$'; then
            { printf '%s\n%s\n' "$new" "$hash"; tail -n +3 "$conf"; } > "$conf.new"
          else
            { printf '%s\n%s\n' "$new" "$hash"; tail -n +2 "$conf"; } > "$conf.new"
          fi
          mv "$conf.new" "$conf"
        }
        for conf in "$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN"/*/app.conf.dat; do
          rewrite_game_path "$conf"
        done
        for conf in "$PREFIX/drive_c/users"/*/AppData/Roaming/SilverPalaceLauncherCN/game_install_binding.conf.dat; do
          rewrite_game_path "$conf"
        done

        echo "[init] 完成: prefix=$PREFIX"
      '';

      run = pkgs.writeShellScriptBin "silverpalace" ''
        set -euo pipefail
        ${resolveRoot}
        "${init}/bin/silverpalace-init"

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
          for candidate in "$ROOT"/binaries/*.exe; do
            if [ -f "$candidate" ]; then
              INSTALLER="$candidate"
              break
            fi
          done
        fi
        if [ -z "$INSTALLER" ]; then
          echo "用法: nix run .#install -- /path/to/installer.exe" >&2
          echo "或设置 SILVERPALACE_INSTALLER，或把安装包放到 $ROOT/binaries/ 下" >&2
          exit 1
        fi

        export WINEPREFIX="$PREFIX"
        echo "运行安装器: $INSTALLER"
        ${steamRun} "${dwproton}/files/bin/wine" "$INSTALLER"

        # 若安装器只创建了空目录，删掉；游戏本体通过 D: 盘符访问。
        LINK="$PREFIX/drive_c/Program Files/SilverPalaceLauncherCN/Silver Palace"
        if [ -d "$LINK" ] && [ ! -L "$LINK" ] && [ -z "$(ls -A "$LINK")" ]; then
          rmdir "$LINK"
        fi
        "${init}/bin/silverpalace-init"
      '';

      # 自动提取 HeSDK 日志密钥并解密（密钥从二进制扫描，附带内置兜底）。
      logs = pkgs.writeShellApplication {
        name = "silverpalace-logs";
        runtimeInputs = [ pkgs.python3 pkgs.openssl ];
        text = ''
          exec python3 ${./tools/sp-logs.py} "$@"
        '';
      };
    in
    {
      packages.${system} = {
        default = run;
        init = init;
        install = install;
        logs = logs;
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
        logs = {
          type = "app";
          program = "${logs}/bin/silverpalace-logs";
        };
      };
    };
}
