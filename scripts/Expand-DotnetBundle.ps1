[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][string]$Destination
)
$ErrorActionPreference = 'Stop'

# The .NET bundle v6 manifest is independent of Authenticode's trailing data.
# https://github.com/dotnet/runtime/tree/main/src/installer/managed/Microsoft.NET.HostModel/Bundle
if (-not ('Quickminder.BundleReader' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
namespace Quickminder {
    public static class BundleReader {
        public static void Expand(string executable, string destination) {
            byte[] data = File.ReadAllBytes(executable);
            byte[] marker = Convert.FromHexString("8b1202b96a612038727b930214d7a03213f5b9e6efae3318ee3b2dce24b36aae");
            int position = data.AsSpan().IndexOf(marker);
            if (position < 8) throw new InvalidDataException("Not a .NET single-file bundle.");
            long header = BitConverter.ToInt64(data, position - 8);
            if (header <= 0 || header >= data.LongLength) throw new InvalidDataException("Invalid bundle header.");
            using var stream = new MemoryStream(data, false);
            using var reader = new BinaryReader(stream, Encoding.UTF8);
            stream.Position = header;
            uint major = reader.ReadUInt32(), minor = reader.ReadUInt32();
            if (major != 6 || minor != 0) throw new InvalidDataException($"Unsupported bundle format {major}.{minor}.");
            int count = reader.ReadInt32();
            if (count < 1 || count > 10000) throw new InvalidDataException("Invalid bundle entry count.");
            reader.ReadString();
            for (int i = 0; i < 5; i++) reader.ReadInt64(); // deps/config locations and flags
            string root = Path.GetFullPath(destination) + Path.DirectorySeparatorChar;
            if (Directory.Exists(destination)) throw new IOException("Extraction destination already exists.");
            Directory.CreateDirectory(destination);
            for (int i = 0; i < count; i++) {
                long offset = reader.ReadInt64(), size = reader.ReadInt64(), compressed = reader.ReadInt64();
                reader.ReadByte();
                string path = reader.ReadString();
                if (offset < 0 || size < 0 || size > int.MaxValue || offset > data.LongLength - size || compressed != 0)
                    throw new InvalidDataException("Invalid or compressed bundle entry; refusing incomplete inventory.");
                string target = Path.GetFullPath(Path.Combine(root, path));
                if (Path.IsPathRooted(path) || !target.StartsWith(root, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Unsafe bundle path.");
                Directory.CreateDirectory(Path.GetDirectoryName(target));
                using var output = new FileStream(target, FileMode.CreateNew);
                output.Write(data, checked((int)offset), checked((int)size));
            }
        }
    }
}
'@
}
[Quickminder.BundleReader]::Expand([IO.Path]::GetFullPath($Executable), [IO.Path]::GetFullPath($Destination))
