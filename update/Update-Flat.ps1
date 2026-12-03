#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Dark', 'White')][string]$Theme,
    [ValidateNotNullOrEmpty()][string]$ProfileRoot,
    [switch]$Preview
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = 'mmk-1010/ts3-theme-flat-white'
$plugin = 'flatwhite_ui_win64.dll'
$iniEncoding = [Text.Encoding]::GetEncoding(28591)

function Assert-ClientClosed {
    if (Get-Process | Where-Object { $_.ProcessName -in 'ts3client_win64', 'ts3client_win32', 'package_inst' }) {
        throw '请完全退出 TeamSpeak 3（包括托盘图标）和附加组件安装器，再运行更新。'
    }
}

# Check each path component before descending through it; do not follow links or junctions.
function Test-LocalItem([string]$Path, [switch]$Directory) {
    $current = [IO.Path]::GetPathRoot($Path)
    $parts = $Path.Substring($current.Length).Split('\')
    for ($i = 0; $i -lt $parts.Length; $i++) {
        $current = [IO.Path]::Combine($current, $parts[$i])
        try {
            $attributes = [IO.File]::GetAttributes($current)
        } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
            return $false
        }
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw "不会跟随链接或目录联接：$current" }
        if ([bool]($attributes -band [IO.FileAttributes]::Directory) -ne ($Directory -or $i -lt $parts.Length - 1)) {
            throw "文件或目录类型不符：$current"
        }
    }
    return $true
}

function Get-ProfilePath {
    $path = $ProfileRoot
    if (-not $path) { $path = $env:TS3_CONFIG_DIR }
    if (-not $path -and $env:APPDATA) { $path = [IO.Path]::Combine($env:APPDATA, 'TS3Client') }
    if ($path -notmatch '^[A-Za-z]:[\\/]' -or $path.Substring(2).Contains(':')) {
        throw '请用 -ProfileRoot 指定本机磁盘上的 TS3 配置目录。'
    }
    $path = [IO.Path]::GetFullPath($path).TrimEnd('\')
    if ($path.Length -le 2) { throw '不能将整个磁盘用作配置目录。' }
    if (-not (Test-LocalItem ([IO.Path]::Combine($path, 'settings.db')))) {
        throw "未找到 TeamSpeak 3 配置：$path。请先打开 TS3 完成首次设置，再完全退出。"
    }
    return $path
}

function Get-ReleaseAsset([string]$Color) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -Headers $headers -UserAgent 'TeamSpeak-Flat-Windows-Updater' -TimeoutSec 30 -MaximumRedirection 0
    $name = "Flat-$Color.zip"
    $assets = @($release.assets | Where-Object { $_.name -ceq $name })
    if ($release.draft -or $release.prerelease -or $assets.Count -ne 1) {
        throw "GitHub 最新正式发行未提供唯一的 $name。"
    }
    $asset = $assets[0]
    $tag = [uri]::EscapeDataString([string]$release.tag_name)
    $url = "https://github.com/$repo/releases/download/$tag/$name"
    if (-not $tag -or $asset.browser_download_url -cne $url -or $asset.state -cne 'uploaded' -or
        $asset.size -le 0 -or $asset.size -gt 32MB -or $asset.digest -notmatch '^sha256:[0-9a-f]{64}$') {
        throw "GitHub 发行附件的地址、大小或 SHA-256 无法验证：$name"
    }
    [pscustomobject]@{ Tag = $release.tag_name; Url = $url; Size = $asset.size; Hash = $asset.digest.Substring(7) }
}

function Save-ReleaseAsset($Asset, [string]$Path) {
    Invoke-WebRequest -Uri $Asset.Url -UseBasicParsing -UserAgent 'TeamSpeak-Flat-Windows-Updater' -TimeoutSec 60 -MaximumRedirection 5 -OutFile $Path
    if ([IO.FileInfo]::new($Path).Length -ne $Asset.Size -or
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Asset.Hash) {
        throw '下载文件大小或 SHA-256 不符，未更改 TeamSpeak。'
    }
}

function Copy-ZipEntry($Entry, [string]$Destination) {
    if ($Entry.Length -le 0 -or $Entry.Length -gt 16MB) { throw "包内文件大小不符：$($Entry.FullName)" }
    $source = $Entry.Open()
    try {
        $target = [IO.File]::Open($Destination, [IO.FileMode]::CreateNew)
        try {
            $buffer = New-Object byte[] 65536
            $total = 0L
            while (($count = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $total += $count
                if ($total -gt $Entry.Length) { throw "包内文件实际大小不符：$($Entry.FullName)" }
                $target.Write($buffer, 0, $count)
            }
            if ($total -ne $Entry.Length) { throw "包内文件不完整：$($Entry.FullName)" }
        } finally { $target.Dispose() }
    } finally { $source.Dispose() }
}

function Read-Component([string]$Archive, [string]$Stage, [string]$Kind, [string]$Name, [string]$Id) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        if ($zip.Entries.Count -gt 256) { throw "组件文件数超限：$Name" }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $payload = [Collections.Generic.List[object]]::new()
        $meta = $null
        $total = 0L
        foreach ($entry in $zip.Entries) {
            $path = $entry.FullName
            if (-not $seen.Add($path)) { throw "包内有重复路径：$path" }
            if ($path -ceq 'package.ini') {
                if ($entry.Length -le 0 -or $entry.Length -gt 16KB) { throw "组件登记信息大小不符：$Name" }
                $reader = [IO.StreamReader]::new($entry.Open())
                try {
                    $buffer = [char[]]::new(16385)
                    $length = $reader.ReadBlock($buffer, 0, $buffer.Length)
                    if ($length -gt 16384) { throw "组件登记信息过长：$Name" }
                    $meta = [string]::new($buffer, 0, $length)
                } finally { $reader.Dispose() }
                continue
            }
            switch ($Kind) {
                'Style' {
                    if ($path -cin @('styles/', "styles/$Id/")) { continue }
                    $isAsset = $path -cmatch "^styles/$Id/([A-Za-z0-9_-]+(?:[.][A-Za-z0-9_-]+)+)\z"
                    $allowed = $path -cin @("styles/$Id.qss", "styles/${Id}_chat.qss") -or
                        ($isAsset -and $Matches[1] -notmatch '^(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])[.]')
                }
                'IconPack' {
                    if ($path -ceq 'gfx/') { continue }
                    $allowed = $path -ceq "gfx/${Id}_outline.zip"
                }
                'Plugin' {
                    if ($path -ceq 'plugins/') { continue }
                    $allowed = $path -ceq "plugins/$plugin"
                }
            }
            if (-not $allowed) { throw "拒绝安装组件中的意外路径：$path" }
            $total += $entry.Length
            if ($total -gt 32MB) { throw "组件解压大小超限：$Name" }
            $staged = Join-Path $Stage ([guid]::NewGuid().ToString('N'))
            Copy-ZipEntry $entry $staged
            $payload.Add([pscustomobject]@{ Path = $path; Staged = $staged })
        }
        if (-not $meta -or $meta -cnotmatch ('(?m)^Name\s*=\s*' + [regex]::Escape($Name) + '[ \t]*\r?$') -or
            $meta -notmatch ('(?m)^Type\s*=\s*' + $Kind + '[ \t]*\r?$')) {
            throw "组件名称或类型不符：$Name"
        }
        if ($Kind -eq 'Style') {
            if (-not $seen.Contains("styles/$Id.qss") -or -not $seen.Contains("styles/${Id}_chat.qss") -or $payload.Count -lt 3) {
                throw "主题资源不完整：$Name"
            }
        } elseif ($payload.Count -ne 1) {
            throw "组件缺少预期文件：$Name"
        } elseif ($Kind -eq 'IconPack') {
            $icons = [IO.Compression.ZipFile]::OpenRead($payload[0].Staged)
            try {
                if (-not $icons.Entries.Count) { throw '图标 ZIP 为空。' }
            } finally { $icons.Dispose() }
        } else {
            $pe = [IO.BinaryReader]::new([IO.File]::OpenRead($payload[0].Staged))
            try {
                if ($pe.BaseStream.Length -lt 88 -or $pe.ReadUInt16() -ne 0x5a4d) { throw '界面插件不是 Windows DLL。' }
                $pe.BaseStream.Position = 60
                $offset = $pe.ReadUInt32()
                if ($offset -lt 64 -or $offset -gt ($pe.BaseStream.Length - 24)) { throw '界面插件 PE 头无效。' }
                $pe.BaseStream.Position = $offset
                if ($pe.ReadUInt32() -ne 0x4550 -or $pe.ReadUInt16() -ne 0x8664) { throw '界面插件不是 Windows x64 版本。' }
                $pe.BaseStream.Position = $offset + 22
                if (-not ($pe.ReadUInt16() -band 0x2000)) { throw '界面插件不是 DLL 文件。' }
            } finally { $pe.Dispose() }
        }
        return $payload.ToArray()
    } finally { $zip.Dispose() }
}

function Read-Bundle([string]$Archive, [string]$Stage, [string]$Color, [string]$Id) {
    $name = "Flat $Color"
    $packages = [ordered]@{
        Style = "$name.ts3_style"
        IconPack = "$name Icons.ts3_iconpack"
        Plugin = "$name UI.ts3_plugin"
    }
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $wrapper = $null
        foreach ($kind in $packages.Keys) {
            $file = [regex]::Escape($packages[$kind])
            $matches = @($zip.Entries | Where-Object { $_.FullName -cmatch "^(?:([^/\\]+)/)?$file\z" })
            if ($matches.Count -ne 1) { throw "ZIP 缺少唯一的 $($packages[$kind])。" }
            $entry = $matches[0]
            $prefix = $entry.FullName.Substring(0, $entry.FullName.Length - $packages[$kind].Length)
            if ($null -eq $wrapper) { $wrapper = $prefix }
            if ($prefix -cne $wrapper -or ($prefix -and $prefix -cnotmatch ('^' + [regex]::Escape($name) + ' [A-Za-z0-9._+-]+/\z'))) {
                throw '发行包的三组件不在同一有效目录。'
            }
            $nested = Join-Path $Stage ([guid]::NewGuid().ToString('N'))
            Copy-ZipEntry $entry $nested
            [pscustomobject]@{ Kind = $kind; Files = @(Read-Component $nested $Stage $kind ([IO.Path]::GetFileNameWithoutExtension($packages[$kind])) $Id) }
        }
    } finally { $zip.Dispose() }
}

function Read-Addons([string]$Path) {
    if (-not (Test-LocalItem $Path)) { return $null }
    $text = $iniEncoding.GetString([IO.File]::ReadAllBytes($Path))
    if ($text.Contains([char]0)) { throw "无法安全识别附加组件登记文件的编码：$Path" }
    return $text
}

function New-AddonsText([string]$Text, [string]$Color, $Payload) {
    $bom = ''
    if ($Text -match '^\xEF\xBB\xBF') { $bom = $Text.Substring(0, 3); $Text = $Text.Substring(3) }
    $eol = "`r`n"
    if ($Text -match '\r\n|\n|\r') { $eol = $Matches[0] }
    $records = [ordered]@{}
    foreach ($component in $Payload) {
        $name = switch ($component.Kind) {
            'Style' { "Flat%20$Color" }
            'IconPack' { "Flat%20${Color}%20Icons" }
            'Plugin' { "Flat%20${Color}%20UI" }
        }
        $members = @($component.Files | ForEach-Object { $_.Path.Substring($_.Path.IndexOf('/') + 1) } | Sort-Object) -join ', '
        $records[$component.Kind.ToLowerInvariant()] = @{ Key = $name; Line = "$name\files=$members" }
    }
    $out = [Text.StringBuilder]::new()
    $done = @{}
    $section = ''
    foreach ($line in [regex]::Split($Text, '(?<=\n)|(?<=\r)(?!\n)')) {
        $trim = $line.Trim()
        if ($trim -match '^\[([^\]]+)\]$') {
            if ($records.Contains($section) -and -not $done.ContainsKey($section)) {
                if ($out.Length -gt 0 -and $out[$out.Length - 1] -notin "`r", "`n") { [void]$out.Append($eol) }
                [void]$out.Append($records[$section].Line + $eol)
                $done[$section] = $true
            }
            $section = $Matches[1].ToLowerInvariant()
        } elseif ($records.Contains($section) -and $trim -match '^([^\\=]+)\\files\s*=') {
            $key = $Matches[1]
            if ($key -eq $records[$section].Key -or
                ($section -eq 'plugin' -and $key -in 'Flat%20Dark%20UI', 'Flat%20White%20UI')) { continue }
        }
        [void]$out.Append($line)
    }
    foreach ($name in $records.Keys) {
        if ($done.ContainsKey($name)) { continue }
        if ($out.Length -gt 0 -and $out[$out.Length - 1] -notin "`r", "`n") { [void]$out.Append($eol) }
        if ($name -ne $section) { [void]$out.Append("[$name]$eol") }
        [void]$out.Append($records[$name].Line + $eol)
    }
    return $bom + $out.ToString()
}

function Initialize-SettingsWriter {
    if ('FlatSettingsWriter' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

public sealed class FlatSettingsWriter : IDisposable {
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int RowCallback(IntPtr arg, int count, IntPtr values, IntPtr names);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_open_v2(byte[] path, out IntPtr db, int flags, IntPtr vfs);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_exec(IntPtr db, byte[] sql, RowCallback row, IntPtr arg, IntPtr error);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr sqlite3_errmsg(IntPtr db);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern int sqlite3_close(IntPtr db);

    private IntPtr db;

    private static byte[] Utf8(string text) { return Encoding.UTF8.GetBytes(text + '\0'); }

    private void Check(int code) {
        if (code != 0) {
            string detail = db == IntPtr.Zero ? "open failed" : Marshal.PtrToStringAnsi(sqlite3_errmsg(db));
            throw new InvalidOperationException("SQLite " + code + ": " + detail);
        }
    }

    private void Exec(string sql, RowCallback row = null) {
        Check(sqlite3_exec(db, Utf8(sql), row, IntPtr.Zero, IntPtr.Zero));
    }

    private void RequireTable(string table) {
        bool expected = false;
        Exec("SELECT 1 FROM main.sqlite_master WHERE type='table' AND name='" + table + "' " +
             "AND sql LIKE 'CREATE TABLE %' " +
             "AND (SELECT count(*) FROM pragma_table_info('" + table + "') " +
             "WHERE name IN ('timestamp','key','value'))=3 AND NOT EXISTS " +
             "(SELECT 1 FROM main.sqlite_master WHERE type='trigger' AND tbl_name='" + table + "' COLLATE NOCASE);",
             delegate { expected = true; return 0; });
        if (!expected) throw new InvalidOperationException("Unexpected TeamSpeak settings table: " + table);
    }

    public FlatSettingsWriter(string path, bool dark) {
        try {
            Check(sqlite3_open_v2(Utf8(path), out db, 2, IntPtr.Zero)); // READWRITE without CREATE.
            Exec("PRAGMA foreign_keys=OFF; BEGIN IMMEDIATE;");
            RequireTable("Application");
            RequireTable("Addons");
            string skin = dark ? "flat_dark" : "flat_white";
            Exec("INSERT OR IGNORE INTO main.Application(timestamp,key,value) VALUES " +
                 "(strftime('%s','now'),'QtStyleSheet','" + skin + "')," +
                 "(strftime('%s','now'),'IconPack','" + skin + "_outline');" +
                 "UPDATE main.Application SET value='" + skin + "',timestamp=strftime('%s','now') WHERE key='QtStyleSheet';" +
                 "UPDATE main.Application SET value='" + skin + "_outline',timestamp=strftime('%s','now') WHERE key='IconPack';");
            // An unregistered DLL loads by default. Clear an explicit disabled state on this shared DLL only.
            Exec("UPDATE main.Addons SET value=trim(replace(char(10)||value||char(10), " +
                 "char(10)||'enabled=false'||char(10),char(10)||'enabled=true'||char(10)),char(10)), " +
                 "timestamp=strftime('%s','now') WHERE " +
                 "instr(char(10)||value||char(10),char(10)||'info=flatwhite_ui'||char(10))>0 AND " +
                 "instr(char(10)||value||char(10),char(10)||'type=PLUGIN'||char(10))>0 AND " +
                 "instr(char(10)||value||char(10),char(10)||'enabled=false'||char(10))>0;");
        } catch { Dispose(); throw; }
    }

    public void Commit() { Exec("COMMIT;"); }
    public void Dispose() {
        if (db == IntPtr.Zero) return;
        sqlite3_close(db); // Roll back any uncommitted settings.
        db = IntPtr.Zero;
    }
}
'@
}

function Add-TargetDirectory([string]$Path, $Created) {
    if (Test-LocalItem $Path -Directory) { return }
    $parent = [IO.Path]::GetDirectoryName($Path)
    Add-TargetDirectory $parent $Created
    [void][IO.Directory]::CreateDirectory($Path)
    $Created.Add($Path)
}

function Install-File([string]$Source, [string]$Destination, $Changes, $Created) {
    Add-TargetDirectory ([IO.Path]::GetDirectoryName($Destination)) $Created
    $exists = Test-LocalItem $Destination
    $suffix = [guid]::NewGuid().ToString('N')
    $next = "$Destination.flat-update-$suffix.tmp"
    $previous = "$Destination.flat-update-$suffix.bak"
    $change = [pscustomobject]@{ Path = $Destination; Backup = $previous; Existed = $exists; Applied = $false }
    $Changes.Add($change)
    try {
        [IO.File]::Copy($Source, $next, $false)
        if ($exists) { [IO.File]::Replace($next, $Destination, $previous) }
        else { [IO.File]::Move($next, $Destination) }
        $change.Applied = $true
    } finally {
        if (Test-LocalItem $next) { [IO.File]::Delete($next) }
    }
}

function Install-Bundle([string]$Profile, [string]$Stage, [string]$Color, $Payload) {
    $changes = [Collections.Generic.List[object]]::new()
    $created = [Collections.Generic.List[string]]::new()
    $addons = Join-Path $Profile 'addons.ini'
    $original = Read-Addons $addons
    $text = New-AddonsText $original $Color $Payload
    $ini = Join-Path $Stage 'addons-new.ini'
    [IO.File]::WriteAllBytes($ini, $iniEncoding.GetBytes($text))
    $db = Join-Path $Profile 'settings.db'
    if (-not (Test-LocalItem $db)) { throw 'settings.db 已移动或删除。' }
    foreach ($suffix in '-journal', '-wal', '-shm') { [void](Test-LocalItem ($db + $suffix)) }
    Assert-ClientClosed
    Initialize-SettingsWriter
    $settings = [FlatSettingsWriter]::new($db, $Color -eq 'Dark')
    try {
        foreach ($component in $Payload) {
            foreach ($file in $component.Files) {
                $target = Join-Path $Profile ($file.Path.Replace('/', '\'))
                Install-File $file.Staged $target $changes $created
            }
        }
        Assert-ClientClosed
        if ((Read-Addons $addons) -cne $original) { throw '附加组件登记在更新期间发生变化，请重试。' }
        if ($text -cne $original) { Install-File $ini $addons $changes $created }
        $settings.Commit()
    } catch {
        for ($i = $changes.Count - 1; $i -ge 0; $i--) {
            $change = $changes[$i]
            try {
                if (Test-LocalItem $change.Backup) {
                    if (Test-LocalItem $change.Path) { [IO.File]::Replace($change.Backup, $change.Path, [NullString]::Value) }
                    else { [IO.File]::Move($change.Backup, $change.Path) }
                } elseif ($change.Applied -and -not $change.Existed -and (Test-LocalItem $change.Path)) {
                    [IO.File]::Delete($change.Path)
                }
            } catch {
                Write-Warning "未能还原 $($change.Path)；如有旧文件，保留在 $($change.Backup)。$($_.Exception.Message)"
            }
        }
        for ($i = $created.Count - 1; $i -ge 0; $i--) {
            try {
                if ((Test-LocalItem $created[$i] -Directory) -and -not @([IO.Directory]::EnumerateFileSystemEntries($created[$i])).Count) {
                    [IO.Directory]::Delete($created[$i], $false)
                }
            } catch { Write-Warning "无法清理此次新建的目录：$($created[$i])" }
        }
        throw
    } finally { $settings.Dispose() }
    foreach ($change in $changes) {
        try {
            if (Test-LocalItem $change.Backup) { [IO.File]::Delete($change.Backup) }
        } catch { Write-Warning "无法清理更新临时文件：$($change.Backup)" }
    }
}

$stage = $null
try {
    Write-Host 'Flat White / Flat Dark — TeamSpeak 3 强制更新（不含音效）'
    if (-not $Theme) {
        Write-Host '[1] 深色 Flat Dark  [2] 浅色 Flat White  [回车] 取消'
        switch ((Read-Host '请选择配色').Trim()) {
            '1' { $Theme = 'Dark' }
            '2' { $Theme = 'White' }
            '' { Write-Host '已取消。'; exit 0 }
            default { throw '请输入 1 或 2。' }
        }
    }
    if (-not [Environment]::Is64BitOperatingSystem) { throw '界面插件只支持 Windows x64 的 TeamSpeak 3。' }
    $color = if ($Theme -eq 'Dark') { 'Dark' } else { 'White' }
    $id = 'flat_' + $color.ToLowerInvariant()
    $profile = Get-ProfilePath
    if (-not $Preview) { Assert-ClientClosed }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    Write-Host "目标配置：$profile"
    $asset = Get-ReleaseAsset $color
    Write-Host "正在下载 GitHub $($asset.Tag) 的 Flat $color…"
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('ts3-flat-update-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($stage)
    $archive = Join-Path $stage 'release.zip'
    Save-ReleaseAsset $asset $archive
    $payload = @(Read-Bundle $archive $stage $color $id)
    Write-Host '校验通过：主题、图标包、界面插件。'
    if ($Preview) { Write-Host '仅预览，未改动 TeamSpeak。'; exit 0 }
    Install-Bundle $profile $stage $color $payload
    Write-Host "已强制更新并应用 Flat $color（GitHub $($asset.Tag)）；未修改音效。请重新启动 TeamSpeak 3。"
    exit 0
} catch {
    Write-Warning $_.Exception.Message
    exit 1
} finally {
    if ($stage) {
        try {
            if (Test-LocalItem $stage -Directory) {
                foreach ($tempFile in [IO.Directory]::EnumerateFiles($stage)) {
                    if (Test-LocalItem $tempFile) { [IO.File]::Delete($tempFile) }
                }
                [IO.Directory]::Delete($stage, $false)
            }
        } catch { Write-Warning "无法清理下载暂存目录：$stage" }
    }
}
