# macOS overrides for the desktop switcher (dot-sourced at the END of
# desktop-common.ps1). The method is the Windows one - one saved copy of the
# app's profile per account, swapped while the app is closed - with macOS
# plumbing:
#   * profile:  ~/Library/Application Support/Claude  (may be a symlink)
#   * copying:  rsync --delete instead of robocopy /MIR
#   * sign-in:  config.json token cache, encrypted with the key behind the
#               Keychain item "Claude Safe Storage" (instead of DPAPI). macOS
#               asks once per run before letting this tool read it.
# The Keychain key is the same for every account on this Mac, so it is not part
# of a saved copy, and saved copies only work on this Mac.
# ASCII only.

$DtBundleId = 'com.anthropic.claudefordesktop'
$DtProfile  = Join-Path (Join-Path (Join-Path $DtHome 'Library') 'Application Support') 'Claude'

# Also not account state on macOS: bundled CLI copies, more caches, and files
# that describe this Mac's work folders whichever account is signed in.
$DtExcludeDirs += @('claude-code-fixed', 'claude-code-spare', 'Cache.noindex', 'GPUPersistentCache',
                    'GraphiteDawnCache', 'Shared Dictionary', 'uv-runtime', 'side-session-notes',
                    'git-worktrees.json', 'git-shadow', 'terminal-shell-integration', 'coder-shell',
                    'claude-ssh-remote', 'ssh-cli-cache', 'window-state.json', 'downloads-under-way',
                    'dxt-staging')
$DtKeepOnClear += @('claude-code-fixed', 'claude-code-spare', 'uv-runtime', 'side-session-notes',
                    'git-worktrees.json', 'git-shadow', 'terminal-shell-integration', 'coder-shell',
                    'claude-ssh-remote', 'ssh-cli-cache')

# -- Locating the live profile -------------------------------------------------
function Get-DataRootCandidates {
    $roots = @()
    $cached = Get-RootCache
    if ($cached) { $roots += $cached }
    $roots += $DtProfile
    return @($roots | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)
}

# Chromium does not lock these files in a way other programs can see.
function Test-FileLocked($path) { return $false }

# -> @{ Id; Parent; Path } for every process of THIS user (never another one's).
function Get-ProcessTable {
    $uid = & /usr/bin/id -u
    foreach ($line in @(& /bin/ps -xww -U $uid -o 'pid=,ppid=,comm=')) {
        if ($line -match '^\s*(\d+)\s+(\d+)\s+(.+)$') {
            [pscustomobject]@{ Id = [int]$Matches[1]; Parent = [int]$Matches[2]; Path = $Matches[3] }
        }
    }
}

# The desktop app and the CLI copies it runs from inside its own profile. A
# standalone 'claude' (Homebrew, npm, ~/.local) is NOT matched.
function Get-AppPrefixes($root) {
    $p = @('/Applications/Claude.app/Contents/', (Join-Path $DtHome 'Applications/Claude.app/Contents/'))
    $roots = @($DtProfile)
    if ($root) { $roots += $root }
    foreach ($r in @($roots)) {
        $item = Get-Item -LiteralPath $r -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkTarget) { $roots += $item.ResolveLinkTarget($true).FullName }
    }
    foreach ($r in $roots) { $p += $r.TrimEnd('/') + '/' }
    return @($p | Select-Object -Unique)
}

function Test-AppPath($path, $prefixes) {
    foreach ($x in $prefixes) { if ($path.StartsWith($x, [StringComparison]::Ordinal)) { return $true } }
    return $false
}

# Under the app's folder but not the app: the updater (killing it mid-update
# breaks the app), Chrome's bridge and the crash reporter.
function Test-HelperToLeave($path) {
    return ($path -cmatch '/Squirrel\.framework/|/chrome-native-host$|/chrome_crashpad_handler$')
}

function Get-DesktopProcesses($root) {
    $all = @(Get-ProcessTable)
    $prefixes = @(Get-AppPrefixes $root)
    # An app run from somewhere else (Downloads, a disk image) counts too.
    foreach ($p in $all) {
        if ($p.Path -cmatch '^(.*/Claude\.app/Contents/)MacOS/Claude$') { $prefixes += $Matches[1] }
    }
    return @($all | Where-Object { (Test-AppPath $_.Path $prefixes) -and -not (Test-HelperToLeave $_.Path) })
}

function Get-RunningDataRoot {
    if (@(Get-DesktopProcesses $null).Count -eq 0) { return $null }
    foreach ($line in @(& /bin/ps -axwwo 'command=')) {
        if ($line -notmatch '^/.*?/Claude\.app/Contents/') { continue }
        if ($line -notmatch '--user-data-dir=(.+?)(?= --|$)') { continue }
        $dir = $Matches[1].Trim('"').TrimEnd('/')
        if ((Test-Path $dir) -and (Test-RootHasProfile $dir)) { return $dir }
    }
    return $null
}

# Closing the app ends everything it started, so running this from a terminal
# inside Claude would kill the switch half way through.
function Test-InsideClaude($root) {
    $table = @{}
    foreach ($p in @(Get-ProcessTable)) { $table[$p.Id] = $p }
    $prefixes = Get-AppPrefixes $root
    $id = $PID
    for ($i = 0; $i -lt 40 -and $table.ContainsKey($id); $i++) {
        if (Test-AppPath $table[$id].Path $prefixes) { return $true }
        $id = $table[$id].Parent
    }
    return $false
}

# -- Stopping / starting the app -----------------------------------------------
# Ask the app to quit (SIGTERM, so it saves its data), force it only if it
# does not.
function Stop-Claude($root) {
    if (Test-InsideClaude $root) {
        Write-Host "This is running inside the Claude app. Run it from Terminal instead." -ForegroundColor Red
        return $false
    }
    for ($i = 0; $i -lt 60; $i++) {
        $procs = @(Get-DesktopProcesses $root)
        if ($procs.Count -eq 0) { return $true }
        if ($i -eq 0) {
            $main = @($procs | Where-Object { $_.Path.EndsWith('/Claude.app/Contents/MacOS/Claude') })
            foreach ($p in $main) { & /bin/kill -TERM $p.Id 2>$null }
        } elseif ($i -ge 30) {
            foreach ($p in $procs) { & /bin/kill -KILL $p.Id 2>$null }
        }
        Start-Sleep -Milliseconds 500
    }
    [void](Start-Claude)      # do not leave the app closed when giving up
    return $false
}

function Start-Claude {
    & /usr/bin/open -b $DtBundleId 2>$null
    return ($LASTEXITCODE -eq 0)
}

# -- Copying a profile ---------------------------------------------------------
# Saved copies hold live logins: keep the store readable by this user only.
function Protect-Store {
    if (Test-Path $DtStore) { & /bin/chmod 700 $DtStore }
}

# The trailing slashes make rsync work INSIDE a symlinked profile folder
# instead of replacing the link.
function Copy-ClaudeProfile($source, $destination, $prune) {
    if (-not (Test-Path (Join-Path $source 'config.json')) -and -not (Test-RootHasProfile $source)) {
        return $false                      # never mirror an empty folder over data
    }
    New-Item -ItemType Directory -Force -Path $destination | Out-Null
    Protect-Store
    $a = @('-a', '--delete', '--exclude=.user-data-left*', '--exclude=Singleton*')
    foreach ($x in $DtExcludeDirs) { $a += "--exclude=$x" }
    & /usr/bin/rsync @a ($source.TrimEnd('/') + '/') ($destination.TrimEnd('/') + '/')
    if ($LASTEXITCODE -ne 0) { return $false }
    Get-ChildItem -Path $destination -Force -Filter 'Singleton*' -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
    if ($prune) {                          # saved copies only, never the live profile
        Get-ChildItem -LiteralPath $destination -Force -ErrorAction SilentlyContinue |
            Where-Object { $DtExcludeDirs -ccontains $_.Name } |
            ForEach-Object { [void](Remove-TreeHard $_.FullName) }
    }
    return $true
}

function Remove-TreeHard($path) {
    if (-not (Test-Path -LiteralPath $path)) { return $true }
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
    return (-not (Test-Path -LiteralPath $path))
}

# -- Reading the sign-in state -------------------------------------------------
function Get-SafeStoragePassword {
    $out = & /usr/bin/security find-generic-password -w -s 'Claude Safe Storage' -a 'Claude Key' 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return [string]$out
}

# Chromium's macOS scheme: PBKDF2-SHA1(password, "saltysalt", 1003) -> AES-128
# key. One key for all profiles; asked for once per run, even if refused.
$script:DtKeyAsked = $false
$script:DtKey      = $null
function Get-AesKey($root) {
    if (-not $script:DtKeyAsked) {
        $script:DtKeyAsked = $true
        $pw = Get-SafeStoragePassword
        if ($pw) {
            $script:DtKey = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
                $pw, [System.Text.Encoding]::ASCII.GetBytes('saltysalt'), 1003,
                [System.Security.Cryptography.HashAlgorithmName]::SHA1, 16)
        } else {
            Write-Host "Could not read 'Claude Safe Storage' from the Keychain - accounts can't be verified." -ForegroundColor Yellow
        }
    }
    return $script:DtKey
}

# "v10" + AES-128-CBC with an IV of 16 spaces.
function Get-BlobPlainText($blob, $key) {
    if (-not $blob -or -not $key) { return $null }
    $aes = $null
    try {
        [byte[]]$bytes = [Convert]::FromBase64String($blob)
        if ($bytes.Length -lt 19 -or [System.Text.Encoding]::ASCII.GetString($bytes, 0, 3) -ne 'v10') { return $null }
        [byte[]]$iv = [System.Text.Encoding]::ASCII.GetBytes(' ' * 16)
        [byte[]]$cipher = $bytes[3..($bytes.Length - 1)]
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Key = $key
        $plain = $aes.DecryptCbc($cipher, $iv, [System.Security.Cryptography.PaddingMode]::PKCS7)
        return [System.Text.Encoding]::UTF8.GetString($plain)
    } catch { return $null }
    finally { if ($aes) { $aes.Dispose() } }
}

# Without the Keychain: do two profiles record the same account?
function Get-ProfileAccountId($root) {
    try { return [string]((Get-Content (Join-Path $root 'config.json') -Raw -ErrorAction Stop | ConvertFrom-Json).lastKnownAccountUuid) } catch { return '' }
}
function Test-SameAccount($rootA, $rootB) {
    $a = Get-ProfileAccountId $rootA
    $b = Get-ProfileAccountId $rootB
    if (-not $a -or -not $b) { return $true }       # app did not record it
    return ($a -eq $b)
}

# Which saved account the live profile belongs to, when its email could not be
# verified online. The app's own account id wins over the switcher's marker.
#   -> @{ Account; Foreign }  (Foreign = signed in as an account not saved)
function Resolve-UnverifiedAccount($accounts, $root, $marker) {
    $res = [pscustomobject]@{ Account = $null; Foreign = $false }
    $id = Get-ProfileAccountId $root
    if ($id) {
        $same = @($accounts | Where-Object { (Get-ProfileAccountId $_.Profile) -eq $id })
        $res.Account = @($same | Where-Object { $_.Email -eq $marker }) + $same | Select-Object -First 1
        if (-not $res.Account) {
            # A marked copy that records no account id can't be told apart.
            $res.Account = $accounts | Where-Object { $_.Email -eq $marker -and -not (Get-ProfileAccountId $_.Profile) } | Select-Object -First 1
        }
        $res.Foreign = -not $res.Account
    } elseif ($marker) {
        $res.Account = $accounts | Where-Object { $_.Email -eq $marker } | Select-Object -First 1
    }
    return $res
}

# -> a reason not to save the live profile under a typed (unverified) email.
function Get-SaveConflict($accounts, $root, $email) {
    $id = Get-ProfileAccountId $root
    if (-not $id) { return $null }
    $ownCopy = @($accounts | Where-Object { $_.Email -eq $email -and (Get-ProfileAccountId $_.Profile) -eq $id }).Count -gt 0
    foreach ($a in @($accounts)) {
        $other = Get-ProfileAccountId $a.Profile
        if (-not $other) { continue }
        if ($a.Email -eq $email -and $other -ne $id) { return "the saved copy of $email belongs to a different account than the app is signed in to" }
        if (-not $ownCopy -and $a.Email -ne $email -and $other -eq $id) { return "the app is signed in to the account already saved as $($a.Email)" }
    }
    return $null
}
