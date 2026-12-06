# Loaded by Test-ChangeJournal.ps1 only. The watcher does not use this probe.
function Initialize-ChangeJournalNative {
    if ('PikPakSync.JournalProbe' -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace PikPakSync
{
    public static class JournalProbe
    {
        private const uint QueryJournal = 0x000900f4;
        private const uint ReadJournal = 0x000900bb;
        // Present in SDK headers. Its behavior is experimental for this probe.
        private const uint ReadUnprivileged = 590763;
        private const uint GenericRead = 0x80000000;
        private const uint ReadAttributes = 0x80;
        private const uint BackupSemantics = 0x02000000;
        private const uint OpenReparsePoint = 0x00200000;
        private const uint ShareAll = 7;
        private const int InvalidData = 13;

        public class Status { public bool Ok; public int Error; }
        public class VolumeResult : Status { public string Volume, FileSystem, CanonicalPath; public bool IsNetwork; }
        public class IdentityResult : Status { public bool? Elevated; public string Integrity, ElevationType; }
        public class QueryResult : Status { public ulong JournalId; public long FirstUsn, NextUsn; }
        public class ParentResult : Status { public string Path; }
        public class ReadResult : Status
        {
            public string Api;
            public int DocumentedError;
            public bool Compatible;
            public long NextUsn;
            public Record[] Records = new Record[0];
        }
        public class Record
        {
            public ushort MajorVersion;
            public string FileReference, ParentReference, FileName;
            public uint Reason;
            public long Usn;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security,
            uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(SafeFileHandle handle, uint code, byte[] input, int inputSize,
            [Out] byte[] output, int outputSize, out int returned, IntPtr overlapped);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder path, uint size, uint flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern uint GetDriveTypeW(string root);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern bool GetVolumeInformationByHandleW(SafeFileHandle handle, IntPtr name, uint nameSize,
            out uint serial, out uint maxNameSize, out uint flags, StringBuilder fs, uint fsSize);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern SafeFileHandle OpenFileById(SafeFileHandle hint, byte[] descriptor, uint access,
            uint share, IntPtr security, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int kind, [Out] byte[] data, uint size);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFileInformationByHandle(SafeFileHandle handle, int kind, byte[] data, uint size);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
        private static extern bool CreateDirectoryW(string path, IntPtr security);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr result, int length, out int required);
        [DllImport("advapi32.dll")]
        private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);
        [DllImport("advapi32.dll")]
        private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint index);

        private static SafeFileHandle Open(string path, uint access, uint share, uint flags)
        {
            SafeFileHandle handle = CreateFileW(path, access, share, IntPtr.Zero, 3, flags, IntPtr.Zero);
            if (!handle.IsInvalid) return handle;
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new Win32Exception(error);
        }

        private static string FinalPath(SafeFileHandle handle, uint flags)
        {
            StringBuilder path = new StringBuilder(512);
            uint length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, flags);
            if (length > 0 && length >= path.Capacity && length < 32768)
            {
                path = new StringBuilder((int)length + 1);
                length = GetFinalPathNameByHandleW(handle, path, (uint)path.Capacity, flags);
            }
            if (length == 0) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (length >= path.Capacity) throw new Win32Exception(InvalidData);
            return path.ToString();
        }

        public static VolumeResult GetVolume(string path)
        {
            try
            {
                string absolute = Path.GetFullPath(path);
                string root = Path.GetPathRoot(absolute);
                if (root.StartsWith(@"\\", StringComparison.Ordinal) || GetDriveTypeW(root) == 4)
                    return new VolumeResult { Ok = true, Volume = root, IsNetwork = true };
                using (SafeFileHandle handle = Open(absolute, ReadAttributes, ShareAll, BackupSemantics))
                {
                    StringBuilder fileSystem = new StringBuilder(64);
                    uint serial, nameLength, flags;
                    if (!GetVolumeInformationByHandleW(handle, IntPtr.Zero, 0, out serial, out nameLength,
                        out flags, fileSystem, (uint)fileSystem.Capacity))
                        return new VolumeResult { Error = Marshal.GetLastWin32Error() };
                    if (!String.Equals(fileSystem.ToString(), "NTFS", StringComparison.OrdinalIgnoreCase))
                        return new VolumeResult { Ok = true, Volume = root, FileSystem = fileSystem.ToString() };
                    // The GUID path identifies volume mount points and aliases of the same directory.
                    string canonical = FinalPath(handle, 1);
                    int end = canonical.IndexOf('}');
                    if (!canonical.StartsWith(@"\\?\Volume{", StringComparison.OrdinalIgnoreCase) || end < 0)
                        return new VolumeResult { Error = InvalidData, FileSystem = fileSystem.ToString() };
                    return new VolumeResult { Ok = true, Volume = canonical.Substring(0, end + 1),
                        FileSystem = fileSystem.ToString(), CanonicalPath = canonical };
                }
            }
            catch (Win32Exception error) { return new VolumeResult { Error = error.NativeErrorCode }; }
        }

        private static int TokenValue(IntPtr token, int kind)
        {
            IntPtr data = Marshal.AllocHGlobal(4);
            try
            {
                int size;
                if (!GetTokenInformation(token, kind, data, 4, out size))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                return Marshal.ReadInt32(data);
            }
            finally { Marshal.FreeHGlobal(data); }
        }

        public static IdentityResult GetIdentity()
        {
            try
            {
                using (System.Security.Principal.WindowsIdentity identity =
                    System.Security.Principal.WindowsIdentity.GetCurrent(System.Security.Principal.TokenAccessLevels.Query))
                {
                    int elevation = TokenValue(identity.Token, 20);
                    int type = TokenValue(identity.Token, 18);
                    int size;
                    GetTokenInformation(identity.Token, 25, IntPtr.Zero, 0, out size);
                    if (size < IntPtr.Size) throw new Win32Exception(Marshal.GetLastWin32Error());
                    IntPtr data = Marshal.AllocHGlobal(size);
                    try
                    {
                        if (!GetTokenInformation(identity.Token, 25, data, size, out size))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                        IntPtr sid = Marshal.ReadIntPtr(data);
                        byte count = Marshal.ReadByte(GetSidSubAuthorityCount(sid));
                        if (count == 0) throw new Win32Exception(InvalidData);
                        int rid = Marshal.ReadInt32(GetSidSubAuthority(sid, (uint)count - 1));
                        string integrity = rid >= 0x4000 ? "System or higher" : rid >= 0x3000 ? "High" :
                            rid > 0x2000 ? "Medium Plus" : rid == 0x2000 ? "Medium" : rid >= 0x1000 ? "Low" : "Untrusted";
                        return new IdentityResult { Ok = true, Elevated = elevation != 0, Integrity = integrity,
                            ElevationType = type == 3 ? "Limited" : type == 2 ? "Full" : type == 1 ? "Default" : "Unknown" };
                    }
                    finally { Marshal.FreeHGlobal(data); }
                }
            }
            catch (Win32Exception error) { return new IdentityResult { Error = error.NativeErrorCode }; }
        }

        private static QueryResult QueryOn(string path, uint access, uint flags)
        {
            try
            {
                using (SafeFileHandle handle = Open(path, access, ShareAll, flags))
                {
                    byte[] buffer = new byte[80];
                    int length;
                    if (!DeviceIoControl(handle, QueryJournal, null, 0, buffer, buffer.Length, out length, IntPtr.Zero))
                        return new QueryResult { Error = Marshal.GetLastWin32Error() };
                    if (length < 56 || length > buffer.Length) return new QueryResult { Error = InvalidData };
                    long first = BitConverter.ToInt64(buffer, 8);
                    long next = BitConverter.ToInt64(buffer, 16);
                    return first < 0 || next < first ? new QueryResult { Error = InvalidData } :
                        new QueryResult { Ok = true, JournalId = BitConverter.ToUInt64(buffer, 0), FirstUsn = first, NextUsn = next };
                }
            }
            catch (Win32Exception error) { return new QueryResult { Error = error.NativeErrorCode }; }
        }

        private static bool TryOtherHandle(int error)
        {
            return error == 1 || error == 5 || error == 50 || error == 87 || error == 1314;
        }

        public static QueryResult Query(string volume, string path)
        {
            QueryResult result = QueryOn(volume, GenericRead, 0);
            if (!result.Ok && TryOtherHandle(result.Error))
            {
                QueryResult alternate = QueryOn(path, ReadAttributes, BackupSemantics);
                if (alternate.Ok || !TryOtherHandle(alternate.Error)) return alternate;
            }
            return result;
        }

        private static string Reference(byte[] data, int offset, int size)
        {
            return size == 8 ? BitConverter.ToUInt64(data, offset).ToString("x16", CultureInfo.InvariantCulture) :
                BitConverter.ToString(data, offset, size).Replace("-", "").ToLowerInvariant();
        }

        public static Record[] ParseRecords(byte[] buffer, int length, long start, out long next)
        {
            next = start;
            if (length < 8 || length > buffer.Length) throw new InvalidDataException();
            next = BitConverter.ToInt64(buffer, 0);
            if (next < start) throw new InvalidDataException();
            List<Record> records = new List<Record>();
            for (int pos = 8; pos < length;)
            {
                if (length - pos < 8) throw new InvalidDataException();
                uint size = BitConverter.ToUInt32(buffer, pos);
                ushort version = BitConverter.ToUInt16(buffer, pos + 4);
                if ((version != 2 && version != 3) || BitConverter.ToUInt16(buffer, pos + 6) != 0)
                    throw new NotSupportedException();
                int idSize = version == 2 ? 8 : 16;
                int usnOffset = 8 + (2 * idSize);
                int nameFields = usnOffset + 32;
                int header = nameFields + 4;
                if (size < header || size > length - pos || size % 8 != 0) throw new InvalidDataException();
                int nameLength = BitConverter.ToUInt16(buffer, pos + nameFields);
                int nameOffset = BitConverter.ToUInt16(buffer, pos + nameFields + 2);
                if (nameOffset < header || nameOffset % 2 != 0 || nameLength % 2 != 0 || nameOffset + nameLength > size)
                    throw new InvalidDataException();
                long usn = BitConverter.ToInt64(buffer, pos + usnOffset);
                if (usn < start || usn >= next || (records.Count > 0 && usn <= records[records.Count - 1].Usn))
                    throw new InvalidDataException();
                records.Add(new Record { MajorVersion = version, FileReference = Reference(buffer, pos + 8, idSize),
                    ParentReference = Reference(buffer, pos + 8 + idSize, idSize), Usn = usn,
                    Reason = BitConverter.ToUInt32(buffer, pos + usnOffset + 16),
                    FileName = Encoding.Unicode.GetString(buffer, pos + nameOffset, nameLength) });
                pos += (int)size;
            }
            return records.ToArray();
        }

        private static ReadResult ReadOn(string path, uint access, uint flags, uint code, ulong journalId, long start)
        {
            ReadResult result = new ReadResult();
            result.Compatible = code == ReadJournal;
            result.Api = result.Compatible ? "FSCTL_READ_USN_JOURNAL" : "FSCTL_READ_UNPRIVILEGED_USN_JOURNAL";
            try
            {
                using (SafeFileHandle handle = Open(path, access, ShareAll, flags))
                {
                    byte[] input = new byte[48]; // READ_USN_JOURNAL_DATA_V1 including alignment.
                    Buffer.BlockCopy(BitConverter.GetBytes(UInt32.MaxValue), 0, input, 8, 4);
                    Buffer.BlockCopy(BitConverter.GetBytes(journalId), 0, input, 32, 8);
                    input[40] = 2;
                    input[42] = 3;
                    byte[] buffer = new byte[65536];
                    List<Record> records = new List<Record>();
                    // No waiting for future bytes. Bound the sample on a busy volume.
                    for (int page = 0; page < 8; page++)
                    {
                        Buffer.BlockCopy(BitConverter.GetBytes(start), 0, input, 0, 8);
                        int length;
                        if (!DeviceIoControl(handle, code, input, input.Length, buffer, buffer.Length, out length, IntPtr.Zero))
                        {
                            result.Error = Marshal.GetLastWin32Error();
                            return result;
                        }
                        long next;
                        Record[] batch = ParseRecords(buffer, length, start, out next);
                        records.AddRange(batch);
                        result.NextUsn = next;
                        if (batch.Length == 0 || next <= start) break;
                        start = next;
                    }
                    result.Records = records.ToArray();
                    result.Ok = true;
                }
            }
            catch (Win32Exception error) { result.Error = error.NativeErrorCode; }
            catch (InvalidDataException) { result.Error = InvalidData; }
            catch (NotSupportedException) { result.Error = 50; result.Compatible = false; }
            return result;
        }

        public static ReadResult Read(string volume, string path, ulong journalId, long start)
        {
            ReadResult result = ReadOn(volume, GenericRead, 0, ReadJournal, journalId, start);
            if (result.Ok || !result.Compatible || !TryOtherHandle(result.Error)) return result;
            ReadResult directory = ReadOn(path, ReadAttributes, BackupSemantics, ReadJournal, journalId, start);
            if (directory.Ok || !directory.Compatible || !TryOtherHandle(directory.Error)) return directory;
            ReadResult experimental = ReadOn(path, ReadAttributes, BackupSemantics, ReadUnprivileged, journalId, start);
            if (!experimental.Ok && TryOtherHandle(experimental.Error))
            {
                ReadResult device = ReadOn(volume, ReadAttributes, 0, ReadUnprivileged, journalId, start);
                if (device.Ok || !TryOtherHandle(device.Error)) experimental = device;
            }
            experimental.DocumentedError = result.Error;
            return experimental;
        }

        public static ParentResult MapParent(string path, string reference)
        {
            try
            {
                if (reference == null || (reference.Length != 16 && reference.Length != 32))
                    return new ParentResult { Error = InvalidData };
                byte[] descriptor = new byte[24]; // FILE_ID_DESCRIPTOR, including the 16-byte union.
                descriptor[0] = 24;
                if (reference.Length == 16)
                    Buffer.BlockCopy(BitConverter.GetBytes(UInt64.Parse(reference, NumberStyles.HexNumber,
                        CultureInfo.InvariantCulture)), 0, descriptor, 8, 8);
                else
                {
                    descriptor[4] = 2; // ExtendedFileIdType.
                    for (int index = 0; index < 16; index++)
                        descriptor[8 + index] = Byte.Parse(reference.Substring(index * 2, 2),
                            NumberStyles.HexNumber, CultureInfo.InvariantCulture);
                }
                using (SafeFileHandle hint = Open(path, ReadAttributes, ShareAll, BackupSemantics))
                using (SafeFileHandle parent = OpenFileById(hint, descriptor, ReadAttributes, ShareAll, IntPtr.Zero, BackupSemantics))
                {
                    if (parent.IsInvalid) return new ParentResult { Error = Marshal.GetLastWin32Error() };
                    return new ParentResult { Ok = true, Path = FinalPath(parent, 1) };
                }
            }
            catch (Win32Exception error) { return new ParentResult { Error = error.NativeErrorCode }; }
            catch (FormatException) { return new ParentResult { Error = InvalidData }; }
        }

        private static byte[] FileInfo(SafeFileHandle handle, int type, int length)
        {
            byte[] data = new byte[length];
            if (!GetFileInformationByHandleEx(handle, type, data, (uint)length))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return data;
        }

        private static void CheckDirectory(SafeFileHandle handle)
        {
            uint attributes = BitConverter.ToUInt32(FileInfo(handle, 9, 8), 0);
            if ((attributes & 0x410) != 0x10) throw new IOException("Unsafe fixture directory.");
        }

        public static string Fixture(string action, string path, string destination, string expectedParent, string expectedChild)
        {
            string parent = Path.GetDirectoryName(path);
            if (String.IsNullOrEmpty(parent) || String.IsNullOrEmpty(expectedParent))
                throw new IOException("Unverified fixture root.");
            Stack<string> paths = new Stack<string>();
            for (DirectoryInfo dir = new DirectoryInfo(parent); dir != null; dir = dir.Parent) paths.Push(dir.FullName);
            List<SafeFileHandle> pinned = new List<SafeFileHandle>();
            try
            {
                foreach (string ancestor in paths)
                {
                    SafeFileHandle handle = Open(ancestor, ReadAttributes, 1, BackupSemantics | OpenReparsePoint);
                    pinned.Add(handle);
                    CheckDirectory(handle);
                }
                string actualParent = FinalPath(pinned[pinned.Count - 1], 1).TrimEnd('\\');
                if (!String.Equals(actualParent, expectedParent.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                    throw new IOException("Fixture root has changed.");
                if (action == "Create" && !CreateDirectoryW(path, IntPtr.Zero))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                uint access = action == "Create" ? ReadAttributes : ReadAttributes | 0x10000; // DELETE, for this child only.
                using (SafeFileHandle child = Open(path, access, 3, BackupSemantics | OpenReparsePoint))
                {
                    CheckDirectory(child);
                    string id = BitConverter.ToString(FileInfo(child, 18, 24));
                    if (action == "Create") return id;
                    if (!String.Equals(id, expectedChild, StringComparison.Ordinal)) throw new IOException("Fixture child has changed.");
                    if (action == "Rename")
                    {
                        if (!String.Equals(Path.GetDirectoryName(destination), parent, StringComparison.OrdinalIgnoreCase))
                            throw new IOException("Fixture destination is outside the verified root.");
                        byte[] name = Encoding.Unicode.GetBytes(destination);
                        int lengthOffset = IntPtr.Size == 8 ? 16 : 8;
                        byte[] rename = new byte[lengthOffset + 4 + name.Length + 2];
                        Buffer.BlockCopy(BitConverter.GetBytes(name.Length), 0, rename, lengthOffset, 4);
                        Buffer.BlockCopy(name, 0, rename, lengthOffset + 4, name.Length);
                        if (!SetFileInformationByHandle(child, 3, rename, (uint)rename.Length))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    else
                    {
                        byte[] remove = { 1 }; // FILE_DISPOSITION_INFO. An empty owned directory only.
                        if (!SetFileInformationByHandle(child, 4, remove, (uint)remove.Length))
                            throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    return id;
                }
            }
            finally { for (int index = pinned.Count - 1; index >= 0; index--) pinned[index].Dispose(); }
        }
    }
}
'@
}

function Invoke-JournalNative {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Volume','Identity','Query','Read','MapParent')][string]$Action,
        [string]$Path, [string]$Volume, [uint64]$JournalId, [int64]$StartUsn, [string]$ParentReference
    )
    Initialize-ChangeJournalNative
    switch ($Action) {
        'Volume' { [PikPakSync.JournalProbe]::GetVolume($Path) }
        'Identity' { [PikPakSync.JournalProbe]::GetIdentity() }
        'Query' { [PikPakSync.JournalProbe]::Query($Volume, $Path) }
        'Read' { [PikPakSync.JournalProbe]::Read($Volume, $Path, $JournalId, $StartUsn) }
        'MapParent' { [PikPakSync.JournalProbe]::MapParent($Path, $ParentReference) }
    }
}

function Invoke-JournalFixtureOperation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Create','Rename','Remove')][string]$Action,
        [Parameter(Mandatory)][string]$Path, [string]$Destination, [string]$ExpectedParent, [string]$ExpectedChild
    )
    Initialize-ChangeJournalNative
    [PikPakSync.JournalProbe]::Fixture($Action, $Path, $Destination, $ExpectedParent, $ExpectedChild)
}

function Test-JournalPathWithin {
    param([string]$Path, [string]$Root)
    ($Path.TrimEnd('\') + '\').StartsWith(($Root.TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)
}

function Get-JournalFixtureRoot {
    param([string]$FixtureRoot, [string]$ProbePath, [string]$Volume, [hashtable]$Config)

    if (-not $FixtureRoot) { return @{ Reason = 'unverified' } }
    if ($null -eq $Config) { return @{ Reason = 'sync-roots-unverified' } }
    try {
        $root = [IO.Path]::GetFullPath($FixtureRoot)
        if ($root -notmatch '^[A-Za-z]:\\' -or $root.Substring(2).Contains(':')) {
            return @{ Reason = 'unsafe-fixture-root' }
        }
        $root = $root.TrimEnd('\')
        if ($root.Length -le 2) { return @{ Reason = 'unsafe-fixture-root' } }
        for ($dir = [IO.DirectoryInfo]::new($root); $null -ne $dir; $dir = $dir.Parent) {
            $attrs = [IO.File]::GetAttributes($dir.FullName)
            if (-not ($attrs -band [IO.FileAttributes]::Directory) -or ($attrs -band [IO.FileAttributes]::ReparsePoint)) {
                return @{ Reason = 'unsafe-fixture-root' }
            }
        }

        $fixtureVolume = Invoke-JournalNative -Action Volume -Path $root
        if ($fixtureVolume.Error -or $fixtureVolume.IsNetwork -or $fixtureVolume.Volume -ine $Volume -or $fixtureVolume.FileSystem -ine 'NTFS') {
            return @{ Reason = 'fixture-volume-mismatch'; Error = $fixtureVolume.Error }
        }
        $protected = @($ProbePath) +
            @($Config.Pairs | Where-Object { $_ } | ForEach-Object { [string]$_.Local }) +
            @($Config.PrivatePaths | Where-Object { $_ } | ForEach-Object { [string]$_.Path })
        foreach ($protectedPath in ($protected | Select-Object -Unique)) {
            if ($protectedPath -notmatch '^[A-Za-z]:\\') { return @{ Reason = 'sync-roots-unverified' } }
            $full = [IO.Path]::GetFullPath($protectedPath)
            if (Test-JournalPathWithin $root $full) { return @{ Reason = 'fixture-inside-sync-root' } }
            if ($fixtureVolume.CanonicalPath) {
                $protectedVolume = Invoke-JournalNative -Action Volume -Path $full
                if ($protectedVolume.Error -or -not $protectedVolume.Volume) {
                    return @{ Reason = 'sync-roots-unverified'; Error = $protectedVolume.Error }
                }
                if ($protectedVolume.Volume -ieq $Volume) {
                    if (-not $protectedVolume.CanonicalPath) { return @{ Reason = 'sync-roots-unverified' } }
                    if (Test-JournalPathWithin $fixtureVolume.CanonicalPath $protectedVolume.CanonicalPath) {
                        return @{ Reason = 'fixture-inside-sync-root' }
                    }
                }
            }
        }
        return @{ Path = $root; CanonicalPath = $fixtureVolume.CanonicalPath }
    }
    catch { return @{ Reason = 'unsafe-fixture-root' } }
}

function Get-JournalOperationError {
    param($Exception)
    for ($cause = $Exception; $null -ne $cause; $cause = $cause.InnerException) {
        if ($cause -is [ComponentModel.Win32Exception]) { return $cause.NativeErrorCode }
    }
    [string]$Exception.GetType().Name
}

function Invoke-ChangeJournalProbe {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string]$FixtureRoot, [hashtable]$Config)

    $result = [ordered]@{
        Volume = $null; FileSystem = $null; VolumeError = $null
        Elevated = $null; Integrity = $null; ElevationType = $null; IdentityError = $null
        Query = @{ Ok = $false; Error = $null; JournalId = $null; FirstUsn = $null; NextUsn = $null }
        Read = @{ Ok = $false; Error = $null; Records = 0; Api = $null; Compatible = $false
            DocumentedError = $null; StartUsn = $null; NextUsn = $null }
        Rename = @{ Ok = $false; Reason = 'unverified'; Error = $null; CleanupError = $null }
        MapParent = @{ Ok = $false; Error = $null }
        CanAccelerate = $false
    }
    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        $identity = Invoke-JournalNative -Action Identity
        $result.Elevated = $identity.Elevated
        $result.Integrity = $identity.Integrity
        $result.ElevationType = $identity.ElevationType
        $result.IdentityError = $identity.Error
        $volume = Invoke-JournalNative -Action Volume -Path $fullPath
        $result.Volume = $volume.Volume
        $result.FileSystem = $volume.FileSystem
        $result.VolumeError = $volume.Error
    }
    catch { $result.VolumeError = Get-JournalOperationError $_.Exception; return $result }
    if ($volume.Error -or -not $volume.Volume -or $volume.IsNetwork -or $volume.FileSystem -ine 'NTFS') {
        $result.Query.Error = 'unsupported-volume'
        return $result
    }

    $native = @{ Path = $fullPath; Volume = $volume.Volume }
    try {
        $query = Invoke-JournalNative -Action Query @native
        foreach ($field in 'Ok','Error','JournalId','FirstUsn','NextUsn') { $result.Query[$field] = $query.$field }
    }
    catch { $result.Query.Error = Get-JournalOperationError $_.Exception; return $result }
    if (-not $result.Query.Ok) { return $result }

    $fixture = Get-JournalFixtureRoot -FixtureRoot $FixtureRoot -ProbePath $fullPath -Volume $volume.Volume -Config $Config
    if ($fixture.Reason) { $result.Rename.Reason = $fixture.Reason; $result.Rename.Error = $fixture.Error }
    $start = $query.FirstUsn
    if ($fixture.Path) { $start = $query.NextUsn }
    $result.Read.StartUsn = $start
    $read = $null
    $created = $null
    $childIdentity = $null
    $oldName = $newName = $null
    try {
        $read = Invoke-JournalNative -Action Read @native -JournalId $query.JournalId -StartUsn $start
        if ($fixture.Path -and $read.Ok) {
            $nonce = 'pikpak-journal-' + [guid]::NewGuid().ToString('N')
            $oldName = $nonce + '-old'
            $newName = $nonce + '-new'
            $old = Join-Path $fixture.Path $oldName
            $new = Join-Path $fixture.Path $newName
            try {
                $childIdentity = Invoke-JournalFixtureOperation -Action Create -Path $old -ExpectedParent $fixture.CanonicalPath
                $created = $old
                $null = Invoke-JournalFixtureOperation -Action Rename -Path $old -Destination $new -ExpectedParent $fixture.CanonicalPath -ExpectedChild $childIdentity
                $created = $new
                $result.Rename.Reason = 'rename-records-not-found'
                $read = Invoke-JournalNative -Action Read @native -JournalId $query.JournalId -StartUsn $start
            }
            catch {
                $result.Rename.Reason = 'fixture-operation-failed'
                $result.Rename.Error = Get-JournalOperationError $_.Exception
                if (-not $created -and [IO.Directory]::Exists($old)) { $result.Rename.CleanupError = 'fixture-child-unverified' }
                if ($created -eq $new) {
                    $read = $null
                    $result.Read.Error = $result.Rename.Error
                }
            }
        }

        if ($null -eq $read) { return $result }
        $records = @($read.Records | Where-Object { $null -ne $_ })
        $result.Read.Ok = [bool]$read.Ok
        $result.Read.Error = $read.Error
        $result.Read.Api = $read.Api
        $result.Read.Records = $records.Count
        $result.Read.NextUsn = $read.NextUsn
        $result.Read.DocumentedError = $read.DocumentedError
        $result.Read.Compatible = $read.Ok -and $read.Api -ceq 'FSCTL_READ_USN_JOURNAL' -and $read.Compatible -ne $false
        if (-not $read.Ok) { return $result }

        $parentReference = $null
        if ($created -and $result.Rename.Reason -eq 'rename-records-not-found') {
            $previous = $records | Where-Object {
                $_.MajorVersion -in 2,3 -and $_.FileName -ceq $oldName -and ($_.Reason -band 0x1000) -and $_.Usn -ge $start
            } | Select-Object -First 1
            if ($previous -and $previous.FileReference -and $previous.ParentReference) {
                $next = $records | Where-Object {
                    $_.FileName -ceq $newName -and ($_.Reason -band 0x2000) -and
                    $_.Usn -gt $previous.Usn -and $_.MajorVersion -eq $previous.MajorVersion -and
                    $_.FileReference -ceq $previous.FileReference -and $_.ParentReference -ceq $previous.ParentReference
                } | Select-Object -First 1
                if ($next) {
                    $result.Rename.Ok = $true
                    $result.Rename.Reason = $null
                    $parentReference = $next.ParentReference
                }
            }
        }
        elseif (-not $created) {
            $first = $records | Where-Object ParentReference | Select-Object -First 1
            $parentReference = $first.ParentReference
        }
        if (-not $parentReference) { $result.MapParent.Error = 'no-parent-reference'; return $result }
        try {
            $mapped = Invoke-JournalNative -Action MapParent @native -ParentReference $parentReference
            $result.MapParent.Ok = [bool]$mapped.Ok
            $result.MapParent.Error = $mapped.Error
            if ($result.Rename.Ok -and $mapped.Ok) {
                $expected = $fixture.CanonicalPath
                if (-not $expected) { $expected = $fixture.Path }
                if (-not $mapped.Path -or ([string]$mapped.Path).TrimEnd('\') -ine $expected.TrimEnd('\')) {
                    $result.MapParent.Ok = $false
                    $result.MapParent.Error = 'unexpected-parent'
                }
            }
        }
        catch { $result.MapParent.Error = Get-JournalOperationError $_.Exception }
    }
    catch { $result.Read.Error = Get-JournalOperationError $_.Exception }
    finally {
        if ($created) {
            try {
                $null = Invoke-JournalFixtureOperation -Action Remove -Path $created -ExpectedParent $fixture.CanonicalPath -ExpectedChild $childIdentity
            }
            catch { $result.Rename.CleanupError = Get-JournalOperationError $_.Exception }
        }
    }
    $result.CanAccelerate = $result.Elevated -eq $false -and $result.Integrity -ceq 'Medium' -and -not $result.IdentityError -and
        $result.Read.Compatible -and $result.Rename.Ok -and -not $result.Rename.CleanupError -and $result.MapParent.Ok
    return $result
}
