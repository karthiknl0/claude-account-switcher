# Automated test for the macOS DESKTOP switcher. It cannot drive the real Claude
# app or read the real Keychain, so it builds a look-alike profile (behind a
# symlink, like a profile moved to another disk) with the same encryption and a
# made-up Keychain password, and points HOME at it. It starts, stops and reads
# nothing belonging to the real app.
#
#   pwsh tests/desktop-mac.tests.ps1
$repo  = Split-Path $PSScriptRoot -Parent
$fails = 0
function Check($name, $cond) {
    if ($cond) { Write-Host "  ok    $name" -ForegroundColor Green }
    else { Write-Host "  FAIL  $name" -ForegroundColor Red; $script:fails++ }
}
function Put($path, $text) {
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [System.IO.File]::WriteAllText($path, $text)
}
if (-not ((Test-Path variable:IsMacOS) -and $IsMacOS)) { Write-Host "macOS only - skipped."; exit 0 }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('cas-mac-' + [Guid]::NewGuid().ToString('N'))
$env:USERPROFILE = Join-Path $work 'home'
. (Join-Path $repo 'src/desktop-common.ps1')

function Get-SafeStoragePassword { return 'made-up-password' }
$key = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2('made-up-password',
    [System.Text.Encoding]::ASCII.GetBytes('saltysalt'), 1003, [System.Security.Cryptography.HashAlgorithmName]::SHA1, 16)
function New-Blob($json) {
    $aes = [System.Security.Cryptography.Aes]::Create(); $aes.Key = $key
    [byte[]]$c = $aes.EncryptCbc([System.Text.Encoding]::UTF8.GetBytes($json),
        [System.Text.Encoding]::ASCII.GetBytes(' ' * 16), [System.Security.Cryptography.PaddingMode]::PKCS7)
    return [Convert]::ToBase64String([byte[]]([System.Text.Encoding]::ASCII.GetBytes('v10') + $c))
}

try {
    $real = Join-Path $work 'otherdisk/claude-app'
    New-Item -ItemType Directory -Force -Path $real, (Split-Path $DtProfile) | Out-Null
    New-Item -ItemType SymbolicLink -Path $DtProfile -Target $real | Out-Null
    $cfg = '{"lastKnownAccountUuid":"acct-a","oauth:tokenCacheV2":"' + (New-Blob '{"g":{"token":"tok-a"}}') + '"}'
    Put (Join-Path $real 'config.json') $cfg
    Put (Join-Path $real 'Cookies') 'cookie-db'
    Put (Join-Path $real 'Local Storage/leveldb/000003.log') 'ls'
    Put (Join-Path $real 'Cache/data_0') 'cache'
    Put (Join-Path $real 'claude-code/1.0/claude') 'bundled-cli'
    Put (Join-Path $real 'claude-code-fixed/a') 'bundled-cli'
    Put (Join-Path $real 'side-session-notes/n.md') 'notes'
    Put (Join-Path $real 'SingletonLock') 'x'

    Write-Host "Desktop switcher tests (macOS)" -ForegroundColor Cyan
    Check 'finds the profile'                         ((Get-DataRootCandidates) -contains $DtProfile)
    Check 'both the link and its target count as the app' ((Get-AppPrefixes $DtProfile) -contains ($DtProfile + '/') -and @(Get-AppPrefixes $DtProfile | Where-Object { $_.EndsWith('/otherdisk/claude-app/') }).Count -eq 1)
    $px = Get-AppPrefixes $DtProfile
    Check 'the app and its bundled CLI are recognised' ((Test-AppPath '/Applications/Claude.app/Contents/MacOS/Claude' $px) -and (Test-AppPath ($DtProfile + '/claude-code/1.0/claude.app/Contents/MacOS/claude') $px))
    Check 'a standalone CLI is left alone'            (-not (Test-AppPath '/opt/homebrew/bin/claude' $px) -and -not (Test-AppPath (Join-Path $DtHome '.local/share/claude/claude.app/Contents/MacOS/claude') $px))

    $s = Get-ProfileState $DtProfile
    Check 'reads the sign-in (PBKDF2 + AES-CBC)'      ($s.State -eq 'SIGNEDIN' -and $s.Token -eq 'tok-a')

    $acct = Join-Path $DtStore 'a@x.com'
    $snap = Join-Path $acct 'profile'
    Check 'snapshot copy succeeds'                    (Copy-ClaudeProfile $DtProfile $snap $true)
    Put (Join-Path $acct 'meta.json') '{"email":"a@x.com"}'
    Check 'snapshot has the sign-in and storage'      ((Test-Path (Join-Path $snap 'Cookies')) -and (Test-Path (Join-Path $snap 'Local Storage/leveldb/000003.log')) -and (Get-ProfileState $snap).Token -eq 'tok-a')
    Check 'snapshot leaves out caches, CLI, notes, locks' (-not (Test-Path (Join-Path $snap 'Cache')) -and -not (Test-Path (Join-Path $snap 'claude-code')) -and -not (Test-Path (Join-Path $snap 'claude-code-fixed')) -and -not (Test-Path (Join-Path $snap 'side-session-notes')) -and -not (Test-Path (Join-Path $snap 'SingletonLock')))
    Check 'the store is private to this user'         ((& /usr/bin/stat -f '%Lp' $DtStore) -eq '700')
    Check 'saved account is listed as signed in'      (@(Get-SavedAccounts)[0].State -eq 'SIGNEDIN')

    Put (Join-Path $real 'config.json') '{"lastKnownAccountUuid":"acct-b"}'
    Put (Join-Path $real 'Local Storage/leveldb/other.log') 'other'
    Check 'another account is told apart without the Keychain' (-not (Test-SameAccount $DtProfile $snap))
    Check 'restore copy succeeds'                     (Copy-ClaudeProfile $snap $DtProfile)
    Check 'restore brings the sign-in back'           ((Get-ProfileState $DtProfile).Token -eq 'tok-a')
    Check 'restore removes the other account''s files' (-not (Test-Path (Join-Path $real 'Local Storage/leveldb/other.log')))
    Check 'restore keeps the CLI and notes'           ((Test-Path (Join-Path $real 'claude-code/1.0/claude')) -and (Test-Path (Join-Path $real 'claude-code-fixed/a')) -and (Test-Path (Join-Path $real 'side-session-notes/n.md')))
    Check 'the profile is still a symlink'            ([bool](Get-Item -LiteralPath $DtProfile -Force).LinkTarget)

    New-Item -ItemType Directory -Force -Path (Join-Path $work 'empty') | Out-Null
    Check 'an empty folder is never mirrored over data' (-not (Copy-ClaudeProfile (Join-Path $work 'empty') $snap $true) -and (Get-ProfileState $snap).Token -eq 'tok-a')

    # Which account is this, when the email can't be verified?
    $snapB = Join-Path $work 'snapB'
    Put (Join-Path $snapB 'config.json') '{"lastKnownAccountUuid":"acct-b"}'
    $two = @([pscustomobject]@{ Email = 'a@x.com'; Profile = $snap }, [pscustomobject]@{ Email = 'b@x.com'; Profile = $snapB })
    $r = Resolve-UnverifiedAccount $two $DtProfile 'b@x.com'
    Check 'the app''s account id wins over a stale marker' ($r.Account.Email -eq 'a@x.com' -and -not $r.Foreign)
    $r = Resolve-UnverifiedAccount @($two[1]) $DtProfile ''
    Check 'an unsaved account is flagged, even with no marker' ($r.Foreign -and -not $r.Account)
    Check 'cannot save over another account''s copy'   ([bool](Get-SaveConflict $two $DtProfile 'b@x.com'))
    Check 'cannot save one account twice'              ([bool](Get-SaveConflict $two $DtProfile 'c@x.com'))
    Check 're-saving the same account is allowed'      (-not (Get-SaveConflict $two $DtProfile 'a@x.com'))
    $snapA2 = Join-Path $work 'snapA2'; $none = Join-Path $work 'snapNone'
    Put (Join-Path $snapA2 'config.json') '{"lastKnownAccountUuid":"acct-a"}'
    Put (Join-Path $none 'config.json') '{}'
    $dup = @($two) + [pscustomobject]@{ Email = 'old@x.com'; Profile = $snapA2 }
    Check 're-saving works even with a duplicate copy'  (-not (Get-SaveConflict $dup $DtProfile 'a@x.com'))
    $r = Resolve-UnverifiedAccount @([pscustomobject]@{ Email = 'n@x.com'; Profile = $none }) $DtProfile 'n@x.com'
    Check 'a marked copy without an account id is kept' ($r.Account.Email -eq 'n@x.com' -and -not $r.Foreign)
    Check 'updater and helpers are not killed'         ((Test-HelperToLeave '/Applications/Claude.app/Contents/Frameworks/Squirrel.framework/Resources/ShipIt') -and (Test-HelperToLeave '/Applications/Claude.app/Contents/Helpers/chrome-native-host') -and -not (Test-HelperToLeave '/Applications/Claude.app/Contents/MacOS/Claude'))
    Put (Join-Path $snap 'claude-code/old') 'x'
    [void](Copy-ClaudeProfile $DtProfile $snap $true)
    Check 'excluded leftovers are pruned from a saved copy' (-not (Test-Path (Join-Path $snap 'claude-code')) -and (Test-Path (Join-Path $real 'claude-code/1.0/claude')))

    Clear-ClaudeProfile $DtProfile
    Check 'clear removes the sign-in'                 (-not (Test-Path (Join-Path $real 'config.json')) -and -not (Test-Path (Join-Path $real 'Cookies')))
    Check 'clear keeps the CLI, notes and the symlink' ((Test-Path (Join-Path $real 'claude-code/1.0/claude')) -and (Test-Path (Join-Path $real 'side-session-notes/n.md')) -and [bool](Get-Item -LiteralPath $DtProfile -Force).LinkTarget)
    Check 'saved snapshot survives the clear'         ((Get-ProfileState $snap).Token -eq 'tok-a')

    $script:DtKeyAsked = $false; $script:DtKey = $null
    function Get-SafeStoragePassword { return $null }
    Check 'Keychain refused -> "cannot tell"'         ((Get-ProfileState $snap).State -eq 'UNKNOWN')
}
finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
Write-Host ""
if ($fails) { Write-Host "$fails check(s) FAILED" -ForegroundColor Red; exit 1 }
Write-Host "All macOS desktop checks passed." -ForegroundColor Green
exit 0
