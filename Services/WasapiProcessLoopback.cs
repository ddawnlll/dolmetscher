using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Dolmetscher.Services;

public readonly record struct AudioChunk(byte[] Pcm16kMono, double RmsLevel, long CapturedTimestampMs);

public sealed class WasapiProcessLoopback : IDisposable
{
    private const string VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK = "VAD\\Process_Loopback";
    private const int AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK = 1;
    private const int PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE = 0;

    private const int AUDCLNT_SHAREMODE_SHARED = 0;
    private const uint AUDCLNT_STREAMFLAGS_LOOPBACK = 0x00020000;
    private const uint AUDCLNT_STREAMFLAGS_EVENTCALLBACK = 0x00040000;
    private const uint AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM = 0x80000000;
    private const uint AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY = 0x08000000;
    private const uint AUDCLNT_BUFFERFLAGS_SILENT = 0x2;

    private static readonly Guid IID_IAudioClient = new("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
    private static readonly Guid IID_IAudioCaptureClient = new("C8ADBD64-E71E-48a0-A4DE-185C395CD317");

    private const int TargetSampleRate = 16000;
    private const int TargetChunkBytes = 3200; // 100 ms of 16kHz 16-bit mono PCM

    [StructLayout(LayoutKind.Sequential)]
    private struct AUDIOCLIENT_ACTIVATION_PARAMS
    {
        public int ActivationType;
        public uint TargetProcessId;
        public int ProcessLoopbackMode;
    }

    // 64-bit Windows PROPVARIANT with VT_BLOB
    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct PROPVARIANT_BLOB
    {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public uint cbSize;
        [FieldOffset(16)] public IntPtr pBlobData;
    }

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

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90")]
    private interface IAgileObject { }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("72A22D78-CDE4-431D-B8CC-843A71199B6D")]
    private interface IActivateAudioInterfaceAsyncOperation
    {
        [PreserveSig]
        int GetActivateResult(out int activateResult, [MarshalAs(UnmanagedType.IUnknown)] out object? activatedInterface);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("41D949AB-9862-444A-80F6-C261334DA5EB")]
    private interface IActivateAudioInterfaceCompletionHandler
    {
        [PreserveSig]
        int ActivateCompleted(IActivateAudioInterfaceAsyncOperation activateOperation);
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

    [DllImport("mmdevapi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int ActivateAudioInterfaceAsync(
        string deviceInterfacePath,
        ref Guid riid,
        ref PROPVARIANT_BLOB activationParams,
        IActivateAudioInterfaceCompletionHandler completionHandler,
        out IActivateAudioInterfaceAsyncOperation activationOperation);

    private sealed class CompletionHandler : IActivateAudioInterfaceCompletionHandler, IAgileObject
    {
        private readonly TaskCompletionSource<IAudioClient> _tcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public Task<IAudioClient> Task => _tcs.Task;

        public int ActivateCompleted(IActivateAudioInterfaceAsyncOperation activateOperation)
        {
            try
            {
                int hr = activateOperation.GetActivateResult(out int activateHr, out var obj);
                if (hr < 0)
                {
                    _tcs.TrySetException(Marshal.GetExceptionForHR(hr)!);
                    return 0;
                }
                if (activateHr < 0)
                {
                    _tcs.TrySetException(Marshal.GetExceptionForHR(activateHr)!);
                    return 0;
                }
                if (obj is IAudioClient client)
                {
                    _tcs.TrySetResult(client);
                }
                else
                {
                    _tcs.TrySetException(new InvalidOperationException("Activated audio interface did not return IAudioClient."));
                }
            }
            catch (Exception ex)
            {
                _tcs.TrySetException(ex);
            }
            return 0;
        }
    }

    private Thread? _captureThread;
    private CancellationTokenSource? _cts;
    private volatile bool _disposed;

    public uint TargetPid { get; private set; }
    public bool IsCapturing { get; private set; }
    public string CaptureFormatDescription { get; private set; } = string.Empty;

    public event Action<string>? CaptureError;

    public async Task StartAsync(uint targetProcessId, ChannelWriter<AudioChunk> outputWriter, CancellationToken externalCt)
    {
        if (_disposed) throw new ObjectDisposedException(nameof(WasapiProcessLoopback));
        Stop();

        TargetPid = targetProcessId;
        var client = await ActivateForProcessTreeAsync(targetProcessId, externalCt).ConfigureAwait(false);

        bool isFloat32 = false;
        int srcSampleRate = TargetSampleRate;
        int srcChannels = 1;

        // Prefer direct 16kHz 16-bit mono PCM via WASAPI process loopback resampler
        var fmtPcm16k = new WAVEFORMATEX
        {
            wFormatTag = 1, // WAVE_FORMAT_PCM
            nChannels = 1,
            nSamplesPerSec = TargetSampleRate,
            wBitsPerSample = 16,
            nBlockAlign = 2,
            nAvgBytesPerSec = TargetSampleRate * 2,
            cbSize = 0
        };

        int hr = TryInitialize(client, fmtPcm16k, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY);
        if (hr < 0)
        {
            hr = TryInitialize(client, fmtPcm16k, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK);
        }

        if (hr < 0)
        {
            // Fallback: 48kHz stereo float32 with local downmix & resample to 16kHz mono PCM16
            var fmtFloat48k = new WAVEFORMATEX
            {
                wFormatTag = 3, // WAVE_FORMAT_IEEE_FLOAT
                nChannels = 2,
                nSamplesPerSec = 48000,
                wBitsPerSample = 32,
                nBlockAlign = 8,
                nAvgBytesPerSec = 48000 * 8,
                cbSize = 0
            };
            hr = TryInitialize(client, fmtFloat48k, AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_EVENTCALLBACK);
            if (hr < 0)
            {
                Marshal.ReleaseComObject(client);
                Marshal.ThrowExceptionForHR(hr);
            }
            isFloat32 = true;
            srcSampleRate = 48000;
            srcChannels = 2;
            CaptureFormatDescription = "48kHz 2ch Float32 -> 16kHz 1ch PCM16";
        }
        else
        {
            CaptureFormatDescription = "16kHz 1ch PCM16 (native WASAPI)";
        }

        var sampleEvent = new AutoResetEvent(false);
        hr = client.SetEventHandle(sampleEvent.SafeWaitHandle.DangerousGetHandle());
        if (hr < 0)
        {
            sampleEvent.Dispose();
            Marshal.ReleaseComObject(client);
            Marshal.ThrowExceptionForHR(hr);
        }

        var capGuid = IID_IAudioCaptureClient;
        hr = client.GetService(ref capGuid, out var capObj);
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

        _captureThread = new Thread(() => CaptureLoop(client, captureClient, sampleEvent, isFloat32, srcSampleRate, srcChannels, outputWriter, token))
        {
            Name = $"WasapiLoopback-PID-{targetProcessId}",
            IsBackground = true,
            Priority = ThreadPriority.AboveNormal
        };
        _captureThread.SetApartmentState(ApartmentState.MTA);
        _captureThread.Start();
    }

    private static int TryInitialize(IAudioClient client, WAVEFORMATEX fmt, uint flags)
    {
        IntPtr pFmt = Marshal.AllocCoTaskMem(Marshal.SizeOf<WAVEFORMATEX>());
        try
        {
            Marshal.StructureToPtr(fmt, pFmt, false);
            Guid session = Guid.Empty;
            // 100ms buffer duration (1_000_000 * 100ns)
            return client.Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 1_000_000, 0, pFmt, ref session);
        }
        finally
        {
            Marshal.FreeCoTaskMem(pFmt);
        }
    }

    private static Task<IAudioClient> ActivateForProcessTreeAsync(uint pid, CancellationToken ct)
    {
        // ActivateAudioInterfaceAsync requires an MTA thread so COM callbacks never deadlock an STA UI thread.
        return Task.Run(async () =>
        {
        var actParams = new AUDIOCLIENT_ACTIVATION_PARAMS
        {
            ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK,
            TargetProcessId = pid,
            ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE
        };

        int blobSize = Marshal.SizeOf<AUDIOCLIENT_ACTIVATION_PARAMS>();
        IntPtr blobPtr = Marshal.AllocCoTaskMem(blobSize);
        try
        {
            Marshal.StructureToPtr(actParams, blobPtr, false);
            var propVar = new PROPVARIANT_BLOB
            {
                vt = 65, // VT_BLOB
                cbSize = (uint)blobSize,
                pBlobData = blobPtr
            };

            var handler = new CompletionHandler();
            Guid iid = IID_IAudioClient;
            int hr = ActivateAudioInterfaceAsync(
                VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
                ref iid,
                ref propVar,
                handler,
                out var op);
            if (hr < 0) Marshal.ThrowExceptionForHR(hr);

            try
            {
                using var reg = ct.Register(() => { });
                return await handler.Task.WaitAsync(TimeSpan.FromSeconds(5), ct).ConfigureAwait(false);
            }
            finally
            {
                if (op != null) Marshal.ReleaseComObject(op);
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(blobPtr);
        }
        }, ct);
    }

    private void CaptureLoop(
        IAudioClient client,
        IAudioCaptureClient captureClient,
        AutoResetEvent sampleEvent,
        bool isFloat32,
        int srcSampleRate,
        int srcChannels,
        ChannelWriter<AudioChunk> writer,
        CancellationToken ct)
    {
        using var accum = new MemoryStream(TargetChunkBytes * 2);
        int srcBytesPerFrame = isFloat32 ? (4 * srcChannels) : (2 * srcChannels);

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
                                var silent = new byte[outFrames * 2];
                                accum.Write(silent, 0, silent.Length);
                            }
                            else if (!isFloat32 && srcSampleRate == TargetSampleRate && srcChannels == 1)
                            {
                                int byteLen = (int)framesRead * 2;
                                var raw = new byte[byteLen];
                                Marshal.Copy(dataPtr, raw, 0, byteLen);
                                accum.Write(raw, 0, byteLen);
                            }
                            else
                            {
                                int byteLen = (int)framesRead * srcBytesPerFrame;
                                var raw = new byte[byteLen];
                                Marshal.Copy(dataPtr, raw, 0, byteLen);
                                var pcm16k = ConvertTo16kMonoPcm16(raw, (int)framesRead, isFloat32, srcSampleRate, srcChannels);
                                accum.Write(pcm16k, 0, pcm16k.Length);
                            }
                        }
                    }
                    finally
                    {
                        captureClient.ReleaseBuffer(framesRead);
                    }
                }

                // Emit fixed 100ms (3200-byte) chunks
                while (accum.Length >= TargetChunkBytes && !ct.IsCancellationRequested)
                {
                    var buf = accum.GetBuffer();
                    var chunk = new byte[TargetChunkBytes];
                    Buffer.BlockCopy(buf, 0, chunk, 0, TargetChunkBytes);

                    int remaining = (int)accum.Length - TargetChunkBytes;
                    if (remaining > 0)
                    {
                        Buffer.BlockCopy(buf, TargetChunkBytes, buf, 0, remaining);
                    }
                    accum.SetLength(remaining);

                    double rms = ComputeRmsPcm16(chunk);
                    writer.TryWrite(new AudioChunk(chunk, rms, Environment.TickCount64));
                }
            }
        }
        catch (Exception ex)
        {
            if (!ct.IsCancellationRequested)
            {
                CaptureError?.Invoke($"WASAPI capture stopped: {ex.Message}");
            }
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

    private static byte[] ConvertTo16kMonoPcm16(byte[] raw, int inFrames, bool isFloat32, int srcSampleRate, int srcChannels)
    {
        var mono = new float[inFrames];
        if (isFloat32)
        {
            int frameBytes = 4 * srcChannels;
            for (int i = 0; i < inFrames; i++)
            {
                float sum = 0;
                for (int c = 0; c < srcChannels; c++)
                {
                    sum += BitConverter.ToSingle(raw, i * frameBytes + c * 4);
                }
                mono[i] = sum / srcChannels;
            }
        }
        else
        {
            int frameBytes = 2 * srcChannels;
            for (int i = 0; i < inFrames; i++)
            {
                float sum = 0;
                for (int c = 0; c < srcChannels; c++)
                {
                    sum += BitConverter.ToInt16(raw, i * frameBytes + c * 2) / 32768f;
                }
                mono[i] = sum / srcChannels;
            }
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

    public static double ComputeRmsPcm16(byte[] pcm16)
    {
        int samples = pcm16.Length / 2;
        if (samples == 0) return 0;
        double sumSq = 0;
        for (int i = 0; i < pcm16.Length; i += 2)
        {
            short s = (short)(pcm16[i] | (pcm16[i + 1] << 8));
            double norm = s / 32768.0;
            sumSq += norm * norm;
        }
        return Math.Sqrt(sumSq / samples);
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
