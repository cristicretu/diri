using System.Runtime.InteropServices;
using Windows.Globalization;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using WinRT;

namespace AdemarkWin;

public readonly record struct Rect(int X, int Y, int W, int H)
{
    public static Rect Parse(string s)
    {
        var p = s.Split(',').Select(int.Parse).ToArray();
        return new Rect(p[0], p[1], p[2], p[3]);
    }
    public override string ToString() => $"{X},{Y},{W},{H}";
}

/// One captured frame, BGRA, in CPU memory. `TNs` is when DWM composed it (QPC ns).
public sealed class Frame
{
    public long TNs;
    public int W, H, Stride;
    public byte[] Px = Array.Empty<byte>();

    public byte[] Crop(Rect r, out int w, out int h)
    {
        int x0 = Math.Clamp(r.X, 0, W), y0 = Math.Clamp(r.Y, 0, H);
        w = Math.Clamp(r.W, 0, W - x0); h = Math.Clamp(r.H, 0, H - y0);
        var out_ = new byte[w * h * 4];
        for (int y = 0; y < h; y++) Buffer.BlockCopy(Px, (y0 + y) * Stride + x0 * 4, out_, y * w * 4, w * 4);
        return out_;
    }
}

[ComImport, Guid("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IGraphicsCaptureItemInterop
{
    IntPtr CreateForWindow([In] IntPtr window, [In] ref Guid iid);
    IntPtr CreateForMonitor([In] IntPtr monitor, [In] ref Guid iid);
}

[ComImport, Guid("5B0D3235-4DBA-4D44-865E-8F1D0E4FD04D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
unsafe interface IMemoryBufferByteAccess { void GetBuffer(out byte* buffer, out uint capacity); }

/// Windows.Graphics.Capture of one window, the counterpart of ScreenCaptureKit's
/// desktopIndependentWindow filter. Frames arrive only when the window's pixels change, as with
/// SCStream. Every frame is read back and handed to `OnFrame` on the capture thread, in order.
public sealed unsafe class WindowCapture : IDisposable
{
    [DllImport("d3d11.dll")]
    static extern int D3D11CreateDevice(IntPtr adapter, int driverType, IntPtr software, uint flags, IntPtr levels, uint nLevels,
        uint sdk, out IntPtr device, out int level, out IntPtr context);
    [DllImport("d3d11.dll")] static extern int CreateDirect3D11DeviceFromDXGIDevice(IntPtr dxgi, out IntPtr inspectable);

    static readonly Guid IID_IDXGIDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    static readonly Guid IID_IGraphicsCaptureItem = new("79C3F95B-31F7-4EC2-A464-632EF5D30760");

    readonly IDirect3DDevice device;
    readonly Direct3D11CaptureFramePool pool;
    readonly GraphicsCaptureSession session;
    readonly object gate = new();
    public Action<Frame>? OnFrame;
    public long FirstFrameNs, Frames;
    long lastNs;
    public long LastFrameNs => Interlocked.Read(ref lastNs);

    static IDirect3DDevice? shared;
    /// The D3D device is made once, before any stopwatch starts, so capture start-up is not timed.
    public static IDirect3DDevice Device()
    {
        if (shared != null) return shared;
        int hr = D3D11CreateDevice(IntPtr.Zero, 1 /*HARDWARE*/, IntPtr.Zero, 0x20 /*BGRA_SUPPORT*/, IntPtr.Zero, 0, 7, out IntPtr d3d, out _, out IntPtr ctx);
        Marshal.ThrowExceptionForHR(hr);
        Guid iid = IID_IDXGIDevice;
        Marshal.ThrowExceptionForHR(Marshal.QueryInterface(d3d, in iid, out IntPtr dxgi));
        Marshal.ThrowExceptionForHR(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out IntPtr insp));
        shared = MarshalInterface<IDirect3DDevice>.FromAbi(insp);
        Marshal.Release(insp); Marshal.Release(dxgi); Marshal.Release(ctx); Marshal.Release(d3d);
        return shared;
    }

    /// Only this rectangle of each frame is kept (monitor captures: the window, in monitor pixels).
    /// Null on a monitor capture drops frames until the window exists.
    public Rect? Clip;
    readonly bool monitor;

    public WindowCapture(IntPtr hwnd) : this(hwnd, false) { }

    /// Captures a whole monitor. Started before the app launches, it has no start-up delay once the
    /// window appears, which a window capture (made only after the window exists) has: ~200 ms here.
    public static WindowCapture ForMonitor(IntPtr hmonitor) => new(hmonitor, true);

    WindowCapture(IntPtr handle, bool isMonitor)
    {
        monitor = isMonitor;
        device = Device();
        var factory = ActivationFactory.Get("Windows.Graphics.Capture.GraphicsCaptureItem");
        var interop = factory.AsInterface<IGraphicsCaptureItemInterop>();
        Guid itemIid = IID_IGraphicsCaptureItem;
        IntPtr itemPtr = isMonitor ? interop.CreateForMonitor(handle, ref itemIid) : interop.CreateForWindow(handle, ref itemIid);
        var item = GraphicsCaptureItem.FromAbi(itemPtr);
        Marshal.Release(itemPtr);

        pool = Direct3D11CaptureFramePool.CreateFreeThreaded(device, DirectXPixelFormat.B8G8R8A8UIntNormalized, 3, item.Size);
        pool.FrameArrived += Arrived;
        session = pool.CreateCaptureSession(item);
        try { session.IsBorderRequired = false; } catch { }
        try { session.IsCursorCaptureEnabled = false; } catch { }
    }

    public void Start() => session.StartCapture();

    void Arrived(Direct3D11CaptureFramePool sender, object _)
    {
        using var f = sender.TryGetNextFrame();
        if (f == null) return;
        long t = f.SystemRelativeTime.Ticks * 100;
        var size = f.ContentSize;
        // ContentSize changes when the window is resized: recreate so frames are not stretched.
        if (size.Width != f.Surface.Description.Width || size.Height != f.Surface.Description.Height)
            sender.Recreate(device, DirectXPixelFormat.B8G8R8A8UIntNormalized, 3, size);
        if (monitor && Clip == null) return; // the window isn't there yet
        using var bmp = SoftwareBitmap.CreateCopyFromSurfaceAsync(f.Surface, BitmapAlphaMode.Premultiplied).AsTask().GetAwaiter().GetResult();
        int fullW = Math.Min(bmp.PixelWidth, size.Width), fullH = Math.Min(bmp.PixelHeight, size.Height);
        var c = Clip ?? new Rect(0, 0, fullW, fullH);
        int x0 = Math.Clamp(c.X, 0, fullW), y0 = Math.Clamp(c.Y, 0, fullH);
        int w = Math.Clamp(c.W, 0, fullW - x0), h = Math.Clamp(c.H, 0, fullH - y0);
        var frame = new Frame { TNs = t, W = w, H = h, Stride = w * 4, Px = new byte[w * h * 4] };
        using (var buf = bmp.LockBuffer(BitmapBufferAccessMode.Read))
        using (var reference = buf.CreateReference())
        {
            var plane = buf.GetPlaneDescription(0);
            reference.As<IMemoryBufferByteAccess>().GetBuffer(out byte* data, out uint cap);
            for (int y = 0; y < h; y++)
                Marshal.Copy((IntPtr)(data + plane.StartIndex + (long)(y0 + y) * plane.Stride + x0 * 4), frame.Px, y * w * 4, w * 4);
        }
        lock (gate)
        {
            if (Frames++ == 0) FirstFrameNs = t;
            Interlocked.Exchange(ref lastNs, t);
            OnFrame?.Invoke(frame);
        }
    }

    public void Dispose()
    {
        try { session.Dispose(); } catch { }
        try { pool.Dispose(); } catch { }
    }
}

/// Saves a frame as PNG, for calibrating regions.
public static class Png
{
    public static void WriteRaw(string path, byte[] bgra, int w, int h) => Write(path, new Frame { W = w, H = h, Stride = w * 4, Px = bgra });

    public static (byte[] px, int w, int h) Load(string path)
    {
        using var fs = File.OpenRead(path);
        using var stream = System.IO.WindowsRuntimeStreamExtensions.AsRandomAccessStream(fs);
        var dec = BitmapDecoder.CreateAsync(stream).AsTask().GetAwaiter().GetResult();
        var pd = dec.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, new BitmapTransform(),
            ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage).AsTask().GetAwaiter().GetResult();
        return (pd.DetachPixelData(), (int)dec.PixelWidth, (int)dec.PixelHeight);
    }

    public static void Write(string path, Frame f)
    {
        var packed = new byte[f.W * f.H * 4];
        for (int y = 0; y < f.H; y++) Buffer.BlockCopy(f.Px, y * f.Stride, packed, y * f.W * 4, f.W * 4);
        using var fs = File.Create(path);
        using var stream = System.IO.WindowsRuntimeStreamExtensions.AsRandomAccessStream(fs);
        var enc = BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream).AsTask().GetAwaiter().GetResult();
        enc.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, (uint)f.W, (uint)f.H, 96, 96, packed);
        enc.FlushAsync().AsTask().GetAwaiter().GetResult();
    }
}

/// Windows.Media.Ocr: the counterpart of Vision's VNRecognizeTextRequest. Small regions are scaled up
/// 2x first, because the engine misses text under about 10 px tall.
public static class Ocr
{
    static readonly OcrEngine engine = OcrEngine.TryCreateFromLanguage(new Language("en-US"))
        ?? OcrEngine.TryCreateFromUserProfileLanguages()
        ?? throw new InvalidOperationException("no Windows OCR language installed");

    /// Loads the OCR engine before any stopwatch starts.
    public static void Warm() => Read(new byte[64 * 32 * 4], 64, 32);

    // The engine drops words of under about four letters that touch the image's edge, so the crop gets a
    // 40 px margin of its own background: with it "ad" reads at two letters, as Vision reads it.
    public static string Read(byte[] bgra, int w, int h)
    {
        if (w <= 0 || h <= 0) return "";
        var (px, sw, sh) = Cmd.Prep(bgra, w, h, h < 120 ? 2 : 1, false, 40);
        return ReadRaw(px, sw, sh);
    }

    public static string ReadRaw(byte[] px, int w, int h)
    {
        using var bmp = SoftwareBitmap.CreateCopyFromBuffer(System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsBuffer(px),
            BitmapPixelFormat.Bgra8, w, h, BitmapAlphaMode.Premultiplied);
        var result = engine.RecognizeAsync(bmp).AsTask().GetAwaiter().GetResult();
        return string.Join("\n", result.Lines.Select(l => l.Text));
    }

    public static string ReadFrame(Frame f, Rect r)
    {
        var px = f.Crop(r, out int w, out int h);
        return Read(px, w, h);
    }
}
