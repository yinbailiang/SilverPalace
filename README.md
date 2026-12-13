# Silver Palace on NixOS

《白银之城》的可复现 Wine 运行环境：DW-Proton + `steam-run` FHS + 独立盘符映射。

## 快速开始

```bash
# 启动（首次会自动初始化 prefix）
nix run .

# 只初始化 prefix
nix run .#init

# 安装启动器（默认用 binaries/ 下的安装包）
nix run .#install

# 解密 HeSDK 日志
nix run .#logs
nix run .#logs -- --tail 50
nix run .#logs -- --follow
```

可选环境变量：

- `SILVERPALACE_ROOT`：项目根目录（默认自动探测 `$PWD` 或 `~/Desktop/SilverPalace`）
- `SILVERPALACE_DXVK=1`：使用 DW-Proton 自带的 DXVK/VKD3D，而不是 Wine 内置 DLL
- `SILVERPALACE_INSTALLER`：指定安装器路径

## 目录

```
flake.nix                 运行环境与命令
tools/sp-logs.py          HeSDK 日志自动解密
binaries/                 启动器安装包（gitignore）
silver_palace/            游戏本体（gitignore）
prefix/                   Wine prefix（gitignore，可删除重建）
logs/                     解密后的日志（gitignore）
```

## 设计约束：游戏目录必须用盘符映射

**不要把游戏目录用符号链接塞进 `prefix/drive_c`。**

踩过的坑：HeSDK 的解压器会做路径安全检查，拒绝任何路径链中包含符号链接/reparse point 的目标，表现为游戏内解压失败：

```
Cannot create safe archive destination: C:/.../Silver Palace/SilverPalace/Saved/...
error code 108
```

Wine 会把 Linux 符号链接暴露成 reparse point，所以只要 `C:\...\Silver Palace` 是指向项目目录的链接，解压就必然失败。

当前方案：

- `init` 创建 `prefix/dosdevices/d:` → 项目根目录；
- 游戏路径为 `D:/silver_palace`，从 Win32 角度看整条路径都是真实目录；
- `dosdevices/d:` 本身是 Unix 符号链接，但它只是盘符根，不属于 Win32 路径组件，不会触发检查；
- `init` 会删除旧的 `C:\Program Files\SilverPalaceLauncherCN\Silver Palace` 链接；
- `init` 会把 `app.conf.dat` 和 `game_install_binding.conf.dat` 的 `SilverPalacerPath` 改写为 `D:/silver_palace`，并重算 SHA-256。

以后接新游戏时，优先用同样的盘符映射方案，不要用符号链接或目录硬链接镜像。
