using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;

namespace Dolmetscher.Services;

public readonly record struct DiscordProcessInfo(uint RootPid, string ProcessName, int ChildCount);

public static class DiscordProcessFinder
{
    private static readonly HashSet<string> DiscordNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "Discord.exe",
        "DiscordPTB.exe",
        "DiscordCanary.exe",
        "DiscordDevelopment.exe"
    };

    private const uint TH32CS_SNAPPROCESS = 0x00000002;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct PROCESSENTRY32W
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

    [DllImport("kernel32.dll", EntryPoint = "Process32FirstW", SetLastError = true)]
    private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    [DllImport("kernel32.dll", EntryPoint = "Process32NextW", SetLastError = true)]
    private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static DiscordProcessInfo? FindDiscordRoot()
    {
        var snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap == IntPtr.Zero || snap == new IntPtr(-1))
            return null;

        try
        {
            var matches = new List<(uint Pid, uint ParentPid, string Name)>();
            var entry = new PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<PROCESSENTRY32W>() };

            if (Process32First(snap, ref entry))
            {
                do
                {
                    if (DiscordNames.Contains(entry.szExeFile))
                    {
                        matches.Add((entry.th32ProcessID, entry.th32ParentProcessID, entry.szExeFile));
                    }
                } while (Process32Next(snap, ref entry));
            }

            if (matches.Count == 0)
                return null;

            var pidSet = new HashSet<uint>(matches.Select(m => m.Pid));
            var roots = matches.Where(m => !pidSet.Contains(m.ParentPid)).ToList();
            if (roots.Count == 0)
                roots = matches;

            return roots
                .Select(r => new DiscordProcessInfo(
                    r.Pid,
                    r.Name,
                    CountDescendants(r.Pid, matches)))
                .OrderByDescending(x => x.ChildCount)
                .ThenBy(x => x.RootPid)
                .First();
        }
        finally
        {
            CloseHandle(snap);
        }
    }

    private static int CountDescendants(uint rootPid, List<(uint Pid, uint ParentPid, string Name)> all)
    {
        var visited = new HashSet<uint> { rootPid };
        var queue = new Queue<uint>();
        queue.Enqueue(rootPid);
        while (queue.Count > 0)
        {
            var cur = queue.Dequeue();
            foreach (var p in all)
            {
                if (p.ParentPid == cur && visited.Add(p.Pid))
                    queue.Enqueue(p.Pid);
            }
        }
        return visited.Count - 1;
    }
}
