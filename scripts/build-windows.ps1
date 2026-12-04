# Windows 构建：仓颉 1.2.x + 静态 stdx + `--static`，产物自包含（exe 旁不需要运行时 DLL）。
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1
#   powershell ... -File scripts\build-windows.ps1 -Clean          # 先 cjpm clean
#   powershell ... -File scripts\build-windows.ps1 -CjpmArgs test  # 透传给 cjpm
#
# 为什么是这套组合（每条都实测过，别再改回去）：
#
# 1) 编译器必须 1.2.x，不能用 1.1.x。1.1.3 的静态产物里 spawn 访问越界（0xC0000005），
#    最小复现：`let f = spawn { => 42 }; println(f.get())` 静态编译后直接崩；
#    动态链接正常。1.2.1 上静态、动态都正常 —— 是 1.1.x 的运行时缺陷，已在新版本修复。
#    atelier 的 run/tui 都要 spawn，所以 1.1.x 静态产物在 Windows 上是「能起、一对话就崩」。
#
# 2) stdx 与编译器同版本（1.2.1.1）。stdx 1.2.x 的 TLS 改走 Windows 证书存储
#    （CertOpenSystemStoreA 等），链接每个可执行产物都要 `-lcrypt32`。注意 cjpm 的
#    link-option 只传本仓产物，覆盖不到依赖包自带的 example（`cjpm build` 会连
#    依赖模块的包一起编，实测 28 个 example），所以根 cjpm.toml 的 mingw 段里除
#    link-option 外还写了 override-compile-option —— 少了它整次构建就死在 examples。
#
# 3) stdx 路径必须用 static/。dynamic/ 会把 libstdx.*.dll 拉进产物，这些 DLL 又依赖
#    libcangjie-std-*.dll —— 一个进程里两套运行时，实测症状是启动后满载空转、零输出、
#    不退出（不是崩溃，很难看出来）。
#
# 另外：依赖 pulldown4cj 的 pre-build 脚本调 `sh -c`（mkdir/ln 把 test/*.cj 硬链到
# src/tests/ 供 cjpm 发现测试），Windows 上没有 sh 会让整次构建失败
# （"The process cannot be started... The system cannot find the file specified"）。
# 这里借 Git 自带的 usr\bin，追加到 PATH 末尾，避免遮蔽 Windows 自带工具。

param(
    [string]   $CangjieHome = 'D:\Application\cjvs\store\1.2.1',
    [string]   $StdxPath    = 'D:\Application\cjvs\stdx\1.2.1.1\windows_x86_64_cjnative\static\stdx',
    [string]   $OpenSslDir  = 'C:\Program Files\OpenSSL-Win64\bin',
    [string]   $GitUsrBin   = 'C:\Program Files\Git\usr\bin',
    [string[]] $CjpmArgs    = @('build'),
    [int]      $Jobs        = 8,
    [switch]   $Clean
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$proj = Split-Path $PSScriptRoot -Parent
$bin  = Join-Path $proj 'target\release\bin'
$exe  = Join-Path $bin 'cli.app.exe'

function Fail($msg) { Write-Host "[build-windows] $msg" -ForegroundColor Red; exit 1 }

foreach ($p in @($CangjieHome, $StdxPath, $GitUsrBin)) {
    if (-not (Test-Path $p)) { Fail "路径不存在：$p" }
}
if (-not (Test-Path $OpenSslDir)) {
    Write-Host "[build-windows] 警告：没找到 OpenSSL（$OpenSslDir），TLS 相关用例可能跑不了" -ForegroundColor Yellow
}

$env:CANGJIE_HOME      = $CangjieHome
$env:CANGJIE_STDX_PATH = $StdxPath
# OpenSSL 3 在 Windows 上要显式指配置，否则 TLS 初始化可能失败
$sslCfg = Join-Path (Split-Path $OpenSslDir -Parent) 'openssl.cfg'
if (Test-Path $sslCfg) { $env:OPENSSL_CONF = $sslCfg }

$env:PATH = (@(
    (Join-Path $CangjieHome 'tools\lib')
    (Join-Path $CangjieHome 'tools\bin')
    (Join-Path $CangjieHome 'bin')
    (Join-Path $CangjieHome 'lib\windows_x86_64_cjnative')
    (Join-Path $CangjieHome 'runtime\lib\windows_x86_64_cjnative')
    $OpenSslDir
    (Join-Path $env:USERPROFILE '.cjpm\bin')
    $env:PATH
    $GitUsrBin
) -join ';')

# --- 版本闸门：1.1.x 的静态产物 spawn 崩，早点拦住比事后调试省事 ---
$cjcLine = (& cjc --version 2>&1 | Select-String 'Cangjie Compiler:').ToString()
if (-not ($cjcLine -match 'Cangjie Compiler:\s*(\d+)\.(\d+)\.(\d+)')) {
    Fail "读不到 cjc 版本：$cjcLine"
}
$major = [int]$Matches[1]; $minor = [int]$Matches[2]; $patch = [int]$Matches[3]
if ($major -lt 1 -or ($major -eq 1 -and $minor -lt 2)) {
    Fail ("cjc 版本过低：$major.$minor.$patch —— Windows 静态产物在 1.1.x 上 spawn 崩（0xC0000005），" +
          "请用 1.2.x（如 cjvs install 1.2.1）")
}
Write-Host "[build-windows] cjc $major.$minor.$patch / stdx $(Split-Path (Split-Path $StdxPath -Parent) -Leaf)"

Push-Location $proj
try {
    if ($Clean) {
        Write-Host '[build-windows] cjpm clean'
        & cjpm clean
        if ($LASTEXITCODE -ne 0) { Fail 'cjpm clean 失败' }
    }

    Write-Host "[build-windows] cjpm $($CjpmArgs -join ' ') -j $Jobs"
    & cjpm @CjpmArgs -j $Jobs
    if ($LASTEXITCODE -ne 0) { Fail "cjpm $($CjpmArgs -join ' ') 失败" }

    if (-not (Test-Path $exe)) { Fail "没有产物：$exe" }

    # --- 自检：静态链接是否真的生效（生效则不该依赖 libcangjie-runtime.dll）---
    $objdump = Join-Path $CangjieHome 'third_party\llvm\bin\llvm-objdump.exe'
    if (Test-Path $objdump) {
        $imports = (& $objdump -p $exe 2>&1 | Select-String 'DLL Name') -join "`n"
        if ($imports -match 'libcangjie-runtime\.dll') {
            Write-Host '[build-windows] 警告：产物仍依赖 libcangjie-runtime.dll（--static 没生效），' -ForegroundColor Yellow
            Write-Host '                运行前要把 runtime\lib\windows_x86_64_cjnative 下的 DLL 放到 exe 旁' -ForegroundColor Yellow
        } else {
            Write-Host '[build-windows] 链接形态：自包含（不依赖仓颉运行时 DLL）'
        }
    }

    $ver = & $exe --version 2>&1
    if ($LASTEXITCODE -ne 0) { Fail "产物起不来（exit=$LASTEXITCODE）" }
    Write-Host "[build-windows] 自检通过：$ver"
} finally {
    Pop-Location
}
