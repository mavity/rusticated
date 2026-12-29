using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using ZstdSharp;

internal static class Program
{
    private const uint MemCommit = 0x1000;
    private const uint MemReserve = 0x2000;
    private const uint MemRelease = 0x8000;
    private const uint PageExecuteReadWrite = 0x40;
    private const uint ConsoleCodePageUtf8 = 65001;
    private static readonly int PrefixAbiOffset = 0x20000;
    private const ushort ProcessorArchitectureAmd64 = 9;
    private const ushort ProcessorArchitectureArm64 = 12;
    private const int MaximumComponentSize = 128 * 1024 * 1024;
    private const string InternalResourcePrefix = "MohabbatNext.Internal.";

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr LoadLibraryCallback(
        [MarshalAs(UnmanagedType.LPStr)] string name);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr GetProcAddressCallback(
        IntPtr module,
        [MarshalAs(UnmanagedType.LPStr)] string name);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr AllocCallback(UIntPtr size);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void FreeCallback(IntPtr address);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int PlatformEntry();

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowsPlatformHost
    {
        public IntPtr LoadLibrary;
        public IntPtr GetProcAddress;
        public IntPtr Alloc;
        public IntPtr Free;
        public IntPtr RuntimeSlice;
        public UIntPtr RuntimeSliceSize;
        public IntPtr Argv;
        public UIntPtr Argc;
        public IntPtr WasmPayload;
        public UIntPtr WasmPayloadSize;
        public IntPtr KwemuPayload;
        public UIntPtr KwemuPayloadSize;
        public IntPtr NodePayload;
        public UIntPtr NodePayloadSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SystemInfo
    {
        public ushort ProcessorArchitecture;
        public ushort Reserved;
        public uint PageSize;
        public IntPtr MinimumApplicationAddress;
        public IntPtr MaximumApplicationAddress;
        public UIntPtr ActiveProcessorMask;
        public uint NumberOfProcessors;
        public uint ProcessorType;
        public uint AllocationGranularity;
        public ushort ProcessorLevel;
        public ushort ProcessorRevision;
    }

    [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
    private static unsafe void PrecommitStack()
    {
        const int bytes = 512 * 1024;
        byte* p = stackalloc byte[bytes];
        for (int i = 0; i < bytes; i += 4096)
        {
            p[i] = 0;
        }
    }

    private static int Main(string[] args)
    {
        AppDomain.CurrentDomain.AssemblyResolve += ResolveEmbeddedAssembly;

        string platformOverride;
        args = ExtractControlArgs(args, out platformOverride, out s_poolHostPath);

        if (Environment.GetEnvironmentVariable("MOHABBAT_USE_NODE") == "1")
        {
            platformOverride = "node";
        }

        if (!string.IsNullOrEmpty(platformOverride))
        {
            string normalized = NormalizePlatformOverride(platformOverride);
            if (normalized == null)
            {
                Console.Error.WriteLine(
                    "[mohabbat] Invalid --platform: '{0}'. Available on Windows: node, windows-x86_64, windows-aarch64, amd64, x64, arm64",
                    platformOverride);
                return 1;
            }
            if (normalized == "node")
            {
                return RunNodeMode(args);
            }
            string currentArch = GetArchitecture();
            if (normalized == "windows-x86_64" && currentArch == "aarch64")
            {
                return RunEmulatedX64Host(args);
            }
            if (normalized == "windows-aarch64" && currentArch != "aarch64")
            {
                Console.Error.WriteLine("[mohabbat] Cannot run windows-aarch64 on {0} host.", currentArch);
                return 1;
            }
        }

        string profileDir;
        args = ProfilerSession.ExtractProfileDir(args, out profileDir);
        ProfilerSession profiler = profileDir != null ? new ProfilerSession(profileDir) : null;

        IntPtr platformAlloc = IntPtr.Zero;
        IntPtr argumentVector = IntPtr.Zero;
        UIntPtr argumentCount = UIntPtr.Zero;
        GCHandle platformPin = new GCHandle();
        GCHandle runtimePin = new GCHandle();
        GCHandle wasmPin = new GCHandle();
        GCHandle kwemuPin = new GCHandle();
        GCHandle nodePin = new GCHandle();
        LoadLibraryCallback loadLibrary = LoadLibrary;
        GetProcAddressCallback getProcAddress = GetProcAddress;
        AllocCallback alloc = Allocate;
        FreeCallback free = Free;
        uint previousInputCodePage = GetConsoleCP();
        uint previousOutputCodePage = GetConsoleOutputCP();
        if (previousInputCodePage != 0)
        {
            if (!SetConsoleCP(ConsoleCodePageUtf8))
            {
                WriteLastError("SetConsoleCP(UTF-8)");
            }
        }
        if (previousOutputCodePage != 0)
        {
            if (!SetConsoleOutputCP(ConsoleCodePageUtf8))
            {
                WriteLastError("SetConsoleOutputCP(UTF-8)");
            }
        }

        try
        {
            string[] guestArgs = new string[args.Length + 1];
            string exePath = GetExePath();
            guestArgs[0] = !string.IsNullOrEmpty(exePath)
                ? exePath
                : AppDomain.CurrentDomain.FriendlyName;
            Array.Copy(args, 0, guestArgs, 1, args.Length);
            argumentVector = AllocateArgumentVector(guestArgs, out argumentCount);

            string architecture = GetArchitecture();
            byte[] platform = ReadComponent("platform-windows-" + architecture);
            byte[] runtime = ReadComponent("runtime-" + architecture);
            byte[] wasm = ReadComponent("brain.wasm");
            byte[] kwemu = TryReadComponent("ddlj.wasm") ?? TryReadComponent("kwemu.wasm");
            byte[] node = TryReadComponent("node.wasm") ?? kwemu;

            platformPin = GCHandle.Alloc(platform, GCHandleType.Pinned);
            runtimePin = GCHandle.Alloc(runtime, GCHandleType.Pinned);
            wasmPin = GCHandle.Alloc(wasm, GCHandleType.Pinned);
            if (kwemu != null && kwemu.Length > 0)
            {
                kwemuPin = GCHandle.Alloc(kwemu, GCHandleType.Pinned);
            }
            if (node != null && node.Length > 0)
            {
                nodePin = GCHandle.Alloc(node, GCHandleType.Pinned);
            }
            int totalPlatformSize = PrefixAbiOffset + platform.Length;
            platformAlloc = VirtualAlloc(
                IntPtr.Zero,
                new UIntPtr((uint)totalPlatformSize),
                MemCommit | MemReserve,
                PageExecuteReadWrite);
            if (platformAlloc == IntPtr.Zero)
            {
                WriteLastError("VirtualAlloc for platform abstraction");
                return 1;
            }

            IntPtr platformCode = new IntPtr(platformAlloc.ToInt64() + PrefixAbiOffset);
            Marshal.Copy(platform, 0, platformCode, platform.Length);
            if (!FlushInstructionCache(
                    GetCurrentProcess(),
                    platformCode,
                    new UIntPtr((uint)platform.Length)))
            {
                WriteLastError("FlushInstructionCache for platform abstraction");
                return 1;
            }

            var host = new WindowsPlatformHost
            {
                LoadLibrary = Marshal.GetFunctionPointerForDelegate(loadLibrary),
                GetProcAddress =
                    Marshal.GetFunctionPointerForDelegate(getProcAddress),
                Alloc = Marshal.GetFunctionPointerForDelegate(alloc),
                Free = Marshal.GetFunctionPointerForDelegate(free),
                RuntimeSlice = runtimePin.AddrOfPinnedObject(),
                RuntimeSliceSize = new UIntPtr((uint)runtime.Length),
                Argv = argumentVector,
                Argc = argumentCount,
                WasmPayload = wasmPin.AddrOfPinnedObject(),
                WasmPayloadSize = new UIntPtr((uint)wasm.Length),
                KwemuPayload = kwemuPin.IsAllocated ? kwemuPin.AddrOfPinnedObject() : IntPtr.Zero,
                KwemuPayloadSize = kwemu != null ? new UIntPtr((uint)kwemu.Length) : UIntPtr.Zero,
                NodePayload = nodePin.IsAllocated ? nodePin.AddrOfPinnedObject() : IntPtr.Zero,
                NodePayloadSize = node != null ? new UIntPtr((uint)node.Length) : UIntPtr.Zero,
            };
            Marshal.StructureToPtr(host, platformAlloc, false);

            if (profiler != null)
            {
                profiler.Attach(platformAlloc, platformCode, platform.Length, architecture);
            }

            PlatformEntry entry =
                Marshal.GetDelegateForFunctionPointer<PlatformEntry>(platformCode);
            int status = 0;
            var worker = new System.Threading.Thread(() =>
            {
                PrecommitStack();
                if (profiler != null)
                {
                    profiler.BeginWorkerThread();
                }
                status = entry();
            }, 16 * 1024 * 1024);
            worker.Start();
            worker.Join();
            if (profiler != null)
            {
                profiler.StopAndFlush(status);
            }
            Console.Error.WriteLine(
                "Windows platform abstraction returned unexpectedly (status {0}).",
                status);
            return status == 0 ? 70 : status;
        }
        catch (InvalidOperationException exception)
        {
            Console.Error.WriteLine(exception.Message);
            return 1;
        }
        catch (IOException exception)
        {
            Console.Error.WriteLine(exception.Message);
            return 1;
        }
        catch (UnauthorizedAccessException exception)
        {
            Console.Error.WriteLine(exception.Message);
            return 1;
        }
        finally
        {
            if (profiler != null)
            {
                profiler.Dispose();
            }
            if (platformAlloc != IntPtr.Zero)
            {
                VirtualFree(platformAlloc, UIntPtr.Zero, MemRelease);
            }
            if (argumentVector != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(argumentVector);
            }
            if (platformPin.IsAllocated)
            {
                platformPin.Free();
            }
            if (runtimePin.IsAllocated)
            {
                runtimePin.Free();
            }
            if (wasmPin.IsAllocated)
            {
                wasmPin.Free();
            }
            if (kwemuPin.IsAllocated)
            {
                kwemuPin.Free();
            }
            if (nodePin.IsAllocated)
            {
                nodePin.Free();
            }
            if (previousInputCodePage != 0)
            {
                if (!SetConsoleCP(previousInputCodePage))
                {
                    WriteLastError("restore SetConsoleCP");
                }
            }
            if (previousOutputCodePage != 0)
            {
                if (!SetConsoleOutputCP(previousOutputCodePage))
                {
                    WriteLastError("restore SetConsoleOutputCP");
                }
            }
            GC.KeepAlive(loadLibrary);
            GC.KeepAlive(getProcAddress);
            GC.KeepAlive(alloc);
            GC.KeepAlive(free);
        }
    }

    private static IntPtr AllocateArgumentVector(string[] args, out UIntPtr count)
    {
        count = new UIntPtr((uint)args.Length);
        if (args.Length == 0)
        {
            return IntPtr.Zero;
        }

        byte[][] encoded = new byte[args.Length][];
        int dataLength = 0;
        for (int i = 0; i < args.Length; i++)
        {
            encoded[i] = Encoding.UTF8.GetBytes(args[i]);
            if (Array.IndexOf(encoded[i], (byte)0) >= 0)
            {
                throw new InvalidOperationException("Command-line argument contains a NUL byte.");
            }
            dataLength = checked(dataLength + encoded[i].Length + 1);
        }

        int pointerBytes = checked(args.Length * IntPtr.Size);
        int totalBytes = checked(pointerBytes + dataLength);
        IntPtr block = Marshal.AllocHGlobal(totalBytes);
        bool complete = false;
        try
        {
            int dataOffset = pointerBytes;
            for (int i = 0; i < encoded.Length; i++)
            {
                IntPtr argument = IntPtr.Add(block, dataOffset);
                Marshal.WriteIntPtr(block, i * IntPtr.Size, argument);
                Marshal.Copy(encoded[i], 0, argument, encoded[i].Length);
                Marshal.WriteByte(argument, encoded[i].Length, 0);
                dataOffset += encoded[i].Length + 1;
            }
            complete = true;
            return block;
        }
        finally
        {
            if (!complete)
            {
                Marshal.FreeHGlobal(block);
            }
        }
    }

    private static byte[] s_sharedPool;
    private static string s_poolHostPath;

    private static string[] ExtractControlArgs(string[] args, out string platformOverride, out string poolHostPath)
    {
        platformOverride = null;
        poolHostPath = null;
        var kept = new List<string>(args.Length);
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a == "--platform" && i + 1 < args.Length)
            {
                platformOverride = args[++i];
            }
            else if (a.StartsWith("--platform=", StringComparison.Ordinal))
            {
                platformOverride = a.Substring("--platform=".Length);
            }
            else if (a == "--mohabbat-pool-host" && i + 1 < args.Length)
            {
                poolHostPath = args[++i];
            }
            else
            {
                kept.Add(a);
            }
        }
        return kept.ToArray();
    }

    private static string NormalizePlatformOverride(string value)
    {
        switch (value)
        {
            case "node":
                return "node";
            case "windows-x86_64":
            case "windows-amd64":
            case "amd64":
            case "x64":
                return "windows-x86_64";
            case "windows-aarch64":
            case "windows-arm64":
            case "arm64":
                return "windows-aarch64";
            default:
                return null;
        }
    }

    private static string GetExePath()
    {
        return !string.IsNullOrEmpty(s_poolHostPath) ? s_poolHostPath : typeof(Program).Assembly.Location;
    }

    private static string FindNodeExecutable()
    {
        var candidates = new List<string>();
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        foreach (string dir in pathEnv.Split(Path.PathSeparator))
        {
            if (!string.IsNullOrWhiteSpace(dir))
            {
                candidates.Add(Path.Combine(dir.Trim(), "node.exe"));
            }
        }
        string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        if (!string.IsNullOrEmpty(pf)) candidates.Add(Path.Combine(pf, "nodejs", "node.exe"));
        string pfx86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        if (!string.IsNullOrEmpty(pfx86)) candidates.Add(Path.Combine(pfx86, "nodejs", "node.exe"));
        string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!string.IsNullOrEmpty(userProfile))
        {
            candidates.Add(Path.Combine(userProfile, ".volta", "bin", "node.exe"));
            string fnmDir = Path.Combine(userProfile, ".fnm", "node-versions");
            if (Directory.Exists(fnmDir))
            {
                foreach (string d in Directory.GetDirectories(fnmDir))
                {
                    candidates.Add(Path.Combine(d, "installation", "node.exe"));
                }
            }
        }
        string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (!string.IsNullOrEmpty(appData))
        {
            string nvmDir = Path.Combine(appData, "nvm");
            if (Directory.Exists(nvmDir))
            {
                foreach (string d in Directory.GetDirectories(nvmDir, "v*"))
                {
                    candidates.Add(Path.Combine(d, "node.exe"));
                }
            }
        }

        foreach (string cand in candidates)
        {
            if (File.Exists(cand))
            {
                return cand;
            }
        }
        return null;
    }

    private static int RunNodeMode(string[] args)
    {
        string nodeBin = FindNodeExecutable();
        if (string.IsNullOrEmpty(nodeBin))
        {
            Console.Error.WriteLine("[mohabbat] Node.js (node.exe) not found in PATH or standard install directories.");
            return 1;
        }

        string exePath = GetExePath();
        ulong poolOff, poolLen, starterOff, starterLen, zstdOff, zstdLen;
        byte[] starterBytes;
        using (var fs = new FileStream(exePath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            if (fs.Length < 64)
            {
                Console.Error.WriteLine("[mohabbat] Executable does not contain Node mode metadata (MHBTNODE).");
                return 1;
            }
            fs.Seek(-64, SeekOrigin.End);
            byte[] trailers = new byte[64];
            int total = 0;
            while (total < 64)
            {
                int n = fs.Read(trailers, total, 64 - total);
                if (n <= 0) break;
                total += n;
            }
            if (total != 64 ||
                Encoding.ASCII.GetString(trailers, 32, 8) != "MHBTNODE" ||
                Encoding.ASCII.GetString(trailers, 56, 8) != "MHBTTAIL")
            {
                Console.Error.WriteLine("[mohabbat] Node mode is not included in this executable.");
                return 1;
            }
            starterOff = BitConverter.ToUInt64(trailers, 0);
            starterLen = BitConverter.ToUInt64(trailers, 8);
            zstdOff = BitConverter.ToUInt64(trailers, 16);
            zstdLen = BitConverter.ToUInt64(trailers, 24);
            poolOff = BitConverter.ToUInt64(trailers, 40);
            poolLen = BitConverter.ToUInt64(trailers, 48);

            starterBytes = new byte[starterLen];
            fs.Seek((long)starterOff, SeekOrigin.Begin);
            int sRead = 0;
            while (sRead < starterBytes.Length)
            {
                int n = fs.Read(starterBytes, sRead, starterBytes.Length - sRead);
                if (n <= 0) break;
                sRead += n;
            }
            if (sRead != starterBytes.Length)
            {
                Console.Error.WriteLine("[mohabbat] Failed to read Node starter script.");
                return 1;
            }
        }

        string tempStarter = Path.Combine(Path.GetTempPath(), "mohabbat-starter-" + Guid.NewGuid().ToString("N") + ".mjs");
        try
        {
            File.WriteAllBytes(tempStarter, starterBytes);
            var psi = new ProcessStartInfo
            {
                FileName = nodeBin,
                Arguments = BuildCommandLine(new[]
                {
                    tempStarter,
                    exePath,
                    poolOff.ToString(),
                    poolLen.ToString(),
                    zstdOff.ToString(),
                    zstdLen.ToString(),
                }, args),
                UseShellExecute = false,
            };
            using (var proc = Process.Start(psi))
            {
                proc.WaitForExit();
                return proc.ExitCode;
            }
        }
        finally
        {
            try { if (File.Exists(tempStarter)) File.Delete(tempStarter); } catch { }
        }
    }

    private static int RunEmulatedX64Host(string[] args)
    {
        byte[] x64Host = ReadComponent("windows-host-x64.exe");
        string exePath = GetExePath();
        string tempHost = Path.Combine(Path.GetTempPath(), "mohabbat-x64-" + Guid.NewGuid().ToString("N") + ".exe");
        try
        {
            File.WriteAllBytes(tempHost, x64Host);
            var psi = new ProcessStartInfo
            {
                FileName = tempHost,
                Arguments = BuildCommandLine(new[] { "--mohabbat-pool-host", exePath }, args),
                UseShellExecute = false,
            };
            using (var proc = Process.Start(psi))
            {
                proc.WaitForExit();
                return proc.ExitCode;
            }
        }
        finally
        {
            try { if (File.Exists(tempHost)) File.Delete(tempHost); } catch { }
        }
    }

    private static string BuildCommandLine(string[] prefix, string[] tail)
    {
        var sb = new StringBuilder();
        Action<string> appendArg = (arg) =>
        {
            if (sb.Length > 0) sb.Append(' ');
            if (arg.Length == 0 || arg.IndexOfAny(new[] { ' ', '\t', '"', '\n', '\v' }) >= 0)
            {
                sb.Append('"');
                int backslashes = 0;
                foreach (char c in arg)
                {
                    if (c == '\\')
                    {
                        backslashes++;
                    }
                    else if (c == '"')
                    {
                        sb.Append('\\', backslashes * 2 + 1);
                        sb.Append('"');
                        backslashes = 0;
                    }
                    else
                    {
                        if (backslashes > 0) { sb.Append('\\', backslashes); backslashes = 0; }
                        sb.Append(c);
                    }
                }
                if (backslashes > 0) sb.Append('\\', backslashes * 2);
                sb.Append('"');
            }
            else
            {
                sb.Append(arg);
            }
        };
        foreach (string a in prefix) appendArg(a);
        foreach (string a in tail) appendArg(a);
        return sb.ToString();
    }

    private static byte[] LoadSharedPool()
    {
        if (s_sharedPool != null)
        {
            return s_sharedPool;
        }
        string exePath = GetExePath();
        if (string.IsNullOrEmpty(exePath) || !File.Exists(exePath))
        {
            throw new InvalidOperationException("Cannot locate executable to read shared compressed pool.");
        }
        using (var fs = new FileStream(exePath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            if (fs.Length < 24)
            {
                throw new InvalidOperationException("Executable is too small to contain shared pool trailer.");
            }
            fs.Seek(-24, SeekOrigin.End);
            byte[] trailer = new byte[24];
            int trRead = 0;
            while (trRead < 24)
            {
                int n = fs.Read(trailer, trRead, 24 - trRead);
                if (n <= 0) break;
                trRead += n;
            }
            if (trRead != 24 || Encoding.ASCII.GetString(trailer, 16, 8) != "MHBTTAIL")
            {
                throw new InvalidOperationException("Shared pool trailer (MHBTTAIL) not found.");
            }
            long poolOffset = BitConverter.ToInt64(trailer, 0);
            long poolLength = BitConverter.ToInt64(trailer, 8);
            if (poolOffset <= 0 || poolLength <= 0 || poolLength > MaximumComponentSize || poolOffset + poolLength > fs.Length - 24)
            {
                throw new InvalidOperationException("Shared pool range in trailer is invalid.");
            }
            fs.Seek(poolOffset, SeekOrigin.Begin);
            byte[] compressed = new byte[(int)poolLength];
            int total = 0;
            while (total < compressed.Length)
            {
                int n = fs.Read(compressed, total, compressed.Length - total);
                if (n <= 0)
                {
                    throw new InvalidOperationException("Unexpected EOF reading shared compressed pool.");
                }
                total += n;
            }
            int decodedLen = DecodeBase122hInPlace(compressed);
            byte[] pool = DecompressZstandard(compressed, decodedLen);
            if (pool.Length < 16 || Encoding.ASCII.GetString(pool, 0, 8) != "MHBTPOOL")
            {
                throw new InvalidOperationException("Decompressed shared pool has invalid magic.");
            }
            s_sharedPool = pool;
            return s_sharedPool;
        }
    }

    private static byte[] TryReadComponent(string name)
    {
        byte[] pool = LoadSharedPool();
        uint version = BitConverter.ToUInt32(pool, 8);
        uint count = BitConverter.ToUInt32(pool, 12);
        if (version != 1 || 16 + (long)count * 40 > pool.Length)
        {
            throw new InvalidOperationException("Shared pool header is invalid.");
        }
        for (uint i = 0; i < count; i++)
        {
            int tocOff = 16 + (int)i * 40;
            int nameLen = 0;
            while (nameLen < 32 && pool[tocOff + nameLen] != 0)
            {
                nameLen++;
            }
            string entryName = Encoding.UTF8.GetString(pool, tocOff, nameLen);
            if (entryName == name)
            {
                int off = (int)BitConverter.ToUInt32(pool, tocOff + 32);
                int len = (int)BitConverter.ToUInt32(pool, tocOff + 36);
                if (len <= 0 || off < 0 || (long)off + len > pool.Length)
                {
                    throw new InvalidOperationException("Shared pool entry has invalid bounds: " + name);
                }
                byte[] copy = new byte[len];
                Buffer.BlockCopy(pool, off, copy, 0, len);
                return copy;
            }
        }
        return null;
    }

    private static byte[] ReadComponent(string resourceName)
    {
        byte[] component = TryReadComponent(resourceName);
        if (component == null)
        {
            throw new InvalidOperationException(
                "Shared pool component is missing: " + resourceName);
        }
        if (component.Length == 0 || component.Length > MaximumComponentSize)
        {
            throw new InvalidOperationException(
                "Shared pool component has an invalid size: " + resourceName);
        }
        return component;
    }

    private static int DecodeBase122hInPlace(byte[] buf)
    {
        int[] forbidden = { 0x00, 0x0D, 0x3C };
        int inIdx = 0;
        int outIdx = 0;
        int acc = 0;
        int bits = 0;

        while (inIdx < buf.Length)
        {
            int b0 = buf[inIdx];
            if (b0 < 0x80)
            {
                inIdx++;
                acc = (acc << 7) | b0;
                bits += 7;
                if (bits >= 8)
                {
                    bits -= 8;
                    buf[outIdx++] = (byte)(acc >> bits);
                    acc &= (1 << bits) - 1;
                }
            }
            else
            {
                if (inIdx + 1 >= buf.Length)
                {
                    throw new InvalidOperationException("Truncated UTF-8 in Base122h pool.");
                }
                int b1 = buf[inIdx + 1];
                if ((b0 & 0xE0) != 0xC0 || (b1 & 0xC0) != 0x80)
                {
                    throw new InvalidOperationException("Invalid UTF-8 in Base122h pool.");
                }
                int cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F);
                if (cp < 0x100 || cp >= 0x300)
                {
                    throw new InvalidOperationException("Invalid Base122h code point in pool.");
                }
                inIdx += 2;
                int val = cp - 0x100;
                int k = val >> 7;
                int lo = val & 0x7F;
                if (k < 3)
                {
                    acc = (acc << 7) | forbidden[k];
                    bits += 7;
                    if (bits >= 8)
                    {
                        bits -= 8;
                        buf[outIdx++] = (byte)(acc >> bits);
                        acc &= (1 << bits) - 1;
                    }
                    acc = (acc << 7) | lo;
                    bits += 7;
                    if (bits >= 8)
                    {
                        bits -= 8;
                        buf[outIdx++] = (byte)(acc >> bits);
                        acc &= (1 << bits) - 1;
                    }
                }
                else
                {
                    if (inIdx != buf.Length)
                    {
                        throw new InvalidOperationException("Trailing data after Base122h EOF sentinel.");
                    }
                    acc = (acc << 7) | lo;
                    bits += 7;
                    if (bits >= 8)
                    {
                        bits -= 8;
                        buf[outIdx++] = (byte)(acc >> bits);
                        acc &= (1 << bits) - 1;
                    }
                }
            }
        }
        return outIdx;
    }

    private static byte[] DecompressZstandard(byte[] compressed, int length)
    {
        if (length != compressed.Length)
        {
            Array.Resize(ref compressed, length);
        }
        using (var decompressor = new Decompressor())
        {
            return decompressor.Unwrap(compressed).ToArray();
        }
    }

    private static Assembly ResolveEmbeddedAssembly(
        object sender,
        ResolveEventArgs args)
    {
        string assemblyName = new AssemblyName(args.Name).Name;
        string resourceName =
            InternalResourcePrefix + assemblyName + ".dll";
        using (Stream resource =
            typeof(Program).Assembly.GetManifestResourceStream(resourceName))
        {
            if (resource == null)
            {
                return null;
            }
            using (var buffer = new MemoryStream())
            {
                resource.CopyTo(buffer);
                return Assembly.Load(buffer.ToArray());
            }
        }
    }

    private static string GetArchitecture()
    {
        if (!Environment.Is64BitProcess)
        {
            throw new InvalidOperationException(
                "A 64-bit Windows process is required.");
        }

        SystemInfo systemInfo;
        GetSystemInfo(out systemInfo);
        if (systemInfo.ProcessorArchitecture == ProcessorArchitectureAmd64)
        {
            return "x86_64";
        }
        if (systemInfo.ProcessorArchitecture == ProcessorArchitectureArm64)
        {
            return "aarch64";
        }
        throw new InvalidOperationException(
            string.Format(
                "Unsupported Windows process architecture: {0}.",
                systemInfo.ProcessorArchitecture));
    }

    private static IntPtr LoadLibrary(string name)
    {
        IntPtr module = LoadLibraryNative(name);
        if (module == IntPtr.Zero)
        {
            WriteLastError("LoadLibrary(" + name + ")");
        }
        return module;
    }

    private static IntPtr GetProcAddress(IntPtr module, string name)
    {
        IntPtr address = GetProcAddressNative(module, name);
        if (address == IntPtr.Zero)
        {
            WriteLastError("GetProcAddress(" + name + ")");
        }
        return address;
    }

    private static IntPtr Allocate(UIntPtr size)
    {
        IntPtr address = VirtualAlloc(
            IntPtr.Zero,
            size,
            MemCommit | MemReserve,
            PageExecuteReadWrite);
        if (address == IntPtr.Zero)
        {
            WriteLastError("VirtualAlloc for runtime slice");
        }
        return address;
    }

    private static void Free(IntPtr address)
    {
        if (address != IntPtr.Zero &&
            !VirtualFree(address, UIntPtr.Zero, MemRelease))
        {
            WriteLastError("VirtualFree");
        }
    }

    private static void WriteLastError(string operation)
    {
        int error = Marshal.GetLastWin32Error();
        Console.Error.WriteLine(
            "{0} failed with Win32 error {1}.",
            operation,
            error);
    }

    [DllImport("kernel32.dll", EntryPoint = "LoadLibraryA", SetLastError = true)]
    private static extern IntPtr LoadLibraryNative(
        [MarshalAs(UnmanagedType.LPStr)] string name);

    [DllImport("kernel32.dll", EntryPoint = "GetProcAddress", SetLastError = true)]
    private static extern IntPtr GetProcAddressNative(
        IntPtr module,
        [MarshalAs(UnmanagedType.LPStr)] string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr VirtualAlloc(
        IntPtr address,
        UIntPtr size,
        uint allocationType,
        uint protect);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool VirtualFree(
        IntPtr address,
        UIntPtr size,
        uint freeType);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleCP();

    [DllImport("kernel32.dll")]
    private static extern uint GetConsoleOutputCP();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetConsoleCP(uint codePage);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetConsoleOutputCP(uint codePage);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FlushInstructionCache(
        IntPtr process,
        IntPtr address,
        UIntPtr size);

    [DllImport("kernel32.dll")]
    private static extern void GetSystemInfo(out SystemInfo systemInfo);

}
