package com.xingxun.assist;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.PixelFormat;
import android.graphics.Point;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.Image;
import android.media.ImageReader;
import android.media.projection.MediaProjection;
import android.os.Build;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.Display;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;

/** One user-approved projection. The capture thread owns the display, images and encoder. */
final class ScreenCapture {
    interface Listener {
        boolean canSend();
        void frame(byte[] jpeg);
        void ended(String reason); // Delivered on the main thread.
    }

    private static final int LONG_EDGE = 1280;
    private static final int MAX_BYTES = 1024 * 1024;
    private static final int[] JPEG_QUALITIES = {72, 40};
    private static final int INTERVAL_MS = 167;
    private static final int REFRESH_MS = 3000;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final HandlerThread thread = new HandlerThread("ScreenCapture");
    private final MediaProjection projection;
    private final Listener listener;
    private final Display screen;
    private final int dpi;
    private Handler worker;
    private volatile boolean stopped;
    private volatile Point sentSize;
    private volatile long lastSent;

    private VirtualDisplay mirror;
    private boolean ending;
    private ImageReader reader;
    private Image latest;
    private Point size;
    private Point capturedSize;
    private Bitmap bitmap;
    private ByteBuffer packed;
    private final ByteArrayOutputStream output = new ByteArrayOutputStream();
    private byte[] jpeg;

    private final MediaProjection.Callback callback = new MediaProjection.Callback() {
        @Override public void onStop() {
            finish("系统已停止屏幕共享");
        }

        @Override public void onCapturedContentResize(int width, int height) {
            capturedSize = new Point(width, height);
            if (!capturedSize.equals(size)) sentSize = null;
        }

        @Override public void onCapturedContentVisibilityChanged(boolean visible) {
            if (!visible) finish("共享内容已不可见，已停止协助");
        }
    };

    ScreenCapture(Context context, MediaProjection projection, Listener listener) {
        this.projection = projection;
        this.listener = listener;
        screen = context.getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY);
        dpi = context.getResources().getConfiguration().densityDpi;
    }

    void start() {
        if (worker != null || stopped) return;
        thread.start();
        worker = new Handler(thread.getLooper());
        worker.post(() -> {
            if (stopped) return;
            try {
                projection.registerCallback(callback, worker);
                resize(screenSize());
                lastSent = SystemClock.uptimeMillis();
                tick();
            } catch (RuntimeException e) {
                fail(e);
            }
        });
    }

    @SuppressWarnings("deprecation")
    private Point screenSize() {
        // Use the whole default display, including system bars, even in split screen.
        Point bounds = new Point();
        screen.getRealSize(bounds);
        return bounds;
    }

    boolean inputReady() {
        Point sent = sentSize;
        return !stopped && sent != null && SystemClock.uptimeMillis() - lastSent < 5000
                && sent.equals(screenSize());
    }

    private void resize(Point bounds) {
        sentSize = null;
        size = bounds;
        float scale = Math.min(1f, (float) LONG_EDGE / Math.max(bounds.x, bounds.y));
        int width = Math.round(bounds.x * scale);
        int height = Math.round(bounds.y * scale);
        ImageReader next = ImageReader.newInstance(width, height, PixelFormat.RGBA_8888, 3);
        try {
            next.setOnImageAvailableListener(this::onImage, worker);
            if (mirror == null) {
                mirror = projection.createVirtualDisplay("星巡手机协助", width, height, dpi,
                        DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, next.getSurface(), null, worker);
                if (mirror == null) throw new IllegalStateException("No virtual display");
            } else {
                // A projection token permits only one createVirtualDisplay call.
                mirror.resize(width, height, dpi);
                mirror.setSurface(next.getSurface());
            }
        } catch (RuntimeException e) {
            next.close();
            throw e;
        }
        clearImages();
        reader = next;
        bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        bitmap.setHasAlpha(false);
    }

    private void onImage(ImageReader source) {
        if (stopped || ending || source != reader) return;
        try {
            // Drain at display speed but retain just the newest image, including the
            // final update before a static screen or while the socket is congested.
            Image image = source.acquireLatestImage();
            if (image == null) return;
            if (latest != null) latest.close();
            latest = image;
        } catch (RuntimeException e) {
            fail(e);
        }
    }

    private void tick() {
        if (stopped || ending) return;
        long now = SystemClock.uptimeMillis();
        try {
            Point bounds = screenSize();
            if (!size.equals(bounds)) resize(bounds);
            // Do not apply full-screen coordinates to an app-only or rotating image.
            boolean fullScreen = Build.VERSION.SDK_INT < 34 || size.equals(capturedSize);
            if (now - lastSent > 10000) {
                finish(fullScreen ? "屏幕传输超时，请重新连接" : "请重新连接并选择共享整个屏幕");
                return;
            }
            if (fullScreen && listener.canSend()) {
                if (latest != null) {
                    try (Image image = latest) {
                        latest = null;
                        jpeg = encode(image.getPlanes()[0]);
                    }
                    send();
                } else if (jpeg != null && now - lastSent >= REFRESH_MS) {
                    send();
                }
            }
            worker.postAtTime(this::tick, now + INTERVAL_MS);
        } catch (RuntimeException e) {
            fail(e);
        }
    }

    private void send() {
        if (stopped) return;
        listener.frame(jpeg);
        lastSent = SystemClock.uptimeMillis();
        sentSize = size;
    }

    private byte[] encode(Image.Plane plane) {
        ByteBuffer pixels = plane.getBuffer();
        int rowBytes = bitmap.getWidth() * 4;
        if (plane.getPixelStride() != 4) throw new IllegalStateException("Unexpected pixel stride");
        if (plane.getRowStride() != rowBytes) {
            // The last row need not include the trailing padding.
            if (packed == null) packed = ByteBuffer.allocateDirect(bitmap.getByteCount());
            packed.clear();
            for (int y = 0; y < bitmap.getHeight(); y++) {
                int offset = y * plane.getRowStride();
                pixels.limit(offset + rowBytes);
                pixels.position(offset);
                packed.put(pixels);
            }
            packed.flip();
            pixels = packed;
        }
        bitmap.copyPixelsFromBuffer(pixels);
        for (int quality : JPEG_QUALITIES) {
            output.reset();
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, quality, output)
                    && output.size() <= MAX_BYTES) return output.toByteArray();
        }
        throw new IllegalStateException("JPEG encoding failed");
    }

    private void clearImages() {
        if (latest != null) latest.close();
        if (reader != null) reader.close();
        if (bitmap != null) bitmap.recycle();
        latest = null;
        reader = null;
        bitmap = null;
        packed = null;
        jpeg = null;
    }

    private void fail(RuntimeException error) {
        Log.w("ScreenCapture", "Screen capture failed", error);
        finish("无法共享屏幕，请重新连接并允许录屏");
    }

    private void finish(String reason) {
        if (ending || stopped) return;
        ending = true;
        sentSize = null;
        main.post(() -> {
            if (stopped) return;
            stop();
            listener.ended(reason);
        });
    }

    void stop() {
        if (stopped) return;
        stopped = true;
        if (worker == null) {
            projection.stop();
            return;
        }
        worker.postAtFrontOfQueue(() -> {
            projection.unregisterCallback(callback);
            if (mirror != null) mirror.release();
            clearImages();
            projection.stop();
            thread.quit();
        });
    }
}
