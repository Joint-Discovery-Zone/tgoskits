# dsh-start.ps1 — Windows 包装脚本
# 把 dsh-start.sh 转发给 WSL 或 Git Bash 执行（QEMU/内核构建需要 Linux 环境）。
# 用法:  .\dsh-start.ps1 [--no-build] [--check] [--help] ...
# 说明:  本脚本不实现启动逻辑，只负责在 Windows 上找到 bash 并原样转发参数。
#        前置条件与 FAQ 见 QUICKSTART.md。
#Requires -Version 5.0
[CmdletBinding()]
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$target = Join-Path $scriptDir 'dsh-start.sh'
if (-not (Test-Path $target)) {
    Write-Host "FATAL: 找不到 dsh-start.sh（期望与本脚本同目录）：$target"
    Write-Host "  修复：把 dsh-start.ps1 和 dsh-start.sh 放在同一目录（仓库根）。"
    exit 1
}

# 把参数逐个用单引号包起来转给 bash（参数里若有单引号则按 POSIX 规则转义）
function Quote-Arg([string]$s) { return "'" + ($s -replace "'", "'\''") + "'" }
$argline = (@($Rest) | ForEach-Object { Quote-Arg $_ }) -join ' '

# 1) 优先 WSL：先确认 wsl 真能跑命令、wslpath 输出像 POSIX 绝对路径、目标文件真的存在，
#    三项都过才走 WSL；否则落到 Git Bash 分支（避免把 wsl 报错文本当成路径）。
$wsl = Get-Command wsl.exe -ErrorAction SilentlyContinue
$wslDir = ''
if ($wsl) {
    & $wsl.Source -e true *> $null
    if ($LASTEXITCODE -eq 0) {
        $raw = ((& $wsl.Source wslpath -a $scriptDir 2>$null) | Out-String).Trim()
        if ($raw -like '/*' -and $raw -notmatch '\\') {
            & $wsl.Source test -f "$raw/dsh-start.sh" *> $null
            if ($LASTEXITCODE -eq 0) { $wslDir = $raw }
        }
    }
}
if ($wslDir) {
    Write-Host "==> 通过 WSL 运行: bash $wslDir/dsh-start.sh $argline"
    & $wsl.Source bash -lc "cd '$wslDir' && bash dsh-start.sh $argline"
    exit $LASTEXITCODE
}
if ($wsl) {
    Write-Host "WSL 不可用（未安装发行版、被禁用或路径转换失败），继续尝试 Git Bash..."
}

# 2) Git Bash / MSYS2 常见安装位置
$candidates = @(
    "$env:ProgramFiles\Git\bin\bash.exe",
    "${env:ProgramFiles(x86)}\Git\bin\bash.exe",
    "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe",
    "C:\msys64\usr\bin\bash.exe"
)
$bash = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $bash) {
    $cmd = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($cmd) { $bash = $cmd.Source }
}
if ($bash) {
    Write-Host "==> 通过 bash 运行: $bash dsh-start.sh $argline"
    Push-Location $scriptDir
    try {
        & $bash -lc "bash dsh-start.sh $argline"
        exit $LASTEXITCODE
    } finally {
        Pop-Location
    }
}

# 3) 都没有：打印安装指引
Write-Host @"
FATAL: 未找到可运行 bash 的环境（WSL / Git Bash / MSYS2 都没有）。
dsh-start.sh 需要 Linux 环境（QEMU + e2fsprogs），Windows 不能直接执行。修复（三选一）：
  1) 安装 WSL:      wsl --install        （重启后重新运行本脚本）
  2) 安装 Git Bash: https://git-scm.com/download/win
  3) （推荐）直接 ssh 到开发容器，在容器里执行: bash dsh-start.sh
前置条件、FAQ 与排障见 QUICKSTART.md。
"@
exit 1
