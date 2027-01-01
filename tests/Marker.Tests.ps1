BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')

    function script:New-TestFolder {
        param([string]$Kind = 'pair', [string]$Local, [string]$Id = (New-FolderId))
        @{ Kind = $Kind; Name = 'Nh' + [char]0x1EA1 + 'c'; Local = $Local; RemotePath = 'PC-Mirror/Nh' + [char]0x1EA1 + 'c'; Id = $Id }
    }
    $script:now = [datetime]'2026-11-20T10:00:00'
}

Describe 'Marker names and ids' {
    It 'maps kinds to file names' {
        Get-FolderMarkerName -Kind 'pair' | Should -Be '.pikpak-sync.json'
        Get-FolderMarkerName -Kind 'private' | Should -Be '.pikpak-encrypted.json'
    }
    It 'makes lower-case ids that validate' {
        $id = New-FolderId
        $id | Should -Be $id.ToLowerInvariant()
        Test-FolderId $id | Should -BeTrue
        Test-FolderId $id.ToUpperInvariant() | Should -BeTrue
        Test-FolderId 'abc' | Should -BeFalse
        Test-FolderId '' | Should -BeFalse
    }
    It 'M5: refuses an id with a trailing newline or text around it' {
        $id = New-FolderId
        Test-FolderId ($id + "`n") | Should -BeFalse
        Test-FolderId ($id + "`r`n") | Should -BeFalse
        Test-FolderId ("x`n" + $id) | Should -BeFalse
    }
}

Describe 'Folder markers' {
    It 'round-trips a marker with non-ASCII and spaces' {
        $dir = Join-Path $TestDrive ('Nh' + [char]0x1EA1 + 'c\New folder')
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $f = New-TestFolder -Local $dir
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        $m = Read-FolderMarker -Path $dir
        $m.Id | Should -Be $f.Id
        $m.Kind | Should -Be 'synced'
        $m.Name | Should -Be $f.Name
        $m.PikPak | Should -Be $f.RemotePath
        $m.LastPath | Should -Be $dir
        $m.Updated | Should -Be '2026-11-20'
        $m.FileKind | Should -Be 'pair'
        $bytes = [IO.File]::ReadAllBytes($m.File)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        ((Get-Item -LiteralPath $m.File -Force).Attributes -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
    }

    It 'writes keys in the documented order' {
        $t = ConvertTo-MarkerText -Folder (New-TestFolder -Local 'D:\X') -Now $script:now
        $keys = @((ConvertFrom-Json $t).PSObject.Properties.Name)
        $keys -join ',' | Should -Be 'app,version,id,kind,name,pikpak,lastPath,updated'
    }

    It 'returns $null when there is no marker' {
        Read-FolderMarker -Path $TestDrive | Should -BeNullOrEmpty
    }

    It 'reads empty, truncated, non-JSON and bad-id markers as Invalid' {
        $good = ConvertTo-MarkerText -Folder (New-TestFolder -Local 'D:\X') -Now $script:now
        $cases = @(
            '',
            $good.Substring(0, 30),
            'hello world',
            ($good -replace '"id":\s*"[^"]+"', '"id": "not-a-guid"')
        )
        $n = 0
        foreach ($c in $cases) {
            $n++
            $dir = Join-Path $TestDrive "bad$n"
            New-Item -ItemType Directory -Path $dir | Out-Null
            [IO.File]::WriteAllText((Join-Path $dir '.pikpak-sync.json'), $c, (New-Object Text.UTF8Encoding $false))
            $m = Read-FolderMarker -Path $dir
            $m.Invalid | Should -BeTrue
            $m.File | Should -Be (Join-Path $dir '.pikpak-sync.json')
        }
        (ConvertFrom-MarkerText $good).Invalid | Should -BeNullOrEmpty
        (ConvertFrom-MarkerText ($good -replace 'pikpak-mirror', 'other')).Invalid | Should -BeTrue
    }

    It 'prefers the encrypted file when both exist' {
        $dir = Join-Path $TestDrive 'both'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $a = New-TestFolder -Kind 'pair' -Local $dir
        $b = New-TestFolder -Kind 'private' -Local $dir
        [IO.File]::WriteAllText((Join-Path $dir '.pikpak-sync.json'), (ConvertTo-MarkerText -Folder $a -Now $script:now), (New-Object Text.UTF8Encoding $false))
        [IO.File]::WriteAllText((Join-Path $dir '.pikpak-encrypted.json'), (ConvertTo-MarkerText -Folder $b -Now $script:now), (New-Object Text.UTF8Encoding $false))
        $m = Read-FolderMarker -Path $dir
        $m.Id | Should -Be $b.Id
        $m.FileKind | Should -Be 'private'
    }

    It 'Write-FolderMarker switches file name with the kind and deletes the other' {
        $dir = Join-Path $TestDrive 'switch'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $f = New-TestFolder -Kind 'pair' -Local $dir
        Write-FolderMarker -Folder $f -Now $script:now | Out-Null
        $f.Kind = 'private'
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        [IO.File]::Exists((Join-Path $dir '.pikpak-sync.json')) | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dir '.pikpak-encrypted.json') | Should -BeTrue
        (Read-FolderMarker -Path $dir).Kind | Should -Be 'encrypted'
    }

    It 'Write-FolderMarker refuses another id without -Force' {
        $dir = Join-Path $TestDrive 'other'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $f = New-TestFolder -Local $dir
        Write-FolderMarker -Folder $f -Now $script:now | Out-Null
        $g = New-TestFolder -Local $dir
        { Write-FolderMarker -Folder $g -Now $script:now } | Should -Throw
        (Read-FolderMarker -Path $dir).Id | Should -Be $f.Id
        Write-FolderMarker -Folder $g -Now $script:now -Force | Should -BeTrue
        (Read-FolderMarker -Path $dir).Id | Should -Be $g.Id
    }

    It 'Write-FolderMarker throws when the folder has no Id' {
        $dir = Join-Path $TestDrive 'noid'
        New-Item -ItemType Directory -Path $dir | Out-Null
        { Write-FolderMarker -Folder (New-TestFolder -Local $dir -Id '') -Now $script:now } | Should -Throw
    }

    It 'Write-FolderMarker does not rewrite when only updated differs' {
        $dir = Join-Path $TestDrive 'same'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $f = New-TestFolder -Local $dir
        Write-FolderMarker -Folder $f -Now $script:now | Out-Null
        $file = Join-Path $dir '.pikpak-sync.json'
        (Get-Item -LiteralPath $file -Force).LastWriteTime = [datetime]'2020-01-01T00:00:00'
        $before = (Get-Item -LiteralPath $file -Force).LastWriteTime
        Write-FolderMarker -Folder $f -Now $script:now.AddDays(5) | Should -BeFalse
        (Get-Item -LiteralPath $file -Force).LastWriteTime | Should -Be $before
        # a changed field does rewrite
        $f.Name = 'Renamed'
        Write-FolderMarker -Folder $f -Now $script:now.AddDays(5) | Should -BeTrue
        (Read-FolderMarker -Path $dir).Updated | Should -Be '2026-11-25'
    }

    It 'leaves lastPath out for a folder inside an encrypted folder (InEncrypted), and still sees it as matching' {
        # its readable ID file syncs to PikPak: a lastPath would name the encrypted folder in plain text
        $dir = Join-Path $TestDrive 'inenc'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $f = New-TestFolder -Local $dir
        $f.InEncrypted = $true
        $text = ConvertTo-MarkerText -Folder $f -Now $script:now
        ($text | ConvertFrom-Json).PSObject.Properties.Name | Should -Not -Contain 'lastPath'
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        $m = Read-FolderMarker -Path $dir
        $m.LastPath | Should -BeNullOrEmpty
        $m.Id | Should -Be $f.Id
        Write-FolderMarker -Folder $f -Now $script:now.AddDays(1) | Should -BeFalse
        # a marker written before (with lastPath) is rewritten without it
        $g = New-TestFolder -Local $dir -Id $f.Id
        Write-FolderMarker -Folder $g -Now $script:now | Should -BeTrue
        (Read-FolderMarker -Path $dir).LastPath | Should -Be $dir
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        (Read-FolderMarker -Path $dir).LastPath | Should -BeNullOrEmpty
    }

    It 'M6: Write-FolderMarker writes through a temp file and leaves none behind' {
        $dir = Join-Path $TestDrive 'atomic'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $f = New-TestFolder -Local $dir
        # a temp file left by an interrupted earlier write is replaced, not a reason to fail
        [IO.File]::WriteAllText((Join-Path $dir '.pikpak-sync.json.tmp'), 'stale', (New-Object Text.UTF8Encoding $false))
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        $f.Name = 'Renamed'
        Write-FolderMarker -Folder $f -Now $script:now | Should -BeTrue
        @(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object { $_.Name }) | Should -Be @('.pikpak-sync.json')
        $file = Join-Path $dir '.pikpak-sync.json'
        ((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
        $bytes = [IO.File]::ReadAllBytes($file)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        (Read-FolderMarker -Path $dir).Name | Should -Be 'Renamed'
    }

    It 'C1: Remove-FolderMarkerFile deletes one kind of marker (hidden too) and says whether there was one' {
        $dir = Join-Path $TestDrive 'remove'
        New-Item -ItemType Directory -Path $dir | Out-Null
        $null = Write-FolderMarker -Folder (New-TestFolder -Kind 'private' -Local $dir) -Now $script:now
        Remove-FolderMarkerFile -Path $dir -Kind 'pair' | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $dir '.pikpak-encrypted.json') | Should -BeTrue
        Remove-FolderMarkerFile -Path $dir -Kind 'private' | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $dir '.pikpak-encrypted.json') | Should -BeFalse
        Remove-FolderMarkerFile -Path $dir -Kind 'private' | Should -BeFalse
    }
}

Describe 'Find-NestedMarkers' {
    It 'lists markers below the top only' {
        $top = Join-Path $TestDrive 'nest'
        $sub = Join-Path $top 'a\b'
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
        Write-FolderMarker -Folder (New-TestFolder -Local $top) -Now $script:now | Out-Null
        $inner = New-TestFolder -Kind 'private' -Local $sub
        Write-FolderMarker -Folder $inner -Now $script:now | Out-Null
        $r = Find-NestedMarkers -Path $top
        $r.Complete | Should -BeTrue
        @($r.Items).Count | Should -Be 1
        $r.Items[0].Path | Should -Be $sub
        $r.Items[0].Marker.Id | Should -Be $inner.Id
    }

    It 'reports incomplete when the time limit is hit' {
        $top = Join-Path $TestDrive 'nest2'
        New-Item -ItemType Directory -Path (Join-Path $top 'x') -Force | Out-Null
        $r = Find-NestedMarkers -Path $top -MaxSeconds 0
        $r.Complete | Should -BeFalse
    }

    It 'reports incomplete when a directory could not be read' {
        $top = Join-Path $TestDrive 'nest3'
        $locked = Join-Path $top 'locked'
        New-Item -ItemType Directory -Path $locked -Force | Out-Null
        $acl = Get-Acl -LiteralPath $locked
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $locked -AclObject $acl
        try {
            $r = Find-NestedMarkers -Path $top
            $r.Complete | Should -BeFalse
        }
        finally {
            $acl = Get-Acl -LiteralPath $locked
            $null = $acl.RemoveAccessRule($rule)
            Set-Acl -LiteralPath $locked -AclObject $acl
        }
    }
}

Describe 'Marker: Find-SetUpFolders' {
    It 'an ID file with set true decides the kind, one with set false is not set up even with a top marker' {
        $top = Join-Path $TestDrive 'setup1'
        $a = Join-Path $top 'A'; $b = Join-Path $top 'B'; $c = Join-Path $top 'C'
        foreach ($d in @($a, $b, $c)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Write-FolderMarker -Folder (New-TestFolder -Local $top) -Now $script:now | Out-Null
        Write-DirectoryId -Path $top -Id (New-FolderId) -Kind 'pair' -Set $true | Out-Null
        $idA = (New-FolderId).ToUpperInvariant()
        Write-DirectoryId -Path $a -Id $idA -Kind 'private' -Set $true | Out-Null
        # a stale synced marker in A does not change what its ID file says
        Write-FolderMarker -Folder (New-TestFolder -Local $a) -Now $script:now | Out-Null
        Write-DirectoryId -Path $b -Id (New-FolderId) -Kind 'pair' -Set $false | Out-Null
        Write-FolderMarker -Folder (New-TestFolder -Local $b) -Now $script:now | Out-Null
        $mc = New-TestFolder -Kind 'private' -Local $c -Id ((New-FolderId).ToUpperInvariant())
        Write-FolderMarker -Folder $mc -Now $script:now | Out-Null

        $r = Find-SetUpFolders -Path $top
        $r.Complete | Should -BeTrue
        $items = @($r.Items | Sort-Object { $_.Path })
        $items.Count | Should -Be 2
        $items[0].Path | Should -Be $a
        $items[0].Kind | Should -Be 'private'
        $items[0].Id | Should -BeExactly $idA.ToLowerInvariant()
        $items[0].Name | Should -Be ('Nh' + [char]0x1EA1 + 'c')
        $items[1].Path | Should -Be $c
        $items[1].Kind | Should -Be 'private'
        $items[1].Id | Should -BeExactly $mc.Id.ToLowerInvariant()
    }

    It 'reads a synced top marker as pair, ignores an invalid one and an ID file without a kind falls back to the marker' {
        $top = Join-Path $TestDrive 'setup2'
        $p = Join-Path $top 'P'; $bad = Join-Path $top 'Bad'; $nk = Join-Path $top 'NoKind'
        foreach ($d in @($p, $bad, $nk)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        $mp = New-TestFolder -Local $p
        Write-FolderMarker -Folder $mp -Now $script:now | Out-Null
        [IO.File]::WriteAllText((Join-Path $bad '.pikpak-sync.json'), 'not json')
        [IO.File]::WriteAllText((Join-Path $nk '.pikpak-id'), ('{"id":"' + (New-FolderId) + '","kind":"other","set":true}'))
        $mn = New-TestFolder -Kind 'private' -Local $nk
        Write-FolderMarker -Folder $mn -Now $script:now | Out-Null
        $r = Find-SetUpFolders -Path $top
        $items = @($r.Items | Sort-Object { $_.Path })
        $items.Count | Should -Be 2
        $items[0].Path | Should -Be $nk
        $items[0].Kind | Should -Be 'private'
        $items[0].Id | Should -Be $mn.Id
        $items[1].Path | Should -Be $p
        $items[1].Kind | Should -Be 'pair'
        $items[1].Id | Should -Be $mp.Id
    }

    It 'finds non-ASCII folder names intact' {
        $top = Join-Path $TestDrive 'setup3'
        $name = 'Nh' + [char]0x1EA1 + 'c'
        $d = Join-Path $top ('x\' + $name)
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        $id = New-FolderId
        Write-DirectoryId -Path $d -Id $id -Kind 'pair' -Set $true | Out-Null
        $r = Find-SetUpFolders -Path $top
        @($r.Items).Count | Should -Be 1
        $r.Items[0].Path | Should -BeExactly $d
        $r.Items[0].Kind | Should -Be 'pair'
        $r.Items[0].Id | Should -Be $id
        $r.Items[0].Name | Should -BeNullOrEmpty
    }

    It 'does not follow a junction and reports Complete false after MaxSeconds' {
        $top = Join-Path $TestDrive 'setup4'
        $out = Join-Path $TestDrive 'setup4-outside\Lock'
        New-Item -ItemType Directory -Path $top -Force | Out-Null
        New-Item -ItemType Directory -Path $out -Force | Out-Null
        Write-DirectoryId -Path $out -Id (New-FolderId) -Kind 'private' -Set $true | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $top 'J') -Target (Split-Path $out) | Out-Null
        $r = Find-SetUpFolders -Path $top
        $r.Complete | Should -BeTrue
        @($r.Items).Count | Should -Be 0
        (Find-SetUpFolders -Path $top -MaxSeconds 0).Complete | Should -BeFalse
    }

    It 'leaves out a folder whose ID file cannot be read, never guessing from its top marker, and reports incomplete' {
        $top = Join-Path $TestDrive 'setup5'
        $busy = Join-Path $top 'Busy'; $ok = Join-Path $top 'Ok'
        foreach ($d in @($busy, $ok)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Write-DirectoryId -Path $busy -Id (New-FolderId) -Kind 'pair' -Set $false | Out-Null
        Write-FolderMarker -Folder (New-TestFolder -Kind 'private' -Local $busy) -Now $script:now | Out-Null
        $mo = New-TestFolder -Local $ok
        Write-FolderMarker -Folder $mo -Now $script:now | Out-Null
        $file = Join-Path $busy '.pikpak-id'
        $h = [IO.File]::Open($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { $r = Find-SetUpFolders -Path $top }
        finally { $h.Dispose() }
        $r.Complete | Should -BeFalse
        @($r.Items).Count | Should -Be 1
        $r.Items[0].Path | Should -Be $ok
        $r.Items[0].Id | Should -Be $mo.Id
    }

    It 'reports incomplete when a directory could not be listed' {
        $top = Join-Path $TestDrive 'setup6'
        $locked = Join-Path $top 'locked'
        New-Item -ItemType Directory -Path $locked -Force | Out-Null
        $acl = Get-Acl -LiteralPath $locked
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $locked -AclObject $acl
        try {
            $r = Find-SetUpFolders -Path $top
            $r.Complete | Should -BeFalse
            @($r.Items).Count | Should -Be 0
        }
        finally {
            $acl = Get-Acl -LiteralPath $locked
            $null = $acl.RemoveAccessRule($rule)
            Set-Acl -LiteralPath $locked -AclObject $acl
        }
    }
}

Describe 'Marker: Get-FolderTreeLevel' {
    BeforeAll {
        function script:New-TreeCfg {
            param([string[]]$Pairs = @(), [hashtable[]]$PairEntries = @(), [string[]]$Private = @())
            $pl = New-Object System.Collections.Generic.List[hashtable]
            foreach ($p in $Pairs) { $pl.Add(@{ Name = ('P' + $pl.Count); Local = $p }) }
            foreach ($e in $PairEntries) { $pl.Add($e) }
            $vl = New-Object System.Collections.Generic.List[hashtable]
            foreach ($p in $Private) { $vl.Add(@{ Name = ('V' + $vl.Count); Path = $p }) }
            @{ Pairs = $pl.ToArray(); PrivatePaths = $vl.ToArray() }
        }
        function script:New-Dirs {
            param([string]$Base, [string[]]$Names)
            foreach ($n in $Names) { New-Item -ItemType Directory -Path (Join-Path $Base $n) -Force | Out-Null }
        }
        function script:Get-Names { param($R) @($R.Children | ForEach-Object { $_.Name }) }
        function script:Find-Child { param($R, [string]$Name) @($R.Children | Where-Object { $_.Name -eq $Name })[0] }
    }

    It 'lists directories only, sorted, never the ID file, markers or other files' {
        $parent = Join-Path $TestDrive 'tl1'
        New-Dirs $parent @('b', 'A', 'c')
        foreach ($f in @('.pikpak-id', '.pikpak-sync.json', '.pikpak-encrypted.json', 'x.txt')) {
            [IO.File]::WriteAllText((Join-Path $parent $f), 'x')
        }
        $r = Get-FolderTreeLevel -Config (New-TreeCfg) -Path $parent
        Get-Names $r | Should -Be @('A', 'b', 'c')
        $r.Complete | Should -BeTrue
        $r.More | Should -Be 0
        $r.Missing | Should -BeFalse
        $r.Unreadable | Should -BeFalse
        $r.Path | Should -Be $parent
    }

    It 'caps plain children at -Limit and counts the rest in More; set-up folders and folders holding one are always listed' {
        $parent = Join-Path $TestDrive 'tl2'
        $names = @(0..9 | ForEach-Object { 'd{0:000}' -f $_ })
        New-Dirs $parent $names
        New-Dirs $parent @('d008\Deep')
        $cfg = New-TreeCfg -PairEntries @(@{ Name = 'Stopped'; Local = (Join-Path $parent 'd009'); Stopped = $true }) `
            -Private @((Join-Path $parent 'd008\Deep'))
        $r = Get-FolderTreeLevel -Config $cfg -Path $parent -Limit 3
        Get-Names $r | Should -Be @('d000', 'd001', 'd002', 'd008', 'd009')
        $r.More | Should -Be 5
    }

    It 'a configured folder whose directory is gone is listed Missing, also through a missing folder on the way' {
        $parent = Join-Path $TestDrive 'tl3'
        New-Dirs $parent @('Here')
        $cfg = New-TreeCfg -Pairs @((Join-Path $parent 'Gone')) -Private @((Join-Path $parent 'Away\Lock'))
        $r = Get-FolderTreeLevel -Config $cfg -Path $parent
        Get-Names $r | Should -Be @('Away', 'Gone', 'Here')
        (Find-Child $r 'Away').Missing | Should -BeTrue
        (Find-Child $r 'Gone').Missing | Should -BeTrue
        (Find-Child $r 'Gone').HasChildren | Should -BeFalse
        (Find-Child $r 'Here').Missing | Should -BeFalse
    }

    It 'a missing path is Missing and lists only the forced children, spelled as in the config' {
        $parent = Join-Path $TestDrive 'tl3b'
        $cfg = New-TreeCfg -Private @((Join-Path $parent 'Sub\Lock'))
        $r = Get-FolderTreeLevel -Config $cfg -Path $parent
        $r.Missing | Should -BeTrue
        $r.Unreadable | Should -BeFalse
        Get-Names $r | Should -Be @('Sub')
        (Find-Child $r 'Sub').Missing | Should -BeTrue
    }

    It 'a junction is listed as a link and never entered' {
        $parent = Join-Path $TestDrive 'tl4'
        New-Dirs $parent @('Real\Inner')
        New-Item -ItemType Junction -Path (Join-Path $parent 'Loop') -Target $parent | Out-Null
        $r = Get-FolderTreeLevel -Config (New-TreeCfg) -Path $parent
        Get-Names $r | Should -Be @('Loop', 'Real')
        $loop = Find-Child $r 'Loop'
        $loop.Link | Should -BeTrue
        $loop.HasChildren | Should -BeFalse
        $loop.Missing | Should -BeFalse
        $loop.Unreadable | Should -BeFalse
        (Find-Child $r 'Real').Link | Should -BeFalse
        (Find-Child $r 'Real').HasChildren | Should -BeTrue
    }

    It 'an unreadable child is listed Unreadable' {
        $parent = Join-Path $TestDrive 'tl5'
        New-Dirs $parent @('ok\x', 'locked\y')
        $locked = Join-Path $parent 'locked'
        $acl = Get-Acl -LiteralPath $locked
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $locked -AclObject $acl
        try {
            $r = Get-FolderTreeLevel -Config (New-TreeCfg) -Path $parent
            Get-Names $r | Should -Be @('locked', 'ok')
            (Find-Child $r 'locked').Unreadable | Should -BeTrue
            (Find-Child $r 'locked').HasChildren | Should -BeFalse
            (Find-Child $r 'ok').Unreadable | Should -BeFalse
            (Find-Child $r 'ok').HasChildren | Should -BeTrue
            $r.Unreadable | Should -BeFalse
        }
        finally {
            $acl = Get-Acl -LiteralPath $locked
            $null = $acl.RemoveAccessRule($rule)
            Set-Acl -LiteralPath $locked -AclObject $acl
        }
    }

    It 'an unreadable path gives Unreadable and the forced children only' {
        $parent = Join-Path $TestDrive 'tl5b'
        New-Dirs $parent @('Plain', 'Docs')
        $cfg = New-TreeCfg -Pairs @((Join-Path $parent 'Docs'), (Join-Path $parent 'Ghost'))
        $acl = Get-Acl -LiteralPath $parent
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($me, 'ListDirectory', 'Deny')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $parent -AclObject $acl
        try {
            $r = Get-FolderTreeLevel -Config $cfg -Path $parent
            $r.Unreadable | Should -BeTrue
            $r.Complete | Should -BeFalse
            $r.Missing | Should -BeFalse
            Get-Names $r | Should -Be @('Docs', 'Ghost')
            (Find-Child $r 'Docs').Missing | Should -BeFalse
            (Find-Child $r 'Ghost').Missing | Should -BeTrue
        }
        finally {
            $acl = Get-Acl -LiteralPath $parent
            $null = $acl.RemoveAccessRule($rule)
            Set-Acl -LiteralPath $parent -AclObject $acl
        }
    }

    It 'Synced is true only when the index has the ID at this path; RecordedKind only for set:true of a folder not configured' {
        $parent = Join-Path $TestDrive 'tl6'
        New-Dirs $parent @('A', 'B', 'C', 'D')
        $a = Join-Path $parent 'A'; $b = Join-Path $parent 'B'; $c = Join-Path $parent 'C'
        $idA = New-FolderId; $idB = New-FolderId; $idC = New-FolderId
        Write-DirectoryId -Path $a -Id $idA -Kind 'pair' -Set $false | Out-Null
        Write-DirectoryId -Path $b -Id $idB -Kind 'private' -Set $true | Out-Null
        Write-DirectoryId -Path $c -Id $idC -Kind 'pair' -Set $true | Out-Null
        $index = New-OrdinalTable
        $index[$idA] = @{ Path = $a.ToUpperInvariant(); Flags = '00'; Kind = 'pair' }
        $index[$idB] = @{ Path = (Join-Path $parent 'elsewhere'); Flags = '00'; Kind = 'private' }
        $cfg = New-TreeCfg -Pairs @($c)
        $r = Get-FolderTreeLevel -Config $cfg -Path $parent -Index $index
        $ra = Find-Child $r 'A'; $rb = Find-Child $r 'B'; $rc = Find-Child $r 'C'; $rd = Find-Child $r 'D'
        $ra.Synced | Should -BeTrue
        $ra.RecordedKind | Should -BeNullOrEmpty
        $rb.Synced | Should -BeFalse
        $rb.RecordedKind | Should -Be 'private'
        $rc.Synced | Should -BeFalse
        $rc.RecordedKind | Should -BeNullOrEmpty
        $rd.Synced | Should -BeFalse
        $rd.RecordedKind | Should -BeNullOrEmpty
        (Get-FolderTreeLevel -Config $cfg -Path $parent).Children | ForEach-Object { $_.Synced | Should -BeFalse }
    }

    It 'HasChildren tells a folder with subfolders from one without' {
        $parent = Join-Path $TestDrive 'tl7'
        New-Dirs $parent @('Full\Sub', 'Empty')
        [IO.File]::WriteAllText((Join-Path $parent 'Empty\f.txt'), 'x')
        $r = Get-FolderTreeLevel -Config (New-TreeCfg) -Path $parent
        (Find-Child $r 'Full').HasChildren | Should -BeTrue
        (Find-Child $r 'Empty').HasChildren | Should -BeFalse
    }

    It 'leaves out the -Skip folders' {
        $parent = Join-Path $TestDrive 'tl8'
        New-Dirs $parent @('Keep', 'Hold', 'State')
        $r = Get-FolderTreeLevel -Config (New-TreeCfg) -Path $parent -Skip @(((Join-Path $parent 'hold') + '\'), (Join-Path $parent 'State'))
        Get-Names $r | Should -Be @('Keep')
    }

    It 'past MaxSeconds it reports Complete false and still lists the forced children' {
        $parent = Join-Path $TestDrive 'tl9'
        New-Dirs $parent @('a', 'b', 'Docs')
        $cfg = New-TreeCfg -Pairs @((Join-Path $parent 'Docs'), (Join-Path $parent 'Gone'))
        $r = Get-FolderTreeLevel -Config $cfg -Path $parent -MaxSeconds 0
        $r.Complete | Should -BeFalse
        Get-Names $r | Should -Be @('Docs', 'Gone')
        (Find-Child $r 'Docs').Missing | Should -BeFalse
        (Find-Child $r 'Docs').HasChildren | Should -BeTrue
        (Find-Child $r 'Docs').Synced | Should -BeFalse
        (Find-Child $r 'Gone').Missing | Should -BeTrue
    }

    It 'keeps non-ASCII names intact, and matches a configured entry spelled with another case and a trailing backslash' {
        $parent = Join-Path $TestDrive 'tl10'
        $name = 'Nh' + [char]0x1EA1 + 'c'
        New-Dirs $parent @($name, 'z')
        $cfg = New-TreeCfg -Pairs @(((Join-Path $parent $name).ToUpperInvariant() + '\'))
        $r = Get-FolderTreeLevel -Config $cfg -Path ($parent.ToLowerInvariant() + '\') -Limit 0
        Get-Names $r | Should -Be @($name)
        (Find-Child $r $name).Missing | Should -BeFalse
        $r.More | Should -Be 1
    }
}

Describe 'Get-RemoteMarker' {
    It 'maps exit <Code> to Found=<Found> Failed=<Failed>' -TestCases @(
        @{ Code = 0; Found = $true; Failed = $false }
        @{ Code = 3; Found = $false; Failed = $false }
        @{ Code = 4; Found = $false; Failed = $false }
        @{ Code = 1; Found = $false; Failed = $true }
    ) {
        param($Code, $Found, $Failed)
        $id = '0a1b2c3d-0000-4000-8000-0123456789ab'
        $json = ConvertTo-MarkerText -Folder (New-TestFolder -Local 'D:\X' -Id $id) -Now $script:now
        $script:capturedArgs = $null
        $script:mockCode = $Code
        $script:mockJson = $json
        Mock Invoke-RcloneOutput {
            $script:capturedArgs = $Arguments
            [pscustomobject]@{ ExitCode = $script:mockCode; Output = @($script:mockJson -split "`n") }
        }
        $r = Get-RemoteMarker -RemotePath 'pikpak:PC-Mirror/Music' -Kind 'pair' -LogFile (Join-Path $TestDrive 'r.log')
        $r.Found | Should -Be $Found
        $r.Failed | Should -Be $Failed
        if ($Found) { $r.Marker.Id | Should -Be $id } else { $r.Marker | Should -BeNullOrEmpty }
        $script:capturedArgs[0] | Should -Be 'cat'
        $script:capturedArgs[1] | Should -Be 'pikpak:PC-Mirror/Music/.pikpak-sync.json'
    }
}

Describe 'Test-RemoteRawPath' {
    It 'accepts a place below the mirror root' {
        foreach ($ok in @('D/Parent/enc-Locked', '_unconnected/zq9k2', 'd/x', 'D/a b/c.d')) { Test-RemoteRawPath -RawPath $ok | Should -BeTrue }
    }
    It 'refuses an empty path, empty or dot segments, outer spaces and path or wildcard characters' {
        foreach ($bad in @('', '   ', '/x', 'x/', 'x//y', '.', '..', 'a/./b', 'a/../b', ' x', 'x ', 'a/ b', 'a/b ', 'a\b', 'a:b', 'a*b', 'a?b', 'a"b', 'a<b', 'a>b', 'a|b')) {
            Test-RemoteRawPath -RawPath $bad | Should -BeFalse -Because ("'" + $bad + "'")
        }
    }
}

Describe 'Invoke-EncryptedFolderCopy' {
    BeforeEach {
        $script:cfg = @{
            StateDir = (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))); DailyBudgetGB = 1; MonthlyBudgetGB = 30
            PrivateRemote = 'private'; Remote = 'pikpak'; MirrorRoot = 'PC-Mirror'
        }
        $script:raw = 'D/Parent/enc-Locked'
        $script:toasts = New-Object System.Collections.Generic.List[string]
        $script:logs = New-Object System.Collections.Generic.List[string]
        $script:calls = New-Object System.Collections.Generic.List[object]
        $script:rc = [pscustomobject]@{ ExitCode = 0; Bytes = [long]1234; BudgetHit = $false }
        Mock Send-MirrorToast { $script:toasts.Add($Message) }
        Mock Write-MirrorLog { $script:logs.Add($Message) }
        Mock Invoke-Rclone { $script:calls.Add($Arguments); $script:rc }
    }
    It 'toasts and does nothing when a sync holds the lock' {
        $h = Enter-MirrorLock -StateDir $script:cfg.StateDir
        try {
            $r = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        }
        finally { Exit-MirrorLock -Handle $h }
        $r.Ok | Should -BeFalse
        $r.Status | Should -Be 'locked'
        @($script:toasts)[0] | Should -Be 'Downloading the encrypted folder has to wait: a sync is running. Try again when it has finished.'
        $script:calls.Count | Should -Be 0
    }
    It 'toasts and does nothing when today is used up' {
        $st = New-MirrorState
        Add-TransferredBytes -State $st -Bytes ([long]2GB) -Now $script:now
        Save-MirrorState -StateDir $script:cfg.StateDir -State $st
        $r = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $r.Ok | Should -BeFalse
        $r.Status | Should -Be 'budget'
        @($script:toasts)[0] | Should -Be "Downloading the encrypted folder waits for tomorrow: today's transfer limit is reached."
        $script:calls.Count | Should -Be 0
        (Enter-MirrorLock -StateDir $script:cfg.StateDir) | ForEach-Object { $_ | Should -Not -BeNullOrEmpty; Exit-MirrorLock -Handle $_ }
    }
    It 'passes no --max-transfer when both limits are off' {
        $script:cfg.DailyBudgetGB = 0; $script:cfg.MonthlyBudgetGB = 0
        (Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now).Status | Should -Be 'done'
        @($script:calls[0]) | Should -Not -Contain '--max-transfer'
    }
    It 'copies through a crypt rooted at the folder itself, without the marker, RCLONE_TEST or ID files' {
        $r = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $r.Ok | Should -BeTrue
        $r.Status | Should -Be 'done'
        $a = [string[]]$script:calls[0]
        $a[0] | Should -Be 'copy'
        $a[1] | Should -BeExactly "private,remote='pikpak:PC-Mirror/D/Parent/enc-Locked':"
        $a[2] | Should -Be 'D:\Back'
        $line = $a -join ' '
        $line | Should -Match '--exclude /\.pikpak-encrypted\.json --exclude /RCLONE_TEST --exclude \.pikpak-id'
        $line | Should -Match ('--max-transfer {0}B --cutoff-mode soft' -f [long](1GB))
        $a | Should -Contain '--log-file'
        $line | Should -Match 'download-encrypted'
        @($script:toasts)[0] | Should -Be 'The encrypted folder is downloaded to D:\Back.'
        (Get-MirrorState -StateDir $script:cfg.StateDir).DayBytes | Should -Be 1234
        $h = Enter-MirrorLock -StateDir $script:cfg.StateDir
        $h | Should -Not -BeNullOrEmpty
        Exit-MirrorLock -Handle $h
    }
    It 'quotes a raw path that holds a quote, in the connection string' {
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath "D/it's/enc-x" -Target 'D:\Back' -Now $script:now
        ([string[]]$script:calls[0])[1] | Should -BeExactly "private,remote='pikpak:PC-Mirror/D/it''s/enc-x':"
    }
    It 'logs and notifies with the raw path and target only' {
        $script:raw = 'D/Parent/k3j9x'
        $script:rc = [pscustomobject]@{ ExitCode = 1; Bytes = [long]0; BudgetHit = $false }
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $script:rc = [pscustomobject]@{ ExitCode = 0; Bytes = [long]10; BudgetHit = $false }
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $script:rc = [pscustomobject]@{ ExitCode = 8; Bytes = [long]10; BudgetHit = $true }
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        @($script:logs | Where-Object { $_ -match 'k3j9x' }).Count | Should -BeGreaterThan 0
        @($script:logs | Where-Object { $_ -match 'D:\\Back' }).Count | Should -BeGreaterThan 0
        # no log line or notification holds a readable folder name ('Locked'); toasts do not even hold the raw path
        @($script:logs | Where-Object { $_ -match 'Locked' }).Count | Should -Be 0
        @($script:toasts | Where-Object { $_ -match 'Locked|k3j9x' }).Count | Should -Be 0
        @($script:toasts).Count | Should -Be 3
    }
    It 'says part of it is downloaded when the limit was reached' {
        $script:rc = [pscustomobject]@{ ExitCode = 8; Bytes = [long]5000; BudgetHit = $true }
        $r = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $r.Status | Should -Be 'partial'
        @($script:toasts)[0] | Should -Be 'Part of the encrypted folder is downloaded to D:\Back. Download it again tomorrow; it carries on where it stopped.'
        (Get-MirrorState -StateDir $script:cfg.StateDir).DayBytes | Should -Be 5000
    }
    It 'reports an error when rclone fails' {
        $script:rc = [pscustomobject]@{ ExitCode = 1; Bytes = [long]0; BudgetHit = $false }
        $r = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        $r.Ok | Should -BeFalse
        $r.Status | Should -Be 'failed'
        @($script:toasts)[0] | Should -Be 'Downloading the encrypted folder failed. See the log.'
    }
    It 'uses the configured encrypted remote and refuses a target that is not a drive path' {
        $script:cfg.PrivateRemote = 'vault'
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Back' -Now $script:now
        ([string[]]$script:calls[0])[1] | Should -BeExactly "vault,remote='pikpak:PC-Mirror/D/Parent/enc-Locked':"
        foreach ($t in @('Back', '\srv\share', '..\x', '')) {
            { Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target $t -Now $script:now } | Should -Throw
        }
        $script:calls.Count | Should -Be 1
    }
    It 'I3: refuses a target inside a synced folder, but not one inside an encrypted folder there' {
        $script:cfg.Pairs = @(@{ Name = 'Docs'; Local = 'D:\Docs'; Remote = 'D/Docs'; Priority = 1 })
        $script:cfg.PrivatePaths = @(@{ Path = 'D:\Docs\Secret'; Name = 'Secret' })
        foreach ($t in @('D:\Docs', 'D:\Docs\Back', 'd:\docs\a\b')) {
            { Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target $t -Now $script:now } |
                Should -Throw 'This folder is inside the synced folder Docs, so the download would be uploaded readable. Choose a folder outside your synced folders.'
        }
        $script:calls.Count | Should -Be 0
        Get-DownloadTargetProblem -Config $script:cfg -Target 'D:\Docs\Secret\Back' | Should -BeNullOrEmpty
        Get-DownloadTargetProblem -Config $script:cfg -Target 'D:\Docsx\Back' | Should -BeNullOrEmpty
        $null = Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $script:raw -Target 'D:\Docs\Secret\Back' -Now $script:now
        $script:calls.Count | Should -Be 1
    }
    It 'refuses a raw path Test-RemoteRawPath rejects' {
        foreach ($bad in @('', '../x', 'a\b', '/x', 'x//y', ' x', '..')) {
            { Invoke-EncryptedFolderCopy -Config $script:cfg -RawPath $bad -Target 'D:\Back' -Now $script:now } | Should -Throw
        }
        $script:calls.Count | Should -Be 0
    }
}
