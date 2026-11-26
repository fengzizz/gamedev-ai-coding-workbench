using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

internal static class CodexDesktopWslBridge
{
    private const string PackageFamily = "OpenAI.Codex_2p2nqsd0c76g0";
    private const string Command = "codex-desktop-wsl-bridge";
    private const int InsufficientBuffer = 122;
    private const uint ShareAll = 7;
    private const uint OpenExisting = 3;
    private static readonly IntPtr InvalidHandle = new IntPtr(-1);

    internal static int Main(string[] args)
    {
        try
        {
            string target = ResolveOfficialCli();
            string tail = CommandLineTail(Native.GetCommandLine());
            var environment = ChildEnvironment(System.Reflection.Assembly.GetExecutingAssembly().Location);
            try { return RunChild(target, tail, environment); }
            catch (Win32Exception error)
            {
                if (error.NativeErrorCode != 2 && error.NativeErrorCode != 3)
                    throw;
                string updated = ResolveOfficialCli();
                if (String.Equals(target, updated, StringComparison.OrdinalIgnoreCase))
                    throw;
                return RunChild(updated, tail, environment);
            }
        }
        catch (BridgeException error)
        {
            Console.Error.WriteLine("bridge_error=" + error.Message);
            return 1;
        }
        catch (Win32Exception error)
        {
            Console.Error.WriteLine("bridge_error=spawn_failed win32=" + error.NativeErrorCode);
            return 1;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("bridge_error=bridge_failure type=" + error.GetType().Name);
            return 1;
        }
    }

    internal static string CommandLineTail(string commandLine)
    {
        int first = 0;
        while (first < commandLine.Length && Char.IsWhiteSpace(commandLine[first]))
            first++;
        if (first == commandLine.Length)
            throw new BridgeException("invalid_command_line");

        int end = first;
        if (commandLine[first] == '"')
        {
            end = commandLine.IndexOf('"', first + 1);
            if (end == -1)
                throw new BridgeException("invalid_command_line");
            end++;
        }
        else
        {
            while (end < commandLine.Length && !Char.IsWhiteSpace(commandLine[end]))
                end++;
        }
        return commandLine.Substring(end);
    }

    private static bool IsDesktopPackage(string fullName)
    {
        return fullName != null && System.Text.RegularExpressions.Regex.IsMatch(
            fullName, @"\AOpenAI\.Codex_\d+\.\d+\.\d+\.\d+_x64__2p2nqsd0c76g0\z",
            System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    }

    private static string ResolveOfficialCli()
    {
        var packages = RegisteredPackages();
        uint length = 0;
        string fullName = null;
        if (Native.GetCurrentPackageFullName(ref length, null) == InsufficientBuffer)
        {
            var current = new StringBuilder((int)length);
            if (Native.GetCurrentPackageFullName(ref length, current) == 0 &&
                packages.Contains(current.ToString()))
                fullName = current.ToString();
        }
        packages.RemoveAll(p => !IsDesktopPackage(p));
        if (!IsDesktopPackage(fullName))
        {
            if (packages.Count != 1)
                throw new BridgeException(packages.Count == 0 ? "package_missing" : "package_ambiguous");
            fullName = packages[0];
        }

        length = 0;
        int code = Native.GetPackagePathByFullName(fullName, ref length, null);
        if (code != InsufficientBuffer)
            throw new BridgeException("package_path_failed package=" + fullName + " win32=" + code);
        var root = new StringBuilder((int)length);
        code = Native.GetPackagePathByFullName(fullName, ref length, root);
        if (code != 0)
            throw new BridgeException("package_path_failed package=" + fullName + " win32=" + code);
        string target = Path.Combine(root.ToString(), @"app\resources\codex.exe");
        try
        {
            string rootPath = FinalPath(root.ToString(), true).TrimEnd('\\') + "\\";
            string targetPath = FinalPath(target, false);
            if (!targetPath.StartsWith(rootPath, StringComparison.OrdinalIgnoreCase))
                throw new BridgeException("official_cli_invalid package=" + fullName);
            return target;
        }
        catch (Win32Exception error)
        {
            throw new BridgeException("official_cli_invalid package=" + fullName + " win32=" + error.NativeErrorCode);
        }
    }

    private static List<string> RegisteredPackages()
    {
        uint count = 0, chars = 0;
        int code = Native.GetPackagesByPackageFamily(PackageFamily, ref count, IntPtr.Zero, ref chars, IntPtr.Zero);
        var packages = new List<string>();
        if (code == 0 && count == 0)
            return packages;
        if (code != InsufficientBuffer)
            throw new BridgeException("package_query_failed win32=" + code);
        IntPtr names = Marshal.AllocHGlobal(checked((int)count * IntPtr.Size));
        IntPtr buffer = Marshal.AllocHGlobal(checked((int)chars * 2));
        try
        {
            code = Native.GetPackagesByPackageFamily(PackageFamily, ref count, names, ref chars, buffer);
            if (code != 0)
                throw new BridgeException("package_query_failed win32=" + code);
            for (int i = 0; i < count; i++)
                packages.Add(Marshal.PtrToStringUni(Marshal.ReadIntPtr(names, i * IntPtr.Size)));
        }
        finally { Marshal.FreeHGlobal(buffer); Marshal.FreeHGlobal(names); }
        return packages;
    }

    private static string FinalPath(string path, bool directory)
    {
        IntPtr handle = Native.CreateFile(path, 0, ShareAll, IntPtr.Zero, OpenExisting,
            directory ? 0x02000000u : 0, IntPtr.Zero);
        if (handle == InvalidHandle)
            throw new Win32Exception();
        try
        {
            uint length = Native.GetFinalPathNameByHandle(handle, null, 0, 0);
            if (length == 0)
                throw new Win32Exception();
            var result = new StringBuilder(checked((int)length + 1));
            length = Native.GetFinalPathNameByHandle(handle, result, (uint)result.Capacity, 0);
            if (length == 0 || length >= result.Capacity)
                throw new Win32Exception();
            return result.ToString();
        }
        finally { Native.CloseHandle(handle); }
    }

    internal static string ChildEnvironment(string ownExecutable)
    {
        IntPtr block = Native.GetEnvironmentStrings();
        if (block == IntPtr.Zero)
            throw new BridgeException("environment_read_failed");
        var result = new StringBuilder();
        try
        {
            for (IntPtr cursor = block; Marshal.ReadInt16(cursor) != 0;)
            {
                string entry = Marshal.PtrToStringUni(cursor);
                cursor = IntPtr.Add(cursor, (entry.Length + 1) * 2);
                int equals = entry.IndexOf('=', 1);
                if (equals > 0 && entry.Substring(0, equals).Equals("CODEX_CLI_PATH", StringComparison.OrdinalIgnoreCase))
                {
                    string value = entry.Substring(equals + 1).Trim();
                    if (value.Equals(Command, StringComparison.OrdinalIgnoreCase) ||
                        value.Equals(ownExecutable, StringComparison.OrdinalIgnoreCase))
                        continue;
                }
                result.Append(entry).Append('\0');
            }
        }
        finally { Native.FreeEnvironmentStrings(block); }
        if (result.Length == 0)
            result.Append('\0');
        return result.Append('\0').ToString();
    }

    private static IntPtr InheritStdHandle(int number)
    {
        IntPtr source = Native.GetStdHandle(number);
        bool substitute = source == IntPtr.Zero || source == InvalidHandle;
        if (substitute)
        {
            source = Native.CreateFile("NUL", number == -10 ? 0x80000000u : 0x40000000u,
                ShareAll, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero);
            if (source == InvalidHandle)
                throw new Win32Exception();
        }
        try
        {
            IntPtr duplicate;
            IntPtr self = Native.GetCurrentProcess();
            if (!Native.DuplicateHandle(self, source, self, out duplicate, 0, true, 2))
                throw new Win32Exception();
            return duplicate;
        }
        finally { if (substitute) Native.CloseHandle(source); }
    }

    internal static int RunChild(string application, string tail, string environment)
    {
        var handles = new IntPtr[3];
        var startup = new Native.StartupInfoEx();
        IntPtr attributes = IntPtr.Zero, list = IntPtr.Zero, block = IntPtr.Zero;
        IntPtr job = IntPtr.Zero;
        bool attributesInitialized = false;
        var child = new Native.ProcessInfo();
        try
        {
            job = Native.CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero)
                throw new BridgeException("process_cleanup_failed win32=" + Marshal.GetLastWin32Error());
            var limits = new Native.ExtendedJobLimits();
            limits.Basic.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!Native.SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf(limits)))
                throw new BridgeException("process_cleanup_failed win32=" + Marshal.GetLastWin32Error());

            for (int i = 0; i < handles.Length; i++)
                handles[i] = InheritStdHandle(-10 - i);
            list = Marshal.AllocHGlobal(handles.Length * IntPtr.Size);
            Marshal.Copy(handles, 0, list, handles.Length);
            IntPtr size = IntPtr.Zero;
            Native.InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            attributes = Marshal.AllocHGlobal(size);
            if (!Native.InitializeProcThreadAttributeList(attributes, 1, 0, ref size))
                throw new Win32Exception();
            attributesInitialized = true;
            if (!Native.UpdateProcThreadAttribute(attributes, 0, new IntPtr(0x20002),
                list, new IntPtr(handles.Length * IntPtr.Size), IntPtr.Zero, IntPtr.Zero))
                throw new Win32Exception();

            startup.Info.Size = Marshal.SizeOf(startup);
            startup.Info.Flags = 0x100; // STARTF_USESTDHANDLES
            startup.Info.StdIn = handles[0];
            startup.Info.StdOut = handles[1];
            startup.Info.StdErr = handles[2];
            startup.Attributes = attributes;
            block = Marshal.StringToHGlobalUni(environment);
            const uint flags = 0x00080000 | 0x00000400 | 0x00000004; // EX, Unicode, suspended
            if (!Native.CreateProcess(application, new StringBuilder("\"" + application + "\"" + tail),
                IntPtr.Zero, IntPtr.Zero, true, flags, block, null, ref startup, out child))
                throw new Win32Exception();

            for (int i = 0; i < handles.Length; i++)
            {
                Native.CloseHandle(handles[i]);
                handles[i] = IntPtr.Zero;
            }
            if (!Native.AssignProcessToJobObject(job, child.Process) || Native.ResumeThread(child.Thread) == UInt32.MaxValue)
            {
                int code = Marshal.GetLastWin32Error();
                Native.TerminateProcess(child.Process, 1);
                Native.WaitForSingleObject(child.Process, 5000);
                throw new BridgeException("process_cleanup_failed win32=" + code);
            }
            uint exitCode;
            if (Native.WaitForSingleObject(child.Process, UInt32.MaxValue) != 0 ||
                !Native.GetExitCodeProcess(child.Process, out exitCode))
                throw new BridgeException("process_wait_failed win32=" + Marshal.GetLastWin32Error());
            return unchecked((int)exitCode);
        }
        finally
        {
            foreach (IntPtr handle in handles)
                if (handle != IntPtr.Zero) Native.CloseHandle(handle);
            if (job != IntPtr.Zero) Native.CloseHandle(job);
            if (child.Thread != IntPtr.Zero) Native.CloseHandle(child.Thread);
            if (child.Process != IntPtr.Zero) Native.CloseHandle(child.Process);
            if (attributesInitialized) Native.DeleteProcThreadAttributeList(attributes);
            if (attributes != IntPtr.Zero) Marshal.FreeHGlobal(attributes);
            if (list != IntPtr.Zero) Marshal.FreeHGlobal(list);
            if (block != IntPtr.Zero) Marshal.FreeHGlobal(block);
        }
    }

    private sealed class BridgeException : Exception
    {
        internal BridgeException(string message) : base(message) { }
    }

    private static class Native
    {
        private const string Kernel = "kernel32.dll";

        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfo
        {
            internal int Size;
            internal IntPtr Reserved, Desktop, Title;
            internal uint X, Y, XSize, YSize, XCount, YCount, Fill, Flags;
            internal ushort ShowWindow, ReservedSize;
            internal IntPtr ReservedData, StdIn, StdOut, StdErr;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfoEx { internal StartupInfo Info; internal IntPtr Attributes; }

        [StructLayout(LayoutKind.Sequential)]
        internal struct ProcessInfo { internal IntPtr Process, Thread; internal uint ProcessId, ThreadId; }

        [StructLayout(LayoutKind.Sequential)]
        internal struct BasicJobLimits
        {
            internal long ProcessTime, JobTime;
            internal uint LimitFlags;
            internal UIntPtr MinWorkingSet, MaxWorkingSet;
            internal uint ActiveProcesses;
            internal UIntPtr Affinity;
            internal uint Priority, Scheduling;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct ExtendedJobLimits
        {
            internal BasicJobLimits Basic;
            internal ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
            internal UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob;
        }

        [DllImport(Kernel, EntryPoint="GetCommandLineW")] private static extern IntPtr ReadCommandLine();
        internal static string GetCommandLine() { return Marshal.PtrToStringUni(ReadCommandLine()); }
        [DllImport(Kernel, CharSet=CharSet.Unicode, ExactSpelling=true)]
        internal static extern int GetCurrentPackageFullName(ref uint length, StringBuilder name);
        [DllImport(Kernel, CharSet=CharSet.Unicode, ExactSpelling=true)]
        internal static extern int GetPackagesByPackageFamily(string family, ref uint count, IntPtr names, ref uint chars, IntPtr buffer);
        [DllImport(Kernel, CharSet=CharSet.Unicode, ExactSpelling=true)]
        internal static extern int GetPackagePathByFullName(string name, ref uint length, StringBuilder path);
        [DllImport(Kernel, CharSet=CharSet.Unicode, SetLastError=true)]
        internal static extern IntPtr CreateFile(string path, uint access, uint sharing, IntPtr security, uint mode, uint flags, IntPtr template);
        [DllImport(Kernel, CharSet=CharSet.Unicode, SetLastError=true)]
        internal static extern uint GetFinalPathNameByHandle(IntPtr file, StringBuilder path, uint length, uint flags);
        [DllImport(Kernel, EntryPoint="GetEnvironmentStringsW")]
        internal static extern IntPtr GetEnvironmentStrings();
        [DllImport(Kernel, EntryPoint="FreeEnvironmentStringsW")]
        internal static extern bool FreeEnvironmentStrings(IntPtr block);
        [DllImport(Kernel)] internal static extern IntPtr GetStdHandle(int number);
        [DllImport(Kernel)] internal static extern IntPtr GetCurrentProcess();
        [DllImport(Kernel, SetLastError=true)]
        internal static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr source, IntPtr targetProcess, out IntPtr target,
            uint access, bool inherit, uint options);
        [DllImport(Kernel, SetLastError=true)]
        internal static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, uint flags, ref IntPtr size);
        [DllImport(Kernel, SetLastError=true)]
        internal static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value,
            IntPtr size, IntPtr oldValue, IntPtr oldSize);
        [DllImport(Kernel)] internal static extern void DeleteProcThreadAttributeList(IntPtr list);
        [DllImport(Kernel, CharSet=CharSet.Unicode, SetLastError=true)]
        internal static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport(Kernel, SetLastError=true)]
        internal static extern bool SetInformationJobObject(IntPtr job, int kind, ref ExtendedJobLimits info, uint length);
        [DllImport(Kernel, CharSet=CharSet.Unicode, SetLastError=true)]
        internal static extern bool CreateProcess(string application, StringBuilder commandLine, IntPtr processSecurity,
            IntPtr threadSecurity, bool inherit, uint flags, IntPtr environment, string cwd, ref StartupInfoEx info, out ProcessInfo process);
        [DllImport(Kernel, SetLastError=true)]
        internal static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport(Kernel, SetLastError=true)] internal static extern uint ResumeThread(IntPtr thread);
        [DllImport(Kernel, SetLastError=true)] internal static extern bool TerminateProcess(IntPtr process, uint code);
        [DllImport(Kernel, SetLastError=true)] internal static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);
        [DllImport(Kernel, SetLastError=true)] internal static extern bool GetExitCodeProcess(IntPtr process, out uint code);
        [DllImport(Kernel)] internal static extern bool CloseHandle(IntPtr handle);
    }
}
