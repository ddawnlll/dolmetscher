using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Dolmetscher.Services;

public readonly record struct CaptureDeviceInfo(string Id, string Name, bool IsDefault);

public sealed class WasapiMicrophoneCapture : IDisposable
{
    private const int eCapture = 1;
    private const int eConsole = 0;
    private const int DEVICE_STATE_ACTIVE = 1;
    private const int CLSCTX_ALL = 23;
    private const int AUDCLNT_SHAREMODE_SHARED = 0;
    private const uint AUDCLNT_STREAMFLAGS_EVENTCALLBACK = 0x00040000;
    private const uint AUDCLNT_BUFFERFLAGS_SILENT = 0x2;

    private const int TargetSampleRate = 16000;
    private const int TargetChunkBytes = 3200; // 100 ms of 16kHz 16-bit mono PCM

    private static readonly Guid CLSID_MMDeviceEnumerator = new("BCDE0395-E52F-467C-8E3D-C4579291692E");
    private static readonly Guid IID_IAudioClient = new("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
    private static readonly Guid IID_IAudioCaptureClient = new("C8ADBD64-E71E-48a0-A4DE-185C395CD317");
    private static readonly Guid KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = new("00000003-0000-0010-8000-00aa00389b71");

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct WAVEFORMATEX
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct WAVEFORMATEXTENSIBLE
    {
        public WAVEFORMATEX Format;
        public ushort wValidBitsPerSample;
        public uint dwChannelMask;
        public Guid SubFormat;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROPERTYKEY { public Guid fmtid; public uint pid; }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct PROPVARIANT { [FieldOffset(0)] public ushort vt; [FieldOffset(8)] public IntPtr ptr; }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IMMDeviceCollection ppDevices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceCollection
    {
        [PreserveSig] int GetCount(out uint pcDevices);
        [PreserveSig] int Item(uint nDevice, out IMMDevice ppDevice);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        [PreserveSig] int OpenPropertyStore(int stgmAccess, out IPropertyStore ppProperties);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
    }

    [ComImport, Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore
    {
        [PreserveSig] int GetCount(out uint cProps);
        [PreserveSig] int GetAt(uint iProp, out PROPERTYKEY pkey);
        [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2")]
    private interface IAudioClient
    {
        [PreserveSig] int Initialize(int shareMode, uint streamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, ref Guid audioSessionGuid);
        [PreserveSig] int GetBufferSize(out uint pNumBufferFrames);
        [PreserveSig] int GetStreamLatency(out long phnsLatency);
        [PreserveSig] int GetCurrentPadding(out uint pNumPaddingFrames);
        [PreserveSig] int IsFormatSupported(int shareMode, IntPtr pFormat, out IntPtr ppClosestMatch);
        [PreserveSig] int GetMixFormat(out IntPtr ppDeviceFormat);
        [PreserveSig] int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);
        [PreserveSig] int Start();
        [PreserveSig] int Stop();
        [PreserveSig] int Reset();
        [PreserveSig] int SetEventHandle(IntPtr eventHandle);
        [PreserveSig] int GetService(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("C8ADBD64-E71E-48a0-A4DE-185C395CD317")]
    private interface IAudioCaptureClient
    {
        [PreserveSig] int GetBuffer(out IntPtr ppData, out uint pNumFramesToRead, out uint pdwFlags, out ulong pu64DevicePosition, out ulong pu64QPCPosition);
        [PreserveSig] int ReleaseBuffer(uint numFramesRead);
        [PreserveSig] int GetNextPacketSize(out uint pNumFramesInNextPacket);
    }

    private Thread? _captureThread;
    private CancellationTokenSource? _cts;
    private volatile bool _disposed;

    public bool IsCapturing { get; private set; }
    public string DeviceName { get; private set; } = string.Empty;
    public string FormatDescription { get; private set; } = string.Empty;

    public event Action<string>? CaptureError;

    public static List<CaptureDeviceInfo> ListCaptureDevices()
    {
        var result = new List<CaptureDeviceInfo>();
        try
        {
            var enumerator = (IMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_MMDeviceEnumerator)!)!;
            string defaultId = string.Empty;
            if (enumerator.GetDefaultAudioEndpoint(eCapture, eConsole, out var defDev) >= 0 && defDev != null)
            {
                defDev.GetId(out defaultId);
                Marshal.ReleaseComObject(defDev);
            }

            if (enumerator.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, out var col) >= 0 && col != null)
            {
                col.GetCount(out uint count);
                for (uint i = 0; i < count; i++)
                {
                    if (col.Item(i, out var dev) >= 0 && dev != null)
                    {
                        dev.GetId(out string id);
                        string name = ReadFriendlyName(dev);
                        result.Add(new CaptureDeviceInfo(id, name, string.Equals(id, defaultId, StringComparison.OrdinalIgnoreCase)));
                        Marshal.ReleaseComObject(dev);
                    }
                }
                Marshal.ReleaseComObject(col);
            }
            Marshal.ReleaseComObject(enumerator);
        }
        catch { }
        return result;
    }

    private static string ReadFriendlyName(IMMDevice dev)
    {
        try
        {
            if (dev.OpenPropertyStore(0, out var ps) >= 0 && ps != null)
            {
                try
                {
                    var pk = new PROPERTYKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
                    if (ps.GetValue(ref pk, out var pv) >= 0 && pv.vt == 31 && pv.ptr != IntPtr.Zero)
                    {
                        string name = Marshal.PtrToStringUni(pv.ptr) ?? "Microphone";
                        Marshal.FreeCoTaskMem(pv.ptr);
                        return name;
                    }
                }
                finally { Marshal.ReleaseComObject(ps); }
            }
        }
        catch { }
        return "Microphone";
    }

    public Task StartAsync(string? preferredDeviceId, ChannelWriter<AudioChunk> outputWriter, CancellationToken externalCt)
    {
        if (_disposed) throw new ObjectDisposedException(nameof(WasapiMicrophoneCapture));
        Stop();

        return Task.Run(() =>
        {
            var enumerator = (IMMDeviceEnumerator)Activator.CreateInstance(Type.GetTypeFromCLSID(CLSID_MMDeviceEnumerator)!)!;
            IMMDevice? device = null;
            try
            {
                if (!string.IsNullOrWhiteSpace(preferredDeviceId))
                {
                    if (enumerator.GetDevice(preferredDeviceId, out var specific) >= 0)
                        device = specific;
                }
                if (device == null)
                {
                    int hrDef = enumerator.GetDefaultAudioEndpoint(eCapture, eConsole, out var defDev);
                    if (hrDef < 0) Marshal.ThrowExceptionForHR(hrDef);
                    device = defDev;
                }

                DeviceName = ReadFriendlyName(device);
                Guid iidClient = IID_IAudioClient;
                int hr = device.Activate(ref iidClient, CLSCTX_ALL, IntPtr.Zero, out var clientObj);
                if (hr < 0) Marshal.ThrowExceptionForHR(hr);
                var client = (IAudioClient)clientObj;

                hr = client.GetMixFormat(out IntPtr pMixFmt);
                if (hr < 0)
                {
                    Marshal.ReleaseComObject(client);
                    Marshal.ThrowExceptionForHR(hr);
                }

                bool isFloat32;
                int sampleRate;
                int channels;
                int bitsPerSample;
                try
                {
                    var wfx = Marshal.PtrToStructure<WAVEFORMATEX>(pMixFmt);
                    sampleRate = (int)wfx.nSamplesPerSec;
                    channels = wfx.nChannels;
                    bitsPerSample = wfx.wBitsPerSample;
                    if (wfx.wFormatTag == 3) // WAVE_FORMAT_IEEE_FLOAT
                    {
                        isFloat32 = true;
                    }
                    else if (wfx.wFormatTag == 0xFFFE) // WAVE_FORMAT_EXTENSIBLE
                    {
                        var ext = Marshal.PtrToStructure<WAVEFORMATEXTENSIBLE>(pMixFmt);
                        isFloat32 = ext.SubFormat == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
                    }
                    else
                    {
                        isFloat32 = false;
                    }

                    Guid session = Guid.Empty;
                    hr = client.Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 1_000_000, 0, pMixFmt, ref session);
                    if (hr < 0)
                    {
                        Marshal.ReleaseComObject(client);
                        Marshal.ThrowExceptionForHR(hr);
                    }
                }
                finally
                {
                    Marshal.FreeCoTaskMem(pMixFmt);
                }

                FormatDescription = $"{sampleRate}Hz {channels}ch {(isFloat32 ? "Float32" : $"PCM{bitsPerSample}")} -> 16kHz 1ch PCM16";

                var sampleEvent = new AutoResetEvent(false);
                hr = client.SetEventHandle(sampleEvent.SafeWaitHandle.DangerousGetHandle());
                if (hr < 0)
                {
                    sampleEvent.Dispose();
                    Marshal.ReleaseComObject(client);
                    Marshal.ThrowExceptionForHR(hr);
                }

                Guid iidCap = IID_IAudioCaptureClient;
                hr = client.GetService(ref iidCap, out var capObj);
                if (hr < 0)
                {
                    sampleEvent.Dispose();
                    Marshal.ReleaseComObject(client);
                    Marshal.ThrowExceptionForHR(hr);
                }
                var captureClient = (IAudioCaptureClient)capObj;

                hr = client.Start();
                if (hr < 0)
                {
                    sampleEvent.Dispose();
                    Marshal.ReleaseComObject(captureClient);
                    Marshal.ReleaseComObject(client);
                    Marshal.ThrowExceptionForHR(hr);
                }

                _cts = CancellationTokenSource.CreateLinkedTokenSource(externalCt);
                var token = _cts.Token;
                IsCapturing = true;

                _captureThread = new Thread(() => CaptureLoop(client, captureClient, sampleEvent, isFloat32, sampleRate, channels, bitsPerSample, outputWriter, token))
                {
                    Name = "WasapiMicCapture",
                    IsBackground = true,
                    Priority = ThreadPriority.AboveNormal
                };
                _captureThread.SetApartmentState(ApartmentState.MTA);
                _captureThread.Start();
            }
            finally
            {
                if (device != null) Marshal.ReleaseComObject(device);
                Marshal.ReleaseComObject(enumerator);
            }
        }, externalCt);
    }

    private void CaptureLoop(
        IAudioClient client,
        IAudioCaptureClient captureClient,
        AutoResetEvent sampleEvent,
        bool isFloat32,
        int srcSampleRate,
        int srcChannels,
        int bitsPerSample,
        ChannelWriter<AudioChunk> writer,
        CancellationToken ct)
    {
        using var accum = new MemoryStream(TargetChunkBytes * 2);
        int bytesPerSample = bitsPerSample / 8;
        int frameBytes = bytesPerSample * srcChannels;

        try
        {
            while (!ct.IsCancellationRequested)
            {
                sampleEvent.WaitOne(50);
                if (ct.IsCancellationRequested) break;

                while (!ct.IsCancellationRequested)
                {
                    int hr = captureClient.GetNextPacketSize(out uint packetFrames);
                    if (hr < 0) Marshal.ThrowExceptionForHR(hr);
                    if (packetFrames == 0) break;

                    hr = captureClient.GetBuffer(out IntPtr dataPtr, out uint framesRead, out uint flags, out _, out _);
                    if (hr < 0) Marshal.ThrowExceptionForHR(hr);

                    try
                    {
                        if (framesRead > 0)
                        {
                            if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || dataPtr == IntPtr.Zero)
                            {
                                int outFrames = (int)Math.Round(framesRead * (double)TargetSampleRate / srcSampleRate);
                                accum.Write(new byte[outFrames * 2], 0, outFrames * 2);
                            }
                            else
                            {
                                int byteLen = (int)framesRead * frameBytes;
                                var raw = new byte[byteLen];
                                Marshal.Copy(dataPtr, raw, 0, byteLen);
                                var pcm16k = ConvertTo16kMonoPcm16(raw, (int)framesRead, isFloat32, bitsPerSample, srcSampleRate, srcChannels);
                                accum.Write(pcm16k, 0, pcm16k.Length);
                            }
                        }
                    }
                    finally
                    {
                        captureClient.ReleaseBuffer(framesRead);
                    }
                }

                while (accum.Length >= TargetChunkBytes && !ct.IsCancellationRequested)
                {
                    var buf = accum.GetBuffer();
                    var chunk = new byte[TargetChunkBytes];
                    Buffer.BlockCopy(buf, 0, chunk, 0, TargetChunkBytes);
                    int remaining = (int)accum.Length - TargetChunkBytes;
                    if (remaining > 0)
                        Buffer.BlockCopy(buf, TargetChunkBytes, buf, 0, remaining);
                    accum.SetLength(remaining);

                    double rms = WasapiProcessLoopback.ComputeRmsPcm16(chunk);
                    writer.TryWrite(new AudioChunk(chunk, rms, Environment.TickCount64));
                }
            }
        }
        catch (Exception ex)
        {
            if (!ct.IsCancellationRequested)
                CaptureError?.Invoke($"Mic capture stopped: {ex.Message}");
        }
        finally
        {
            IsCapturing = false;
            try { client.Stop(); } catch { }
            sampleEvent.Dispose();
            Marshal.ReleaseComObject(captureClient);
            Marshal.ReleaseComObject(client);
        }
    }

    private static byte[] ConvertTo16kMonoPcm16(byte[] raw, int inFrames, bool isFloat32, int bitsPerSample, int srcSampleRate, int srcChannels)
    {
        var mono = new float[inFrames];
        int bps = bitsPerSample / 8;
        int frameBytes = bps * srcChannels;
        for (int i = 0; i < inFrames; i++)
        {
            float sum = 0;
            for (int c = 0; c < srcChannels; c++)
            {
                int off = i * frameBytes + c * bps;
                if (isFloat32 && bps == 4)
                    sum += BitConverter.ToSingle(raw, off);
                else if (bps == 2)
                    sum += BitConverter.ToInt16(raw, off) / 32768f;
                else if (bps == 4)
                    sum += BitConverter.ToInt32(raw, off) / 2147483648f;
            }
            mono[i] = sum / srcChannels;
        }

        int outFrames = Math.Max(1, (int)Math.Round(inFrames * (double)TargetSampleRate / srcSampleRate));
        var outBytes = new byte[outFrames * 2];
        double ratio = (double)srcSampleRate / TargetSampleRate;
        for (int i = 0; i < outFrames; i++)
        {
            double pos = i * ratio;
            int i0 = Math.Min((int)pos, inFrames - 1);
            int i1 = Math.Min(i0 + 1, inFrames - 1);
            double frac = pos - i0;
            float val = (float)(mono[i0] * (1.0 - frac) + mono[i1] * frac);
            short s16 = (short)Math.Clamp((int)Math.Round(val * 32767f), -32768, 32767);
            outBytes[i * 2] = (byte)(s16 & 0xFF);
            outBytes[i * 2 + 1] = (byte)((s16 >> 8) & 0xFF);
        }
        return outBytes;
    }

    public void Stop()
    {
        var cts = Interlocked.Exchange(ref _cts, null);
        if (cts != null)
        {
            try { cts.Cancel(); } catch { }
            try { _captureThread?.Join(1500); } catch { }
            cts.Dispose();
        }
        _captureThread = null;
        IsCapturing = false;
    }

    public void Dispose()
    {
        _disposed = true;
        Stop();
    }
}
