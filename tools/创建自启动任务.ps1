# ==================================================================
#  创建自启动任务.ps1
#  一键为三个程序创建"登录时启动"的计划任务
#    1) Logitech G HUB   lghub_system_tray.exe --minimized
#    2) Stream Deck      StreamDeck.exe --runinbk
#    3) 自启动程序处理    自启动程序处理.exe  (AutoHotkey 编译出来的那个 exe)
#  适用场景: 重装系统后不用再进"任务计划程序"一个个手点
# ==================================================================
#
# ------------------------------------------------------------------
#  使用方法二: 在终端里用完整命令运行
#  (推荐这种, 因为窗口不会一闪而过, 能看到完整输出和汇总表)
# ------------------------------------------------------------------
#
# 第 1 步  打开终端
#   在脚本所在文件夹的空白处 → Shift + 右键 → "在终端中打开"
#   Win11 已经没有"在此处打开 PowerShell 窗口"了, Shift+右键 就是它的替代
#
# 第 2 步  粘贴下面这一条命令, 回车
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\创建自启动任务.ps1
#
#   这一行每一段的含义:
#     powershell                  调用 Windows 自带的 PowerShell 5.1
#     -NoProfile                  不加载个人配置文件, 避免被自己的设置干扰
#     -ExecutionPolicy Bypass     只为这一次临时放开"禁止运行脚本"的限制,
#                                 不改系统设置, 窗口关掉就恢复原样
#     -File .\创建自启动任务.ps1  要运行的文件; ".\" 表示"当前目录"
#
#   如果当前目录不是脚本所在目录, 就写完整路径(整个路径要加引号):
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Users\m\Doubao\chats\2026-12-18\new-chat\创建自启动任务.ps1"
#
# 第 3 步  弹出 UAC 窗口 → 点"是"
#   脚本会自己请求管理员权限再跑一遍(创建计划任务必须管理员).
#   如果你点了"否", 脚本会打印"提权被取消,未做任何修改"并退出, 系统不会被改动.
#
# 第 4 步  看末尾的汇总表
#   三行分别是 G HUB / Stream Deck / 自启动程序处理, 结果列写着"已创建"就成了.
#   完整日志写在同目录的 创建自启动任务.log, 出问题直接翻它.
#
# ------------------------------------------------------------------
#  常用参数(接在命令最后, 例如 ... -File .\创建自启动任务.ps1 -DryRun)
# ------------------------------------------------------------------
#   (不加参数)          创建/更新三个任务; 已存在且配置相同的会跳过
#   -DryRun             只检测程序路径和任务现状, 一个字节都不改
#   -Uninstall          反过来: 删掉这三个任务
#   -Force              任务已存在时, 用本脚本的配置强制覆盖
#   -RunLevel Limited   三个任务改成普通权限启动(默认 Highest 最高权限)
#   -DelaySeconds 10    AHK 那个任务在登录后延迟几秒再跑(默认 5 秒)
#   -AhkExePath "D:\x\自启动程序处理.exe"   手动指定 AHK 的 exe 路径
#
# ------------------------------------------------------------------
#  想确认现在是什么状态, 用这条(只读, 不需要管理员):
# ------------------------------------------------------------------
#   Get-ScheduledTask -TaskName 'Logitech G HUB 自启动','Stream Deck 自启动','自启动程序处理' | Select TaskName,State
#

param(
    [string]$AhkExePath = '',
    [ValidateSet('Highest', 'Limited')]
    [string]$RunLevel = 'Highest',
    [int]$DelaySeconds = 5,
    [switch]$Force,
    [switch]$Uninstall,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$logPath = Join-Path $PSScriptRoot '创建自启动任务.log'

function Log($msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    if (-not $DryRun) { Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 }
    Write-Host $line
}

# ---------- 自动提权 ----------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin -and -not $DryRun) {
    Write-Host "需要管理员权限,正在请求提权(会弹出 UAC 窗口,请点“是”)..." -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($AhkExePath) { $argList += @('-AhkExePath', ('"{0}"' -f $AhkExePath)) }
    if ($Force) { $argList += '-Force' }
    if ($Uninstall) { $argList += '-Uninstall' }
    if ($RunLevel -ne 'Highest') { $argList += @('-RunLevel', $RunLevel) }
    if ($DelaySeconds -ne 5) { $argList += @('-DelaySeconds', $DelaySeconds) }
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait -PassThru
    } catch {
        Write-Host "提权被取消,未做任何修改。" -ForegroundColor Red
        exit 1
    }
    if (Test-Path -LiteralPath $logPath) {
        Write-Host "`n===== 提权后的执行结果 =====" -ForegroundColor Cyan
        Get-Content -LiteralPath $logPath -Encoding UTF8 | Select-Object -Last 40 | ForEach-Object { Write-Host $_ }
    }
    exit 0
}

# ---------- 路径检测 ----------
function Get-InstallRootFromRegistry($displayName) {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $entry = Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $displayName } | Select-Object -First 1
    if (-not $entry) { return $null }
    if ($entry.InstallLocation -and (Test-Path -LiteralPath $entry.InstallLocation)) { return $entry.InstallLocation.TrimEnd('\') }
    if ($entry.DisplayIcon) {
        $icon = ($entry.DisplayIcon -split ',')[0].Trim('"')
        if (Test-Path -LiteralPath $icon) { return [System.IO.Path]::GetDirectoryName($icon) }
    }
    return $null
}

function Find-GHub {
    $direct = @(
        (Join-Path $env:ProgramFiles 'LGHUB\system_tray\lghub_system_tray.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'LGHUB\system_tray\lghub_system_tray.exe')
    )
    foreach ($p in $direct) { if (Test-Path -LiteralPath $p) { return $p } }
    $root = Get-InstallRootFromRegistry 'Logitech G HUB'
    if ($root) {
        foreach ($sub in @('system_tray\lghub_system_tray.exe', 'lghub_system_tray.exe', 'lghub.exe')) {
            $p = Join-Path $root $sub
            if (Test-Path -LiteralPath $p) { return $p }
        }
    }
    return $null
}

function Find-StreamDeck {
    $direct = @(
        (Join-Path $env:ProgramFiles 'Elgato\StreamDeck\StreamDeck.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Elgato\StreamDeck\StreamDeck.exe')
    )
    foreach ($p in $direct) { if (Test-Path -LiteralPath $p) { return $p } }
    $root = Get-InstallRootFromRegistry 'Elgato Stream Deck'
    if ($root) {
        $p = Join-Path $root 'StreamDeck.exe'
        if (Test-Path -LiteralPath $p) { return $p }
        if (Test-Path -LiteralPath (Join-Path $root 'StreamDeck\StreamDeck.exe')) { return (Join-Path $root 'StreamDeck\StreamDeck.exe') }
    }
    return $null
}

function Find-AhkExe {
    if ($AhkExePath -and (Test-Path -LiteralPath $AhkExePath)) { return (Resolve-Path -LiteralPath $AhkExePath).Path }
    $cands = @(
        'C:\自启动程序处理.exe',
        (Join-Path $PSScriptRoot '自启动程序处理.exe'),
        'C:\Tools\自启动程序处理.exe'
    )
    foreach ($p in $cands) { if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path } }
    return $null
}

# ---------- 组装三个任务的定义 ----------
$ghub = Find-GHub
$streamDeck = Find-StreamDeck
$ahk = Find-AhkExe

$defs = @(
    [pscustomobject]@{ Name = 'Logitech G HUB 自启动'; Exe = $ghub;       Args = '--minimized'; DelaySec = 0; LimitMinutes = 0 },
    [pscustomobject]@{ Name = 'Stream Deck 自启动';    Exe = $streamDeck; Args = '--runinbk';   DelaySec = 0; LimitMinutes = 0 },
    [pscustomobject]@{ Name = '自启动程序处理';        Exe = $ahk;        Args = ''; DelaySec = $DelaySeconds; LimitMinutes = 2 }
)

Log '========== 开始 =========='
if ($DryRun) { Log '[DryRun] 只检测,不修改' }
Log ("运行身份: {0} | 管理员: {1} | 运行级别: {2}" -f $identity.Name, $isAdmin, $RunLevel)

# ---------- 卸载 ----------
if ($Uninstall) {
    foreach ($d in $defs) {
        $t = Get-ScheduledTask -TaskName $d.Name -ErrorAction SilentlyContinue
        if (-not $t) { Log ("[跳过] 任务「{0}」不存在" -f $d.Name); continue }
        if ($DryRun) { Log ("[DryRun] 将删除任务「{0}」" -f $d.Name); continue }
        Unregister-ScheduledTask -TaskName $d.Name -Confirm:$false
        Log ("[已删除] 任务「{0}」" -f $d.Name)
    }
    Log '========== 结束 =========='
    exit 0
}

# ---------- 逐个创建 ----------
$summary = @()
foreach ($d in $defs) {
    Log ("---- {0} ----" -f $d.Name)

    if (-not $d.Exe) {
        Log ("[跳过] 没找到这个程序的 exe,先去装好再来。可加 -AhkExePath 指定路径")
        $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = '未找到程序'; 路径 = '-' }
        continue
    }
    Log ("程序路径: {0}" -f $d.Exe)

    # 已存在的任务: 同路径就跳过, 不同则要求 -Force
    $existing = Get-ScheduledTask -TaskName $d.Name -ErrorAction SilentlyContinue
    if ($existing) {
        $curExe = ([string]$existing.Actions[0].Execute).Trim().Trim([char]34)
        $curArgs = ([string]$existing.Actions[0].Arguments).Trim()
        $curDesc = if ($curArgs) { "$curExe $curArgs" } else { $curExe }
        $newDesc = if ($d.Args) { "$($d.Exe) $($d.Args)" } else { $d.Exe }
        if ($curExe -eq $d.Exe -and $curArgs -eq ([string]$d.Args).Trim() -and -not $Force) {
            Log ("[已存在] 已指向同一程序,跳过(要强制重建请加 -Force)")
            $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = '已存在,未改动'; 路径 = $d.Exe }
            continue
        }
        if (-not $Force) {
            Log ("[已存在但配置不同] 当前: {0}; 本脚本: {1}; 加 -Force 可覆盖" -f $curDesc, $newDesc)
            $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = '配置不同,已跳过'; 路径 = $d.Exe }
            continue
        }
    }

    if ($d.Args) {
        $action = New-ScheduledTaskAction -Execute $d.Exe -Argument $d.Args -WorkingDirectory ([System.IO.Path]::GetDirectoryName($d.Exe))
    } else {
        $action = New-ScheduledTaskAction -Execute $d.Exe -WorkingDirectory ([System.IO.Path]::GetDirectoryName($d.Exe))
    }
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME)
    if ($d.DelaySec -gt 0) {
        try { $trigger.Delay = ('PT{0}S' -f $d.DelaySec) } catch { Log ("[提示] 无法设置延迟 {0} 秒,忽略" -f $d.DelaySec) }
    }
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel $RunLevel
    if ($d.LimitMinutes -gt 0) {
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes $d.LimitMinutes)
    } else {
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    }

    if ($DryRun) {
        Log ("[DryRun] 将创建: 登录时启动 {0} | 权限 {1} | 延迟 {2}s | 最长运行 {3}" -f $d.Exe, $RunLevel, $d.DelaySec, $(if ($d.LimitMinutes -gt 0) { "$($d.LimitMinutes) 分钟" } else { '不限制(避免程序被任务时限杀掉)' }))
        $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = 'DryRun,将创建'; 路径 = $d.Exe }
        continue
    }

    try {
        Register-ScheduledTask -TaskName $d.Name -Action $action -Trigger $trigger -Principal $taskPrincipal -Settings $settings -Force | Out-Null
        $check = Get-ScheduledTask -TaskName $d.Name
        Log ("[已创建] 状态={0} | 权限={1} | 程序={2}" -f $check.State, $check.Principal.RunLevel, $check.Actions[0].Execute)
        $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = '已创建'; 路径 = $d.Exe }
    } catch {
        Log ("[失败] {0}" -f $_.Exception.Message)
        $summary += [pscustomobject]@{ 任务 = $d.Name; 结果 = '创建失败'; 路径 = $d.Exe }
    }
}

# ---------- 重复自启动检测 ----------
Log '---- 检查是否有重复的自启动项 ----'
$runKeys = @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
)
$dupFound = $false
foreach ($rk in $runKeys) {
    if (-not (Test-Path $rk)) { continue }
    $props = Get-ItemProperty -Path $rk
    foreach ($p in $props.PSObject.Properties) {
        if ($p.Name -like 'PS*') { continue }
        $val = [string]$p.Value
        foreach ($d in $defs) {
            if ($d.Exe -and $val -like ('*' + [System.IO.Path]::GetFileName($d.Exe) + '*')) {
                $dupFound = $true
                Log ("[注意] {0} 里还有一条「{1}」也在启动同一个程序,会和计划任务重复(程序一般有单实例保护,不影响使用,但可清理)" -f $rk, $p.Name)
            }
        }
    }
}
if (-not $dupFound) { Log '[正常] 没有发现重复的 Run 键启动项' }

# ---------- 汇总 ----------
if ($summary.Count -gt 0) {
    Log '========== 汇总 =========='
    foreach ($s in $summary) { Log ("{0,-22} {1,-14} {2}" -f $s.任务, $s.结果, $s.路径) }
}
Log '========== 结束 =========='
if (-not $DryRun) { Write-Host ("`n日志已保存: {0}" -f $logPath) -ForegroundColor Cyan }
