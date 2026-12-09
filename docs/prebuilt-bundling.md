# 预构建二进制依赖打包与路径修正（全平台）

目标

- 为 Node 原生扩展生成可直接分发的预构建（prebuilds），并随包携带必要的运行库，做到“开箱即用”。
- 采用成熟的现成工具（dylibbundler、patchelf、objdump/ldd），在 CI 中自动完成依赖复制与加载路径修正，尽量减少自定义脚本。
- 避免把系统自带的基础库（如 macOS 的系统框架、Linux 的 glibc）打包进来，保持包体和合规性。

目录结构

- 预构建产物放在 `prebuilds/<platform>-<arch>/` 下：
  - **所有平台统一**：将三方运行库与 `.node` 文件放在同级目录，通过 `@loader_path/`（macOS）、`$ORIGIN`（Linux）或默认加载器（Windows）加载。
  - 这样可以避免嵌套路径问题，简化配置，三平台保持一致。

通用原则

- 只随包携带非系统库：
  - 常见需要携带：`libfftw3f(.threads)`、`libgfortran`、`libquadmath`、（Linux 上可选）`libstdc++`、`libgcc_s`。
  - 不携带：macOS 系统框架（如 Accelerate）、Linux glibc、Windows 系统 DLL。
- 加载路径改写：
  - macOS：改为 `@loader_path/<name>.dylib`（同级目录）。
  - Linux：设置（或覆盖）RPATH/RUNPATH 为 `$ORIGIN`（同级目录）。
  - Windows：无需 rpath，DLL 与 `.node` 同级即可被加载器找到。
- 验证：在 CI 中使用 `otool -L`（macOS）、`ldd`（Linux）、`objdump -p`（Windows）输出检查结果，确保无绝对路径残留且依赖可解析。
- Linux 预构建必须原生不要求 executable stack。Fortran callback 结构不得依赖 gfortran stack trampoline；下游不应通过清理 ELF `PT_GNU_STACK` 标记来掩盖源码问题。

平台做法与所用工具

1) macOS（静态链接，最低 macOS 14.0）

- 支持基线：发布的 macOS 预构建最低支持 macOS 14.0（`MACOS_DEPLOYMENT_TARGET`），arm64 与 x64 相同。
- 不链接 Homebrew 的任何库。Homebrew bottle 按 runner 自身的系统版本编译（当前 arm64 runner 为 macOS 26），链接进来就会把最低版本抬到 26。
- 依赖来源由 `scripts/macos-build-deps.sh` 准备（CI 与本地共用，下载均校验 sha256）：
  - gfortran：R 项目的 macOS 工具链（`R-macos/gcc-14-branch`，运行时面向 macOS 11）。直接使用 `<triple>-gfortran`，不需要安装到 `/opt/gfortran`。
  - FFTW：从源码编译为静态库，单精度、线程、Fortran 接口（wsjtx 调用 `sfftw_*`）。
- 链接方式：FFTW、`libgfortran`、`libquadmath`、`libgcc` 全部静态链接进 `libwsjtx_core.dylib`；预构建只有 `wsjtx_lib_nodejs.node` 与 `libwsjtx_core.dylib` 两个文件，rpath 只有 `@loader_path`。
- 构建期防护：
  - `libwsjtx_core` 不使用 cmake-js 的 `-undefined dynamic_lookup`，缺失符号在链接时失败，而不是在首次解码时崩溃。
  - 链接日志出现 `was built for newer macOS version` 即失败：静态库里的旧目标文件会让产物的 minos 标记低于它实际需要的版本。
  - `scripts/check-macos-prebuild.sh` 检查每个 Mach-O 的 minos 不高于目标版本，且只依赖系统库或同目录文件。
- 本地开发可以继续用 `brew install cmake fftw boost gcc pkg-config` 构建（Homebrew 也提供静态库），但这样的产物只适用于本机，不能用于发布。

2) Linux（使用 `patchelf` + `ldd`）

- 构建基线：Linux prebuild 必须在 Debian 12 / Bookworm（glibc 2.36）容器内构建，不能直接使用 `ubuntu-latest` 或 Debian 13/Trixie 作为发布构建环境。
  - 目标是继续支持 Debian 12 / Bookworm 及其派生系统。
  - arm64 产物不得依赖 `libmvec.so.1`；Debian 12 arm64 不提供该库。
  - Linux 产物不得引用高于 `GLIBC_2.36` 的 glibc 符号。
- 依赖：`apt-get install -y patchelf`（以及 `ldd`）
- 复制依赖：用 `ldd` 列出 `.node` 和 `libwsjtx_core.so` 的依赖，筛选并复制目标库到与 `.node` 同级目录：
  - 包括 `libfftw3f*`、`libgfortran*`、`libquadmath*`、`libgcc_s*`（可酌情包含 `libstdc++*`）。
  - 排除 glibc（`libc`, `libm`, `libpthread`, `ld-linux` 等）。
- 设置 RPATH：
```
patchelf --set-rpath '$ORIGIN' prebuilds/linux-*/wsjtx_lib_nodejs.node
```
- 对 `prebuilds/linux-*` 目录内所有随包发布的 `.so` / `.so.*` 也设置 `$ORIGIN`。Linux `RUNPATH` 不会传递给间接依赖，`libgfortran.so.5` 这类库必须能从同目录解析自己的 `libquadmath.so.0` 等子依赖。
- 验证：
```
ldd prebuilds/linux-*/wsjtx_lib_nodejs.node | grep -v 'linux-vdso\|ld-linux\|libc\|libm\|libpthread\|libdl'
ldd prebuilds/linux-*/libwsjtx_core.so | grep -v 'linux-vdso\|ld-linux\|libc\|libm\|libpthread\|libdl'
readelf -W -l prebuilds/linux-*/wsjtx_lib_nodejs.node | grep GNU_STACK
readelf -W -l prebuilds/linux-*/libwsjtx_core.so | grep GNU_STACK
node scripts/check-linux-prebuild-compat.mjs prebuilds/linux-x64 prebuilds/linux-arm64
```
应无 "not found"，关键库解析到同目录；`GNU_STACK` flags 不得包含 `E`；兼容性检查不得出现 `libmvec.so.1` arm64 依赖或高于 `GLIBC_2.36` 的符号。

3) Windows（MinGW/MSYS2 工具链）

- 列出依赖：`objdump -p build/Release/wsjtx_lib_nodejs.node | grep "DLL Name"`
- 复制到与 `.node` 同级目录（Windows 加载器不搜索子目录）：
  - 常见 DLL：`libfftw3f-3.dll`, `libfftw3f_threads-3.dll`, `libgfortran-5.dll`, `libgcc_s_seh-1.dll`, `libstdc++-6.dll`, `libwinpthread-1.dll`。
- 验证：运行 `npm test` 或在 CI 中尝试直接 `require()` 加载。

CI 集成（简化、可重复）

- **所有平台统一方案**：将依赖库与 `.node` 文件放在同级目录
- macOS：用 `dylibbundler` 自动复制并改写到 `prebuilds/darwin-*/`；输出 `otool -L` 结果到日志。
- macOS：`dylibbundler` 后清理重复 `LC_RPATH` 并重新 ad-hoc codesign，避免下游 Electron/App 打包时再次遇到重复 rpath 或签名失效问题。
- Linux：安装 `patchelf`；复制 `.node` 与 `libwsjtx_core.so` 经 `ldd` 识别出的目标库到 `prebuilds/linux-*/` 并 `patchelf --set-rpath '$ORIGIN'`；输出 `ldd` 结果。
- Linux：发布构建必须通过 `node:22-bookworm` 容器完成，即使 GitHub runner 本身是较新的 Ubuntu。
- Windows：用 `objdump` 枚举 DLL 并从 MinGW 目录复制到与 `.node` 同级；输出依赖列表。

发布前校验

- 生成 `prebuilds/*/` 后：
  - macOS：`otool -L` 检查路径应为 `@loader_path/<lib>.dylib`（同级目录）。
  - Linux：`ldd` 无 "not found"，并且关键库解析到同目录；`readelf -W -l` 检查 `.node` 与 `libwsjtx_core.so` 的 `GNU_STACK` 不含 execute flag。
  - Windows：`objdump -p` 的 DLL 在同级目录存在。

注意事项

- macOS 改写依赖会使原签名失效，dylibbundler 会进行 ad-hoc 签名；若集成到 Electron/App，需对最终产物统一签名/公证。
- Linux 不要尝试捆绑或静态链接 glibc；可考虑 `-static-libstdc++ -static-libgcc` 减少 .so 数量。
- Linux 不要发布需要 `GLIBC_TUNABLES=glibc.rtld.execstack=2` 的产物；如果 `readelf` 发现 `GNU_STACK` 含 `E`，应回到 Fortran 源码查找 internal procedure callback / trampoline，而不是对产物做 post-build patch。
- **所有平台统一采用同级目录方案**，避免嵌套路径导致的 `@loader_path/native/native/` 等问题（详见下方"常见陷阱"）。

## 常见陷阱与解决方案

### ⚠️ 陷阱1: dylibbundler 修改了错误的文件

**问题描述**:
在 GitHub Actions 或 CI 环境中，可能出现以下情况：
1. 日志显示 `otool -L build/Release/wsjtx_lib_nodejs.node` 的依赖路径已正确修改为 `@loader_path/xxx.dylib`
2. 但下载到本地的 `prebuilds/darwin-arm64/wsjtx_lib_nodejs.node` 仍然是绝对路径（如 `/opt/homebrew/...`）

**根本原因**:
构建脚本的执行顺序错误：
```bash
# ❌ 错误的顺序
cp build/Release/wsjtx_lib_nodejs.node "$TARGET_DIR/"  # 先复制
NODE_FILE="build/Release/wsjtx_lib_nodejs.node"         # 指向原始文件
dylibbundler -x "$NODE_FILE" ...                        # 修改的是原始文件
# 结果: prebuilds/ 中的文件是修改前复制的,从未被 dylibbundler 处理过!
```

**解决方案**:
确保 `dylibbundler` 处理的是**最终要打包的文件**：
```bash
# ✅ 正确的顺序
cp build/Release/wsjtx_lib_nodejs.node "$TARGET_DIR/"  # 先复制
NODE_FILE="$TARGET_DIR/wsjtx_lib_nodejs.node"          # 指向目标文件
dylibbundler -x "$NODE_FILE" ...                        # 修改目标文件
# 结果: prebuilds/ 中的文件就是被 dylibbundler 处理过的!
```

**验证方法**:
```bash
# 在 CI 日志中,应该看到处理的是 prebuilds/ 中的文件
echo "Processing: $NODE_FILE"  # 应该输出 prebuilds/darwin-arm64/wsjtx_lib_nodejs.node

# 验证时检查的也应该是 prebuilds/ 中的文件
otool -L "$NODE_FILE"  # 而不是 build/Release/wsjtx_lib_nodejs.node
```

### ⚠️ 陷阱2: 嵌套子目录导致的路径解析错误

**问题描述**:
在 Electron 应用中加载模块时报错：
```
Error: dlopen(...): Library not loaded: @loader_path/native/libfftw3f.3.dylib
Referenced from: .../native/libfftw3f_threads.3.dylib
Reason: tried: '.../native/native/libfftw3f.3.dylib' (no such file)
```

**根本原因**:
使用 `native/` 子目录时，dylib 之间的依赖路径解析出现嵌套：

```
目录结构:
prebuilds/darwin-arm64/
├── wsjtx_lib_nodejs.node
└── native/
    ├── libfftw3f.3.dylib
    └── libfftw3f_threads.3.dylib

libfftw3f_threads.3.dylib 的依赖:
  @loader_path/native/libfftw3f.3.dylib

解析过程:
  @loader_path = native/ (libfftw3f_threads.3.dylib 所在目录)
  @loader_path/native/libfftw3f.3.dylib = native/native/libfftw3f.3.dylib ❌
```

这是因为 `dylibbundler` 在处理时：
- 修改 `.node` 文件的依赖 → `@loader_path/native/xxx.dylib` ✅ 正确
- 修改 `native/` 目录下的 dylib 依赖 → **也是** `@loader_path/native/xxx.dylib` ❌ 错误!

但当 dylib **自己在 native/ 目录**时，`@loader_path` 就是 `native/` 本身，再加上 `/native/` 就变成了 `native/native/`。

**解决方案**:
**不使用子目录**，将所有 dylib 与 `.node` 文件放在同级目录：

```bash
# macOS
dylibbundler -x "$TARGET_DIR/wsjtx_lib_nodejs.node" \
             -d "$TARGET_DIR" \              # 同级目录
             -p "@loader_path/" \            # 不加 native/
             -s /opt/homebrew/opt/fftw/lib \
             -b

# Linux
patchelf --set-rpath '$ORIGIN' "$TARGET_DIR/wsjtx_lib_nodejs.node"  # 不加 /native
```

这样所有依赖都是 `@loader_path/xxx.dylib`，解析到同目录，简单清晰。

参考命令均已集成到 GitHub Actions，避免自定义脚本堆叠；特殊场景请在本机按上述工具命令单步调试验证。
