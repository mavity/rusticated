using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

internal sealed class ProfilerSession : IDisposable
{
    private const uint ProfileMagic = 0x50524F46; // 'PROF'
    private const int ProfileHeaderOffset = 0x0800;
    private const int RuntimeHeaderOffset = 0x0400;
    private const uint ContextAmd64ControlInteger = 0x00100003;
    private const uint ContextArm64ControlInteger = 0x00400003;
    private const uint ThreadSuspendResume = 0x0002;
    private const uint ThreadGetContext = 0x0008;
    private const uint ThreadQueryInformation = 0x0040;
    private const int MaxDepth = 32;
    private const int InitialSampleCapacity = 65536;

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ExitCallback(int code);

    [StructLayout(LayoutKind.Sequential)]
    private struct MemoryBasicInformation
    {
        public IntPtr BaseAddress;
        public IntPtr AllocationBase;
        public uint AllocationProtect;
        public UIntPtr RegionSize;
        public uint State;
        public uint Protect;
        public uint Type;
    }

    private struct SampleRecord
    {
        public ulong TimestampUs;
        public uint CpuDelta100ns;
        public uint Phase;
        public ulong TickCount;
        public int Depth;
        public int IpStartIndex;
    }

    private readonly string _outDir;
    private readonly long _qpcFreq;
    private readonly long _hostStartQpc;
    private long _attachQpc;

    private IntPtr _platformAlloc;
    private IntPtr _platformCode;
    private int _platformLen;
    private string _arch = "x86_64";
    private IntPtr _workerThreadHandle;
    private ulong _workerStackLow;
    private ulong _workerStackHigh;
    private ExitCallback _exitCallback;

    private Thread _samplerThread;
    private volatile bool _running;
    private int _flushed;

    private SampleRecord[] _samples = new SampleRecord[InitialSampleCapacity];
    private ulong[] _ipPool = new ulong[InitialSampleCapacity * 8];
    private int _sampleCount;
    private int _ipPoolCount;

    public static string[] ExtractProfileDir(string[] args, out string profileDir)
    {
        profileDir = null;
        if (args == null || args.Length == 0)
        {
            return args;
        }
        var kept = new List<string>(args.Length);
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a != null && a.StartsWith("--mohabbat-profile=", StringComparison.Ordinal))
            {
                profileDir = a.Substring("--mohabbat-profile=".Length);
                continue;
            }
            if (string.Equals(a, "--mohabbat-profile", StringComparison.Ordinal) && i + 1 < args.Length)
            {
                profileDir = args[++i];
                continue;
            }
            kept.Add(a);
        }
        return kept.ToArray();
    }

    public ProfilerSession(string outDir)
    {
        _outDir = outDir;
        QueryPerformanceFrequency(out _qpcFreq);
        if (_qpcFreq <= 0) _qpcFreq = 10000000;
        QueryPerformanceCounter(out _hostStartQpc);
        _exitCallback = OnPalExit;
    }

    public unsafe void Attach(IntPtr platformAlloc, IntPtr platformCode, int platformLen, string arch)
    {
        _platformAlloc = platformAlloc;
        _platformCode = platformCode;
        _platformLen = platformLen;
        _arch = string.IsNullOrEmpty(arch) ? "x86_64" : arch;
        QueryPerformanceCounter(out _attachQpc);

        byte* hdr = (byte*)platformAlloc.ToPointer() + ProfileHeaderOffset;
        for (int i = 0; i < 80; i++) hdr[i] = 0;
        *(uint*)(hdr + 0) = ProfileMagic;
        *(ulong*)(hdr + 8) = (ulong)Marshal.GetFunctionPointerForDelegate(_exitCallback).ToInt64();
    }

    public unsafe void BeginWorkerThread()
    {
        if (IntPtr.Size != 8)
        {
            return;
        }
        IntPtr curProc = GetCurrentProcess();
        IntPtr curThread = GetCurrentThread();
        IntPtr dup;
        if (!DuplicateHandle(
                curProc,
                curThread,
                curProc,
                out dup,
                ThreadSuspendResume | ThreadGetContext | ThreadQueryInformation,
                false,
                0))
        {
            return;
        }
        _workerThreadHandle = dup;

        ulong stackProbe = 0;
        MemoryBasicInformation mbi;
        if (VirtualQuery(new IntPtr(&stackProbe), out mbi, (UIntPtr)Marshal.SizeOf(typeof(MemoryBasicInformation))) != UIntPtr.Zero)
        {
            _workerStackLow = (ulong)mbi.BaseAddress.ToInt64();
            _workerStackHigh = _workerStackLow + mbi.RegionSize.ToUInt64();
        }
        else
        {
            _workerStackLow = (ulong)(&stackProbe) > 524288UL ? (ulong)(&stackProbe) - 524288UL : 4096UL;
            _workerStackHigh = (ulong)(&stackProbe) + 65536UL;
        }

        _running = true;
        _samplerThread = new Thread(SamplerLoop);
        _samplerThread.IsBackground = true;
        _samplerThread.Priority = ThreadPriority.Highest;
        _samplerThread.Start();
    }

    private void OnPalExit(int code)
    {
        StopAndFlush(code);
    }

    public void StopAndFlush(int exitCode)
    {
        if (Interlocked.Exchange(ref _flushed, 1) != 0)
        {
            return;
        }
        _running = false;
        if (_samplerThread != null && _samplerThread.IsAlive)
        {
            _samplerThread.Join(2000);
        }
        try
        {
            WriteOutputFiles(exitCode);
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("[mohabbat-profile] failed to write output: " + ex.Message);
        }
    }

    public void Dispose()
    {
        StopAndFlush(0);
        if (_workerThreadHandle != IntPtr.Zero)
        {
            CloseHandle(_workerThreadHandle);
            _workerThreadHandle = IntPtr.Zero;
        }
        GC.KeepAlive(_exitCallback);
    }

    private unsafe void SamplerLoop()
    {
        IntPtr rawCtx = Marshal.AllocHGlobal(1312);
        ulong[] localIps = new ulong[MaxDepth];
        timeBeginPeriod(1);
        try
        {
            long alignedAddr = (rawCtx.ToInt64() + 15L) & ~15L;
            byte* ctx = (byte*)alignedAddr;

            ulong prevCpu100ns = ReadWorkerCpu100ns();
            byte* profHdr = (byte*)_platformAlloc.ToPointer() + ProfileHeaderOffset;

            while (_running)
            {
                Thread.Sleep(1);
                if (!_running) break;

                EnsureCapacity();

                long nowQpc;
                QueryPerformanceCounter(out nowQpc);
                ulong tsUs = (ulong)((nowQpc - _hostStartQpc) * 1000000L / _qpcFreq);
                ulong curCpu = ReadWorkerCpu100ns();
                uint cpuDelta = curCpu >= prevCpu100ns ? (uint)Math.Min(curCpu - prevCpu100ns, (ulong)uint.MaxValue) : 0U;
                prevCpu100ns = curCpu;

                ulong rtBase = *(ulong*)(profHdr + 16);
                ulong tickCount = *(ulong*)(profHdr + 32);
                uint phase = 0;
                if (rtBase != 0)
                {
                    byte* rtHdr = (byte*)rtBase - RuntimeHeaderOffset;
                    phase = *(uint*)(rtHdr + 4);
                }

                int depth = 0;
                uint prevSuspend = SuspendThread(_workerThreadHandle);
                if (prevSuspend != 0xFFFFFFFFU)
                {
                    try
                    {
                        for (int i = 0; i < 1232; i += 8) *(ulong*)(ctx + i) = 0;
                        bool isArm64 = string.Equals(_arch, "aarch64", StringComparison.Ordinal);
                        if (isArm64)
                        {
                            *(uint*)(ctx + 0x00) = ContextArm64ControlInteger;
                        }
                        else
                        {
                            *(uint*)(ctx + 0x30) = ContextAmd64ControlInteger;
                        }
                        if (GetThreadContext(_workerThreadHandle, new IntPtr(ctx)))
                        {
                            ulong sp, fp, pc;
                            ulong lr = 0;
                            if (isArm64)
                            {
                                fp = *(ulong*)(ctx + 0xF0);
                                lr = *(ulong*)(ctx + 0xF8);
                                sp = *(ulong*)(ctx + 0x100);
                                pc = *(ulong*)(ctx + 0x108);
                            }
                            else
                            {
                                sp = *(ulong*)(ctx + 0x98);
                                fp = *(ulong*)(ctx + 0xA0);
                                pc = *(ulong*)(ctx + 0xF8);
                            }
                            localIps[depth++] = pc;
                            if (isArm64 && lr != 0UL && lr != pc && depth < MaxDepth)
                            {
                                localIps[depth++] = lr;
                            }

                            ulong stackLow = _workerStackLow;
                            ulong stackHigh = _workerStackHigh;
                            if (sp >= stackLow && sp < stackHigh)
                            {
                                while (depth < MaxDepth &&
                                       fp >= sp &&
                                       fp + 16UL <= stackHigh &&
                                       (fp & 7UL) == 0UL)
                                {
                                    ulong nextFp = *(ulong*)fp;
                                    ulong retAddr = *(ulong*)(fp + 8UL);
                                    if (retAddr == 0UL) break;
                                    if (!(depth == 2 && isArm64 && retAddr == lr))
                                    {
                                        localIps[depth++] = retAddr;
                                    }
                                    if (nextFp <= fp) break;
                                    fp = nextFp;
                                }
                            }
                        }
                    }
                    finally
                    {
                        ResumeThread(_workerThreadHandle);
                    }
                }

                if (depth > 0)
                {
                    int ipStart = _ipPoolCount;
                    for (int i = 0; i < depth; i++)
                    {
                        _ipPool[_ipPoolCount++] = localIps[i];
                    }
                    _samples[_sampleCount++] = new SampleRecord
                    {
                        TimestampUs = tsUs,
                        CpuDelta100ns = cpuDelta,
                        Phase = phase,
                        TickCount = tickCount,
                        Depth = depth,
                        IpStartIndex = ipStart,
                    };
                }
            }
        }
        finally
        {
            timeEndPeriod(1);
            Marshal.FreeHGlobal(rawCtx);
        }
    }

    private void EnsureCapacity()
    {
        if (_sampleCount >= _samples.Length)
        {
            Array.Resize(ref _samples, _samples.Length * 2);
        }
        if (_ipPoolCount + MaxDepth >= _ipPool.Length)
        {
            Array.Resize(ref _ipPool, _ipPool.Length * 2);
        }
    }

    private ulong ReadWorkerCpu100ns()
    {
        long ct, et, kt, ut;
        if (GetThreadTimes(_workerThreadHandle, out ct, out et, out kt, out ut))
        {
            return (ulong)(kt + ut);
        }
        return 0;
    }

    private unsafe void WriteOutputFiles(int exitCode)
    {
        Directory.CreateDirectory(_outDir);

        byte* profHdr = (byte*)_platformAlloc.ToPointer() + ProfileHeaderOffset;
        ulong rtBase = *(ulong*)(profHdr + 16);
        ulong rtSize = *(ulong*)(profHdr + 24);
        ulong tickCount = *(ulong*)(profHdr + 32);
        ulong firstEntryUs = *(ulong*)(profHdr + 40);
        ulong totalEntryUs = *(ulong*)(profHdr + 48);
        ulong maxTickUs = *(ulong*)(profHdr + 56);
        ulong slowTicks5ms = *(ulong*)(profHdr + 64);

        ulong jitBase = 0;
        ulong jitLen = 0;
        ulong fePtr = 0;
        ulong feCount = 0;
        uint feStride = 0;
        uint feIdxOff = 0;
        uint fePtrOff = 0;
        if (rtBase != 0)
        {
            byte* rtHdr = (byte*)rtBase - RuntimeHeaderOffset;
            jitBase = *(ulong*)(rtHdr + 16);
            jitLen = *(ulong*)(rtHdr + 24);
            fePtr = *(ulong*)(rtHdr + 32);
            feCount = *(ulong*)(rtHdr + 40);
            feStride = *(uint*)(rtHdr + 48);
            feIdxOff = *(uint*)(rtHdr + 52);
            fePtrOff = *(uint*)(rtHdr + 56);
        }

        long endQpc;
        QueryPerformanceCounter(out endQpc);
        ulong hostDecompressUs = _attachQpc > _hostStartQpc
            ? (ulong)((_attachQpc - _hostStartQpc) * 1000000L / _qpcFreq)
            : 0UL;
        ulong totalWallUs = (ulong)((endQpc - _hostStartQpc) * 1000000L / _qpcFreq);

        // Write binary samples:
        // Header: magic "MHPR" (4), version=1 (4), sample_count (4), reserved (4)
        // Per sample: timestamp_us (8), cpu_delta_100ns (4), phase (4), tick_count (8), depth (4), ips[depth] (8*depth)
        string samplesPath = Path.Combine(_outDir, "profile.samples.bin");
        using (var bw = new BinaryWriter(File.Create(samplesPath)))
        {
            bw.Write(Encoding.ASCII.GetBytes("MHPR"));
            bw.Write((uint)1);
            bw.Write((uint)_sampleCount);
            bw.Write((uint)0);
            for (int i = 0; i < _sampleCount; i++)
            {
                SampleRecord r = _samples[i];
                bw.Write(r.TimestampUs);
                bw.Write(r.CpuDelta100ns);
                bw.Write(r.Phase);
                bw.Write(r.TickCount);
                bw.Write((uint)r.Depth);
                for (int d = 0; d < r.Depth; d++)
                {
                    bw.Write(_ipPool[r.IpStartIndex + d]);
                }
            }
        }

        // Write profile.map.json
        string mapPath = Path.Combine(_outDir, "profile.map.json");
        var sb = new StringBuilder(65536);
        sb.Append("{\n");
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"arch\": \"{0}\",\n", EscapeJson(_arch));
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"exit_code\": {0},\n", exitCode);
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"sample_count\": {0},\n", _sampleCount);
        sb.Append("  \"timings\": {\n");
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"host_decompress_us\": {0},\n", hostDecompressUs);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"first_entry_us\": {0},\n", firstEntryUs);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"total_entry_us\": {0},\n", totalEntryUs);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"max_tick_us\": {0},\n", maxTickUs);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"slow_ticks_5ms\": {0},\n", slowTicks5ms);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"tick_count\": {0},\n", tickCount);
        sb.AppendFormat(CultureInfo.InvariantCulture, "    \"total_wall_us\": {0}\n", totalWallUs);
        sb.Append("  },\n");
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"pal\": {{ \"base\": {0}, \"size\": {1} }},\n",
            (ulong)_platformCode.ToInt64(), _platformLen);
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"runtime\": {{ \"base\": {0}, \"size\": {1} }},\n",
            rtBase, rtSize);
        sb.AppendFormat(CultureInfo.InvariantCulture, "  \"jit_code\": {{ \"base\": {0}, \"size\": {1} }},\n",
            jitBase, jitLen);

        sb.Append("  \"jit_funcs\": [\n");
        bool firstFunc = true;
        if (fePtr != 0 && feCount > 0 && feStride >= 16 && feCount < 500000)
        {
            byte* baseFe = (byte*)fePtr;
            for (ulong i = 0; i < feCount; i++)
            {
                byte* entry = baseFe + (i * feStride);
                uint funcIdx = *(uint*)(entry + feIdxOff);
                ulong funcAddr = *(ulong*)(entry + fePtrOff);
                if (funcAddr >= jitBase && funcAddr < jitBase + jitLen)
                {
                    if (!firstFunc) sb.Append(",\n");
                    firstFunc = false;
                    sb.AppendFormat(CultureInfo.InvariantCulture, "    {{ \"idx\": {0}, \"addr\": {1} }}", funcIdx, funcAddr);
                }
            }
        }
        sb.Append("\n  ],\n");

        sb.Append("  \"modules\": [\n");
        bool firstMod = true;
        try
        {
            ProcessModuleCollection mods = Process.GetCurrentProcess().Modules;
            for (int i = 0; i < mods.Count; i++)
            {
                ProcessModule m = mods[i];
                if (!firstMod) sb.Append(",\n");
                firstMod = false;
                sb.AppendFormat(CultureInfo.InvariantCulture,
                    "    {{ \"name\": \"{0}\", \"path\": \"{1}\", \"base\": {2}, \"size\": {3} }}",
                    EscapeJson(m.ModuleName),
                    EscapeJson(m.FileName),
                    (ulong)m.BaseAddress.ToInt64(),
                    m.ModuleMemorySize);
            }
        }
        catch
        {
        }
        sb.Append("\n  ]\n}\n");

        File.WriteAllText(mapPath, sb.ToString(), new UTF8Encoding(false));
        Console.Error.WriteLine(string.Format(
            CultureInfo.InvariantCulture,
            "[mohabbat-profile] wrote {0} samples to {1}",
            _sampleCount,
            _outDir));
    }

    private static string EscapeJson(string s)
    {
        if (string.IsNullOrEmpty(s)) return "";
        return s.Replace("\\", "\\\\").Replace("\"", "\\\"");
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentThread();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DuplicateHandle(
        IntPtr hSourceProcessHandle,
        IntPtr hSourceHandle,
        IntPtr hTargetProcessHandle,
        out IntPtr lpTargetHandle,
        uint dwDesiredAccess,
        bool bInheritHandle,
        uint dwOptions);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SuspendThread(IntPtr hThread);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(IntPtr hThread);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetThreadContext(IntPtr hThread, IntPtr lpContext);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetThreadTimes(
        IntPtr hThread,
        out long creationTime,
        out long exitTime,
        out long kernelTime,
        out long userTime);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern UIntPtr VirtualQuery(
        IntPtr lpAddress,
        out MemoryBasicInformation lpBuffer,
        UIntPtr dwLength);

    [DllImport("kernel32.dll")]
    private static extern bool QueryPerformanceCounter(out long lpPerformanceCount);

    [DllImport("kernel32.dll")]
    private static extern bool QueryPerformanceFrequency(out long lpFrequency);

    [DllImport("winmm.dll")]
    private static extern uint timeBeginPeriod(uint uPeriod);

    [DllImport("winmm.dll")]
    private static extern uint timeEndPeriod(uint uPeriod);
}
