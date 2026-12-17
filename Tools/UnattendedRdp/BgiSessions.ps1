# 使用 WTS API 确认真正的活动交互会话、账号及连接协议。
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class BgiRdpSessions
{
    [StructLayout(LayoutKind.Sequential)]
    private struct WtsSessionInfo { public int Id; public IntPtr StationName; public int State; }
    public sealed class Session
    {
        public int Id { get; set; }
        public string User { get; set; }
        public string Domain { get; set; }
        public string Station { get; set; }
        public int State { get; set; }
        public int Protocol { get; set; }
        public string Account { get { return Domain + "\\" + User; } }
    }
    [DllImport("wtsapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool WTSEnumerateSessionsW(IntPtr server,int reserved,int version,out IntPtr buffer,out int count);
    [DllImport("wtsapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool WTSQuerySessionInformationW(IntPtr server,int sessionId,int info,out IntPtr buffer,out int bytes);
    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr buffer);
    [DllImport("kernel32.dll")]
    public static extern int WTSGetActiveConsoleSessionId();
    private static string ReadString(int id,int info)
    {
        IntPtr buffer; int bytes;
        if (!WTSQuerySessionInformationW(IntPtr.Zero,id,info,out buffer,out bytes)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try { return Marshal.PtrToStringUni(buffer) ?? ""; }
        finally { WTSFreeMemory(buffer); }
    }
    private static int ReadProtocol(int id)
    {
        IntPtr buffer; int bytes;
        if (!WTSQuerySessionInformationW(IntPtr.Zero,id,16,out buffer,out bytes)) return -1;
        try { return bytes >= 2 ? Marshal.ReadInt16(buffer) : -1; }
        finally { WTSFreeMemory(buffer); }
    }
    public static List<Session> GetSessions()
    {
        IntPtr buffer; int count;
        if (!WTSEnumerateSessionsW(IntPtr.Zero,0,1,out buffer,out count)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try {
            var sessions = new List<Session>();
            int size = Marshal.SizeOf(typeof(WtsSessionInfo));
            for (int i=0;i<count;i++){
                var entry=(WtsSessionInfo)Marshal.PtrToStructure(IntPtr.Add(buffer,i*size),typeof(WtsSessionInfo));
                if (entry.Id <= 0 || entry.State >= 6) continue;
                string user=ReadString(entry.Id,5);
                if (String.IsNullOrEmpty(user)) continue;
                sessions.Add(new Session { Id=entry.Id,User=user,Domain=ReadString(entry.Id,7),Station=Marshal.PtrToStringUni(entry.StationName),State=entry.State,Protocol=ReadProtocol(entry.Id) });
            }
            return sessions;
        }
        finally { WTSFreeMemory(buffer); }
    }
}
"@
