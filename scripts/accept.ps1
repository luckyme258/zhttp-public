# 一键验收（框架仓）：编译 -> 单元测试 -> 框架服务端自证 -> 归档结果
# 产品（LikeBox）已拆到独立仓 luckyme258/likebox，本仓不再跑产品对拍。
# 用法（在 zhttp 根目录）：powershell -ExecutionPolicy Bypass -File scripts\accept.ps1
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root
$zig = if ($env:ZIG) { $env:ZIG } else { 'zig' }
$py  = if ($env:PYTHON) { $env:PYTHON } else { 'python' }
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$outDir = Join-Path $root 'bench\results'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$fail = @()

function Step([string]$name, [scriptblock]$body) {
    Write-Host "`n=== $name ==="
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $body
    $sw.Stop()
    Write-Host ("--- {0}: {1:N1}s" -f $name, $sw.Elapsed.TotalSeconds)
}

function StopSrv([string]$procName) {
    Stop-Process -Name $procName -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 250
}

Step '1/4 编译（ReleaseFast）' {
    StopSrv 'likebox'; StopSrv 'bench'; StopSrv 'ping'
    & $zig build "-Doptimize=ReleaseFast" 2>&1 | Select-String 'error' | ForEach-Object { $_.Line }
    if ($LASTEXITCODE -ne 0) { throw 'zig build 失败' }
}

Step '2/4 单元测试' {
    & $zig build test 2>&1 | Select-String 'error|FAIL'
    if ($LASTEXITCODE -ne 0) { throw 'zig build test 失败' }
}

Step '3/4 框架服务端自证（含 8 并发）' {
    $out = & $py bench\server_stats.py --out (Join-Path $outDir "server-$stamp.json") 2>&1
    if ($LASTEXITCODE -ne 0) {
        $script:fail += 'server_stats 未全绿'
        $out | Select-Object -Last 20
    } else {
        $out | Select-Object -Last 4
    }
}

Step '4/4 协议基线自证（Date / HEAD / 405 Allow / 304 / Range）' {
    $out = & $py bench\protocol_probe.py 2>&1
    if ($LASTEXITCODE -ne 0) {
        $script:fail += 'protocol_probe 未全绿'
        $out | Select-Object -Last 12
    } else {
        $out | Select-Object -Last 3
    }
}

StopSrv 'bench'

$verdict = [ordered]@{
    when   = $stamp
    result = if ($fail.Count -eq 0) { 'PASS' } else { 'FAIL' }
    failed = $fail
}
$verdict | ConvertTo-Json -Depth 4 | Tee-Object -FilePath (Join-Path $outDir "accept-$stamp.json")

if ($fail.Count -ne 0) {
    Write-Host "`n验收失败：$($fail -join '；')" -ForegroundColor Red
    exit 1
}
Write-Host "`n全部通过。结果在 bench\results\accept-$stamp.json" -ForegroundColor Green
