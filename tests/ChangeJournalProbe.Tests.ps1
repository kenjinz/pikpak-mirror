# Install as tests\ChangeJournalProbe.Tests.ps1.
# Probe seams for this contract:
# Invoke-JournalNative -Action Volume|Identity|Query|Read|MapParent [-Path] [-Volume]
#                     [-JournalId] [-StartUsn] [-ParentReference]
# Volume returns Volume, FileSystem, IsNetwork. Identity returns Elevated, Integrity.
# Read returns a decoded Records array internally; the public Read.Records is a count.
# References are opaque strings so a 128-bit ID never travels through a 64-bit conversion.
# Invoke-JournalFixtureOperation -Action Create|Rename|Remove -Path [-Destination]
# performs one operation on an exact child path. The helper must validate the root first.
# CanAccelerate summarizes the empirical gate; an unverified rename is not a pass.
# No native/system identity operation in this file is executed outside the mock.

BeforeAll {
    . (Join-Path $PSScriptRoot '..\scripts\lib\ChangeJournalProbe.ps1')
}

Describe 'Test-ChangeJournal read-only probe' {
    BeforeEach {
        $script:ProbeRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:ProbePath = Join-Path $script:ProbeRoot 'Region'
        $script:FixturePath = Join-Path $script:ProbeRoot 'Fixture'
        $script:ProtectedFixture = Join-Path $script:ProbePath 'Inside'
        $script:Sentinel = Join-Path $script:FixturePath 'owned-by-someone-else.txt'
        $null = [IO.Directory]::CreateDirectory($script:ProtectedFixture)
        $null = [IO.Directory]::CreateDirectory($script:FixturePath)
        [IO.File]::WriteAllText($script:Sentinel, 'keep')
        $script:ProbeConfig = @{ Layout = 'tree'; Pairs = @(@{ Name = 'Region'; Local = $script:ProbePath }); PrivatePaths = @() }
        $script:NativeCalls = New-Object 'System.Collections.Generic.List[string]'
        $script:FixtureCalls = New-Object 'System.Collections.Generic.List[object]'
        $script:ProbeFilesystem = 'NTFS'
        $script:ProbeNetwork = $false
        $script:FixtureVolume = 'volume-a'
        $script:QueryError = 0
        $script:ReadError = 0
        $script:MapError = 0
        $script:ReadApi = 'FSCTL_READ_USN_JOURNAL'
        $script:RecordVersion = 2
        $script:ParentReference = 'fedcba9876543210'
        $script:FileReference = '1234567890abcdef'
        $script:UnmatchedRename = $false

        Mock Invoke-JournalFixtureOperation {
            # Do the small directory operations for real, but never let a bad probe mutate
            # anything outside the isolated fixture or change a pre-existing child.
            $expectedParent = [IO.Path]::GetFullPath($script:FixturePath)
            $item = [IO.Path]::GetFullPath($Path)
            if ([IO.Path]::GetDirectoryName($item) -ine $expectedParent -or $item -ieq $script:Sentinel) {
                throw "Fixture directory operation escaped its private child: $Action"
            }
            if ($Action -ne 'Create' -and $item -notin @($script:FixtureCalls.Path + $script:FixtureCalls.Destination)) {
                throw 'Fixture attempted to mutate a child it did not create.'
            }
            $script:FixtureCalls.Add(@{ Action = $Action; Path = $item; Destination = $Destination })
            switch ($Action) {
                'Create' {
                    if ([IO.Directory]::Exists($item) -or [IO.File]::Exists($item)) { throw 'Fixture child already existed.' }
                    $null = [IO.Directory]::CreateDirectory($item)
                }
                'Rename' {
                    $dest = [IO.Path]::GetFullPath($Destination)
                    if ([IO.Path]::GetDirectoryName($dest) -ine $expectedParent -or
                        [IO.Directory]::Exists($dest) -or [IO.File]::Exists($dest)) {
                        throw 'Fixture rename destination is not an unused direct child.'
                    }
                    [IO.Directory]::Move($item, $dest)
                }
                'Remove' { [IO.Directory]::Delete($item, $false) }
                default { throw "Unexpected fixture action: $Action" }
            }
        }

        Mock Invoke-JournalNative {
            $script:NativeCalls.Add([string]$Action)
            switch ($Action) {
                'Volume' {
                    $id = 'volume-a'
                    if ($Path -and [IO.Path]::GetFullPath($Path) -ieq $script:FixturePath) { $id = $script:FixtureVolume }
                    return @{ Volume = $id; FileSystem = $script:ProbeFilesystem; IsNetwork = $script:ProbeNetwork }
                }
                'Identity' { return @{ Elevated = $false; Integrity = 'Medium' } }
                'Query' {
                    if ($script:QueryError) { return @{ Ok = $false; Error = $script:QueryError } }
                    return @{ Ok = $true; Error = 0; JournalId = [uint64]9001; FirstUsn = [int64]100; NextUsn = [int64]200 }
                }
                'Read' {
                    if ($script:ReadError) {
                        return @{ Ok = $false; Error = $script:ReadError; Api = $script:ReadApi; Records = @() }
                    }
                    $records = @(@{
                        MajorVersion = $script:RecordVersion; FileReference = $script:FileReference
                        ParentReference = $script:ParentReference; FileName = 'existing-entry'; Reason = [uint32]1; Usn = [int64]201
                    })
                    $rename = @($script:FixtureCalls | Where-Object { $_.Action -eq 'Rename' })
                    if ($rename.Count -eq 1) {
                        $records += @(
                            @{ MajorVersion = $script:RecordVersion; FileReference = $script:FileReference
                               ParentReference = $script:ParentReference; FileName = [IO.Path]::GetFileName($rename[0].Path)
                               Reason = [uint32]0x1000; Usn = [int64]202 },
                            @{ MajorVersion = $script:RecordVersion; FileReference = $script:FileReference
                               ParentReference = $script:ParentReference; FileName = [IO.Path]::GetFileName($rename[0].Destination)
                               Reason = [uint32]0x2000; Usn = [int64]203 }
                        )
                        if ($script:UnmatchedRename) { $records[-1].FileReference = '1111111111111111' }
                    }
                    return @{ Ok = $true; Error = 0; Api = $script:ReadApi; Records = $records }
                }
                'MapParent' {
                    if ($ParentReference -cne $script:ParentReference) { throw 'Parent reference was truncated or altered.' }
                    if ($script:MapError) { return @{ Ok = $false; Error = $script:MapError } }
                    $parent = $script:ProbePath
                    if ($script:FixtureCalls.Count -gt 0) { $parent = $script:FixturePath }
                    return @{ Ok = $true; Error = 0; Path = $parent }
                }
                default { throw "Unexpected journal operation: $Action" }
            }
        }
    }

    It 'declines <Case> before opening the journal or changing a fixture' -TestCases @(
        @{ Case = 'FAT32'; Fs = 'FAT32'; Network = $false }
        @{ Case = 'exFAT'; Fs = 'exFAT'; Network = $false }
        @{ Case = 'ReFS'; Fs = 'ReFS'; Network = $false }
        @{ Case = 'network NTFS'; Fs = 'NTFS'; Network = $true }
    ) {
        param($Fs, $Network)
        $script:ProbeFilesystem = $Fs
        $script:ProbeNetwork = $Network
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $result.FileSystem | Should -BeExactly $Fs
        $result.Query.Ok | Should -BeFalse
        $result.CanAccelerate | Should -BeFalse
        Should -Invoke Invoke-JournalNative -Times 0 -Exactly -ParameterFilter { $Action -in 'Query','Read','MapParent' }
        Should -Invoke Invoke-JournalFixtureOperation -Times 0 -Exactly
    }

    It 'reports a Limited-token access denial on query and does not continue probing' {
        $script:QueryError = 5
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $result.Volume | Should -BeExactly 'volume-a'
        $result.Elevated | Should -BeFalse
        $result.Integrity | Should -BeExactly 'Medium'
        $result.Query.Ok | Should -BeFalse
        $result.Query.Error | Should -Be 5
        $result.CanAccelerate | Should -BeFalse
        Should -Invoke Invoke-JournalNative -Times 1 -Exactly -ParameterFilter { $Action -eq 'Query' }
        Should -Invoke Invoke-JournalNative -Times 0 -Exactly -ParameterFilter { $Action -in 'Read','MapParent' }
        Should -Invoke Invoke-JournalFixtureOperation -Times 0 -Exactly
    }

    It 'reports a denied read even when query succeeds and never assumes an alternate API works' {
        $script:ReadError = 5
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -Config $script:ProbeConfig
        $result.Query.Ok | Should -BeTrue
        $result.Query.JournalId | Should -Be 9001
        $result.Query.FirstUsn | Should -Be 100
        $result.Query.NextUsn | Should -Be 200
        $result.Read.Ok | Should -BeFalse
        $result.Read.Error | Should -Be 5
        $result.Read.Api | Should -Not -BeNullOrEmpty
        $result.Read.Records | Should -Be 0
        $result.CanAccelerate | Should -BeFalse
        Should -Invoke Invoke-JournalNative -Times 0 -Exactly -ParameterFilter { $Action -eq 'MapParent' }
    }

    It 'reports rename unverified without an explicitly supplied fixture and dispatches only read-only native actions' {
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -Config $script:ProbeConfig
        $result.Query.Ok | Should -BeTrue
        $result.Read.Ok | Should -BeTrue
        $result.Read.Api | Should -BeExactly 'FSCTL_READ_USN_JOURNAL'
        $result.Read.Records | Should -Be 1
        $result.MapParent.Ok | Should -BeTrue
        $result.Rename.Ok | Should -BeFalse
        $result.Rename.Reason | Should -BeExactly 'unverified'
        $result.CanAccelerate | Should -BeFalse
        Should -Invoke Invoke-JournalNative -Times 0 -Exactly -ParameterFilter {
            $Action -notin 'Volume','Identity','Query','Read','MapParent'
        }
        Should -Invoke Invoke-JournalFixtureOperation -Times 0 -Exactly
    }

    It 'never writes to a fixture whose root is <Case>' -TestCases @(
        @{ Case = 'missing' }
        @{ Case = 'a file' }
        @{ Case = 'on another volume' }
        @{ Case = 'inside a synced region' }
    ) {
        param($Case)
        $fixture = $script:FixturePath
        switch ($Case) {
            'missing' { $fixture = Join-Path $script:ProbeRoot 'absent' }
            'a file' { $fixture = $script:Sentinel }
            'on another volume' { $script:FixtureVolume = 'volume-b' }
            'inside a synced region' { $fixture = $script:ProtectedFixture }
        }
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $fixture -Config $script:ProbeConfig
        $result.Rename.Ok | Should -BeFalse
        $result.Rename.Reason | Should -Not -BeNullOrEmpty
        $result.CanAccelerate | Should -BeFalse
        Should -Invoke Invoke-JournalFixtureOperation -Times 0 -Exactly
        @(Get-ChildItem -LiteralPath $script:ProtectedFixture -Force).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $script:FixturePath -Force).Count | Should -Be 1
        [IO.File]::ReadAllText($script:Sentinel) | Should -BeExactly 'keep'
        [IO.Directory]::Exists((Join-Path $script:ProbeRoot 'absent')) | Should -BeFalse
    }

    It 'matches only the probe child rename and removes only that unique same-volume child' {
        $first = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $first.Rename.Ok | Should -BeTrue
        $first.MapParent.Ok | Should -BeTrue
        $first.CanAccelerate | Should -BeTrue
        ($script:FixtureCalls.Action -join ',') | Should -BeExactly 'Create,Rename,Remove'
        $script:FixtureCalls[1].Path | Should -BeExactly $script:FixtureCalls[0].Path
        $script:FixtureCalls[2].Path | Should -BeExactly $script:FixtureCalls[1].Destination
        $initial = $script:FixtureCalls[0].Path
        $script:FixtureCalls.Clear()
        $second = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $second.Rename.Ok | Should -BeTrue
        ($script:FixtureCalls.Action -join ',') | Should -BeExactly 'Create,Rename,Remove'
        $script:FixtureCalls[0].Path | Should -Not -Be $initial
        @(Get-ChildItem -LiteralPath $script:FixturePath -Force).Count | Should -Be 1
        [IO.File]::ReadAllText($script:Sentinel) | Should -BeExactly 'keep'
    }

    It 'does not pass a rename if the old and new journal records name different file IDs' {
        $script:UnmatchedRename = $true
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $result.Read.Ok | Should -BeTrue
        $result.Rename.Ok | Should -BeFalse
        $result.CanAccelerate | Should -BeFalse
        ($script:FixtureCalls.Action -join ',') | Should -BeExactly 'Create,Rename,Remove'
    }

    It 'leaves acceleration off when a parent file reference cannot be resolved' {
        $script:MapError = 2
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -FixtureRoot $script:FixturePath -Config $script:ProbeConfig
        $result.Query.Ok | Should -BeTrue
        $result.Read.Ok | Should -BeTrue
        $result.MapParent.Ok | Should -BeFalse
        $result.MapParent.Error | Should -Be 2
        $result.CanAccelerate | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:FixturePath -Force).Count | Should -Be 1
    }

    It 'preserves a decoded 128-bit parent reference or reports that mapping is unsupported' {
        $script:RecordVersion = 3
        $script:ParentReference = 'fedcba98765432100123456789abcdef'
        $script:FileReference = '1234567890abcdef0011223344556677'
        $result = Invoke-ChangeJournalProbe -Path $script:ProbePath -Config $script:ProbeConfig
        if ($result.MapParent.Ok) {
            Should -Invoke Invoke-JournalNative -Times 1 -Exactly -ParameterFilter {
                $Action -eq 'MapParent' -and $ParentReference -ceq 'fedcba98765432100123456789abcdef'
            }
        } else {
            $result.MapParent.Error | Should -Not -BeNullOrEmpty
        }
        Should -Invoke Invoke-JournalNative -Times 0 -Exactly -ParameterFilter {
            $Action -eq 'MapParent' -and $ParentReference -cne 'fedcba98765432100123456789abcdef'
        }
        $result.CanAccelerate | Should -BeFalse
    }
}

Describe 'Test-ChangeJournal entry point' {
    It 'declares Path, FixtureRoot and OutFile without executing the script' {
        $entry = Join-Path $PSScriptRoot '..\scripts\Test-ChangeJournal.ps1'
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($entry, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($name in 'Path','FixtureRoot','OutFile') { $names | Should -Contain $name }
    }
}
