BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\_load.ps1')
}

Describe 'IdFile' {
    It 'names the file .pikpak-id' {
        Get-DirectoryIdFileName | Should -BeExactly '.pikpak-id'
    }
    It 'writes the exact body, hidden' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'a') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'private' -Set $true | Should -BeTrue
        $f = Join-Path $d.FullName '.pikpak-id'
        [IO.File]::ReadAllText($f) | Should -BeExactly ('{"id":"' + $id + '","kind":"private","set":true}')
        ([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
    }
    It 'writes UTF-8 without a BOM and leaves no .tmp behind' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'bom') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $false | Should -BeTrue
        $f = Join-Path $d.FullName '.pikpak-id'
        $bytes = [IO.File]::ReadAllBytes($f)
        $bytes[0] | Should -Be ([byte][char]'{')
        [IO.File]::ReadAllText($f) | Should -BeExactly ('{"id":"' + $id + '","kind":"pair","set":false}')
        [IO.File]::Exists($f + '.tmp') | Should -BeFalse
    }
    It 'returns $false and keeps the file when the body is unchanged' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'same') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $true | Should -BeTrue
        $f = Join-Path $d.FullName '.pikpak-id'
        $t1 = [IO.File]::GetLastWriteTimeUtc($f)
        Start-Sleep -Milliseconds 50
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $true | Should -BeFalse
        [IO.File]::GetLastWriteTimeUtc($f) | Should -Be $t1
        ([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
    }
    It 're-sets Hidden when the body is unchanged but the attribute was cleared' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'unhide') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $true | Out-Null
        $f = Join-Path $d.FullName '.pikpak-id'
        [IO.File]::SetAttributes($f, [IO.FileAttributes]::Normal)
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $true | Should -BeFalse
        ([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
    }
    It 'overwrites a different body' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'over') ; $id = [guid]::NewGuid().ToString('D')
        $id2 = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'pair' -Set $false | Should -BeTrue
        Write-DirectoryId -Path $d.FullName -Id $id2 -Kind 'private' -Set $true | Should -BeTrue
        $f = Join-Path $d.FullName '.pikpak-id'
        [IO.File]::ReadAllText($f) | Should -BeExactly ('{"id":"' + $id2 + '","kind":"private","set":true}')
        ([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
    }
    It 'reads back Id, Kind, Set' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'rd') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id -Kind 'private' -Set $true | Out-Null
        $r = Read-DirectoryId -Path $d.FullName
        $r.Id | Should -BeExactly $id
        $r.Kind | Should -BeExactly 'private'
        $r.Set | Should -BeTrue
        $d2 = New-Item -ItemType Directory (Join-Path $TestDrive 'rd2')
        Write-DirectoryId -Path $d2.FullName -Id $id -Kind 'pair' -Set $false | Out-Null
        $r2 = Read-DirectoryId -Path $d2.FullName
        $r2.Kind | Should -BeExactly 'pair'
        $r2.Set | Should -BeFalse
    }
    It 'returns $null for a missing, garbage or non-GUID file' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'bad')
        Read-DirectoryId -Path $d.FullName | Should -BeNullOrEmpty
        $f = Join-Path $d.FullName '.pikpak-id'
        [IO.File]::WriteAllText($f, 'not json at all')
        Read-DirectoryId -Path $d.FullName | Should -BeNullOrEmpty
        [IO.File]::WriteAllText($f, '{"id":"abc","kind":"pair","set":true}')
        Read-DirectoryId -Path $d.FullName | Should -BeNullOrEmpty
        [IO.File]::WriteAllText($f, '{"kind":"pair","set":true}')
        Read-DirectoryId -Path $d.FullName | Should -BeNullOrEmpty
        Read-DirectoryId -Path (Join-Path $TestDrive 'no-such-dir') | Should -BeNullOrEmpty
    }
    It 'writes and reads IDs lower-cased' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'lc') ; $id = [guid]::NewGuid().ToString('D')
        Write-DirectoryId -Path $d.FullName -Id $id.ToUpperInvariant() -Kind 'pair' -Set $false | Out-Null
        $f = Join-Path $d.FullName '.pikpak-id'
        [IO.File]::ReadAllText($f) | Should -BeExactly ('{"id":"' + $id + '","kind":"pair","set":false}')
        [IO.File]::SetAttributes($f, [IO.FileAttributes]::Normal)
        [IO.File]::WriteAllText($f, ('{"id":"' + $id.ToUpperInvariant() + '","kind":"pair","set":false}'))
        (Read-DirectoryId -Path $d.FullName).Id | Should -BeExactly $id
        (ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id.ToUpperInvariant() + '","kind":"pair","set":false}')).Id | Should -BeExactly $id
    }
    It 'keeps the kind only when it is exactly pair or private, else Kind is $null (Id and Set still read)' {
        $id = [guid]::NewGuid().ToString('D')
        foreach ($k in @('pair', 'private')) {
            (ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id + '","kind":"' + $k + '","set":true}')).Kind | Should -BeExactly $k
        }
        foreach ($bad in @('Pair', 'PRIVATE', 'folder', '', ' pair', 'pair ', 'x')) {
            $r = ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id + '","kind":"' + $bad + '","set":true}')
            $r | Should -Not -BeNullOrEmpty
            $r.Kind | Should -BeNullOrEmpty
            $r.Id | Should -BeExactly $id
            $r.Set | Should -BeTrue
        }
        (ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id + '","kind":5,"set":false}')).Kind | Should -BeNullOrEmpty
        (ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id + '","set":false}')).Kind | Should -BeNullOrEmpty
        (ConvertFrom-DirectoryIdText -Text ('{"id":"' + $id + '","kind":null,"set":false}')).Kind | Should -BeNullOrEmpty
    }
    It 'Read-DirectoryId gives a $null Kind for an unknown kind in the file' {
        $d = New-Item -ItemType Directory (Join-Path $TestDrive 'badkind'); $id = [guid]::NewGuid().ToString('D')
        [IO.File]::WriteAllText((Join-Path $d.FullName '.pikpak-id'), ('{"id":"' + $id + '","kind":"weird","set":true}'))
        $r = Read-DirectoryId -Path $d.FullName
        $r.Id | Should -BeExactly $id
        $r.Kind | Should -BeNullOrEmpty
    }
}
