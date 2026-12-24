using System;
using System.Runtime.InteropServices;
using System.Text;

namespace Dolmetscher.Services;

public static class CredentialStore
{
    public const string ElevenLabsTarget = "Dolmetscher:ElevenLabs";
    public const string DeepgramTarget = "Dolmetscher:Deepgram";
    public const string GroqTarget = "Dolmetscher:Groq";
    public const string GoogleTranslateTarget = "Dolmetscher:GoogleTranslate";
    public const string DeepLTarget = "Dolmetscher:DeepL";
    public const string OpenAiTarget = "Dolmetscher:OpenAI";

    private const uint CRED_TYPE_GENERIC = 1;
    private const uint CRED_PERSIST_LOCAL_MACHINE = 2;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL
    {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public string? Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredRead(string target, uint type, uint reservedFlag, out IntPtr credentialPtr);

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWrite([In] ref CREDENTIAL userCredential, [In] uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDelete(string target, uint type, uint flags);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern void CredFree(IntPtr cred);

    public static string? Read(string target)
    {
        if (!CredRead(target, CRED_TYPE_GENERIC, 0, out var credPtr))
            return null;

        try
        {
            var cred = Marshal.PtrToStructure<CREDENTIAL>(credPtr);
            if (cred.CredentialBlob == IntPtr.Zero || cred.CredentialBlobSize == 0)
                return null;

            var bytes = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, bytes, 0, bytes.Length);
            return Encoding.UTF8.GetString(bytes).Trim();
        }
        finally
        {
            CredFree(credPtr);
        }
    }

    public static bool Has(string target) => !string.IsNullOrWhiteSpace(Read(target));

    public static void Write(string target, string secret)
    {
        var trimmed = secret.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            Delete(target);
            return;
        }

        var bytes = Encoding.UTF8.GetBytes(trimmed);
        var blobPtr = Marshal.AllocCoTaskMem(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, blobPtr, bytes.Length);
            var cred = new CREDENTIAL
            {
                Type = CRED_TYPE_GENERIC,
                TargetName = target,
                CredentialBlobSize = (uint)bytes.Length,
                CredentialBlob = blobPtr,
                Persist = CRED_PERSIST_LOCAL_MACHINE,
                UserName = "Dolmetscher",
                Comment = "Dolmetscher API credential"
            };

            if (!CredWrite(ref cred, 0))
            {
                int err = Marshal.GetLastWin32Error();
                throw new InvalidOperationException($"Failed to write credential '{target}' (Win32 error {err}).");
            }
        }
        finally
        {
            Array.Clear(bytes, 0, bytes.Length);
            Marshal.ZeroFreeCoTaskMemUnicode(blobPtr);
        }
    }

    public static void Delete(string target)
    {
        CredDelete(target, CRED_TYPE_GENERIC, 0);
    }
}
