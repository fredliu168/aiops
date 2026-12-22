#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Check', 'Install', 'Start', 'Stop', 'PanelKey', 'Uninstall')]
    [string]$Action,
    [string]$Config
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$serviceName = 'XingxunLAN'
$driverSha = 'e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce'

function Get-XingxunFileHash([string]$Path) {
    # Windows PowerShell can inherit a module path without Get-FileHash.
    $stream = [IO.File]::OpenRead($Path)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
        finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}

function Test-XingxunPackage {
    $manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'SHA256SUMS') -Encoding ASCII
    foreach ($name in @('xingxun-lan.exe', 'wintun.dll', 'WINTUN-LICENSE.txt', 'Manage.ps1')) {
        $file = Get-Item -LiteralPath (Join-Path $PSScriptRoot $name)
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "无效的安装文件 $name"
        }
        $hash = Get-XingxunFileHash $file.FullName
        if ($manifest -notcontains "$hash  $name" -or ($name -eq 'wintun.dll' -and $hash -ne $driverSha)) {
            throw "文件校验失败 $name"
        }
    }
}

function Assert-XingxunService {
    $settings = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"
    if ($settings.ImagePath -ne $imagePath) { throw '同名服务的运行路径不同，已停止操作。' }
    if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw '安装路径不能是链接。'
    }
}

function Invoke-XingxunSC {
    param([string[]]$Arguments)
    & "$env:SystemRoot\System32\sc.exe" @Arguments
    if ($LASTEXITCODE -ne 0) { throw "服务管理失败，系统错误码 $LASTEXITCODE" }
}

function Start-XingxunNode {
    try {
        Start-Service -Name $serviceName
        (Get-Service -Name $serviceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(35))
        Write-Host '星巡组网已启动。服务正在等待对端或建立连接。'
    } catch {
        $state = Get-CimInstance Win32_Service -Filter "Name='$serviceName'"
        throw "服务启动失败。服务错误码 $($state.ServiceSpecificExitCode)。请检查配置、虚拟网卡和端口 27967。$($_.Exception.Message)"
    }
}

function Remove-XingxunFiles {
    # Never recursively remove a directory containing user files.
    foreach ($name in @('node.json', 'wintun.dll', 'WINTUN-LICENSE.txt', 'xingxun-lan.exe')) {
        $path = Join-Path $root $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force }
    }
    if (!(Get-ChildItem -LiteralPath $root -Force)) { [IO.Directory]::Delete($root) }
}

function Show-XingxunKey {
    $value = & $exe panel-key $nodeFile
    if ($LASTEXITCODE -ne 0 -or $value -notmatch '^[0-9a-f]{64}$') { throw '节点配置无效。' }
    Write-Host '请在本机星巡的「系统配置 → 异地组网」中绑定以下控制码。请勿转发。'
    Write-Host $value
}

try {
    if ($Action -eq 'Check') {
        Test-XingxunPackage
        Write-Host '安装文件校验通过。'
        exit 0
    }
    if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or ![Environment]::Is64BitProcess) {
        throw '请用 Windows x64 的 64 位 PowerShell 运行。'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (!$admin) {
        if ($Config) { throw '指定 -Config 时请先启动管理员 PowerShell。' }
        $parameters = '-NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -Action {1}' -f $PSCommandPath, $Action
        $elevated = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $parameters -Verb RunAs -Wait -PassThru
        exit $elevated.ExitCode
    }
    $root = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Xingxun LAN'
    $exe = Join-Path $root 'xingxun-lan.exe'
    $nodeFile = Join-Path $root 'node.json'
    $imagePath = '"{0}" service' -f $exe
    if ($Action -ne 'Install') { Assert-XingxunService }
    switch ($Action) {
        'Install' {
            if ((Test-Path -LiteralPath $root) -or (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) {
                throw '检测到现有安装，已保留原配置。请用 Start.cmd 启动。'
            }
            Test-XingxunPackage
            $expectedExe = Get-XingxunFileHash (Join-Path $PSScriptRoot 'xingxun-lan.exe')
            if (!$Config) {
                Add-Type -AssemblyName System.Windows.Forms
                $dialog = New-Object System.Windows.Forms.OpenFileDialog
                $dialog.Title = '选择仅供这台电脑使用的节点配置（a.json、b.json 或 node.json）'
                $dialog.Filter = '星巡组网节点 (*.json)|*.json'
                try {
                    if ($dialog.ShowDialog() -ne 'OK') { exit 0 }
                    $Config = $dialog.FileName
                } finally { $dialog.Dispose() }
            }
            $source = Get-Item -LiteralPath $Config
            if ($source.PSIsContainer -or $source.Length -gt 16384 -or ($source.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw '请选择本地节点 JSON 文件。'
            }
            $created = $false
            $registered = $false
            try {
                $null = New-Item -ItemType Directory -Path $root -ErrorAction Stop
                $created = $true
                # Built-in Administrators and LocalSystem only, independent of OS language.
                & "$env:SystemRoot\System32\icacls.exe" $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F'
                if ($LASTEXITCODE -ne 0) { throw '无法保护节点配置目录。' }
                foreach ($name in @('xingxun-lan.exe', 'wintun.dll', 'WINTUN-LICENSE.txt')) {
                    [IO.File]::Copy((Join-Path $PSScriptRoot $name), (Join-Path $root $name))
                }
                if ((Get-XingxunFileHash $exe) -ne $expectedExe -or
                    (Get-XingxunFileHash (Join-Path $root 'wintun.dll')) -ne $driverSha) {
                    throw '安装文件发生变化，已停止安装。'
                }
                [IO.File]::Copy($source.FullName, $nodeFile)
                $null = & $exe panel-key $nodeFile
                if ($LASTEXITCODE -ne 0) { throw '不是有效的节点配置，请勿选择 relay.json。' }
                $null = New-Service -Name $serviceName -BinaryPathName $imagePath -StartupType Automatic -DisplayName '星巡异地组网' -Description '星巡双机虚拟网络，优先 UDP 直连，失败时使用加密中转。'
                $registered = $true
                Invoke-XingxunSC -Arguments @('failure', $serviceName, 'reset=', '86400', 'actions=', 'restart/5000/restart/15000/restart/60000')
                Invoke-XingxunSC -Arguments @('failureflag', $serviceName, '1')
                Start-XingxunNode
            } catch {
                if ($registered) {
                    Stop-Service -Name $serviceName -ErrorAction Stop
                    Invoke-XingxunSC -Arguments @('delete', $serviceName)
                }
                if ($created) { Remove-XingxunFiles }
                throw
            }
            if (!$PSBoundParameters.ContainsKey('Config')) { Show-XingxunKey }
        }
        'Start' { Start-XingxunNode }
        'Stop' { Stop-Service -Name $serviceName; Write-Host '已停止组网，下次开机会自动启动。' }
        'PanelKey' { Show-XingxunKey }
        'Uninstall' {
            if ((Read-Host '卸载会断开组网并清除已安装的节点配置。确认保留原始 JSON 后输入 YES 继续') -cne 'YES') { exit 0 }
            Stop-Service -Name $serviceName
            Invoke-XingxunSC -Arguments @('delete', $serviceName)
            Remove-XingxunFiles
            Write-Host '星巡组网服务已卸载。'
        }
    }
    if (!$PSBoundParameters.ContainsKey('Config')) { $null = Read-Host '按 Enter 关闭' }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    if ($Action -ne 'Check' -and !$PSBoundParameters.ContainsKey('Config')) { $null = Read-Host '按 Enter 关闭' }
    exit 1
}
