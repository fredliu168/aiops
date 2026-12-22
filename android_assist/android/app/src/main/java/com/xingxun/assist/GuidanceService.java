package com.xingxun.assist;

import android.accessibilityservice.AccessibilityService;
import android.annotation.SuppressLint;
import android.accessibilityservice.GestureDescription;
import android.app.KeyguardManager;
import android.graphics.Color;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.Point;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityEvent;
import android.widget.TextView;

import java.lang.ref.WeakReference;

import org.json.JSONException;
import org.json.JSONObject;

/** No view hierarchy access. A temporary overlay and gestures bound to a locally approved session. */
public final class GuidanceService extends AccessibilityService {
    private static WeakReference<GuidanceService> instance = new WeakReference<>(null);
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable clearPoint = () -> remove(this.marker);
    private AssistSession session;
    private WindowManager windows;
    private View marker;
    private TextView stop;
    private boolean sensitiveWindow;

    @Override protected void onServiceConnected() {
        AssistSession pending = AssistSession.current;
        if (pending == null || pending.phase != AssistSession.Phase.REQUEST
                || pending.mode == AssistSession.Mode.VIEW) {
            // The invitation could have expired while Android Settings was open.
            disableSelf();
            return;
        }
        instance = new WeakReference<>(this);
        windows = getSystemService(WindowManager.class);
        AssistSession.changed();
    }

    static boolean available() {
        return instance.get() != null;
    }

    static boolean begin(AssistSession session) {
        GuidanceService service = instance.get();
        if (service == null) return false;
        service.showStop(session);
        return true;
    }

    static void finish(AssistSession ended) {
        GuidanceService service = instance.get();
        if (service == null || (service.session != null && service.session != ended)) return;
        service.clear();
        instance.clear();
        service.disableSelf();
    }

    private void clear() {
        session = null;
        main.removeCallbacks(clearPoint);
        remove(marker);
        remove(stop);
    }

    private void remove(View view) {
        if (view != null && view.isAttachedToWindow()) windows.removeViewImmediate(view);
    }

    @Override public void onDestroy() {
        AssistSession active = session;
        clear();
        if (instance.get() == this) instance.clear();
        if (active != null) active.end("指引服务已关闭，协助已结束");
        else AssistSession.changed();
        super.onDestroy();
    }

    @Override public void onInterrupt() {
        if (session != null) session.end("指引服务已中断");
    }

    @Override public void onAccessibilityEvent(AccessibilityEvent event) {
        // Observe only the foreground package, never the contents of a window.
        if (session == null || session.mode != AssistSession.Mode.CONTROL
                || event.getEventType() != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) return;
        String pkg = String.valueOf(event.getPackageName());
        sensitiveWindow = pkg.equals("com.android.systemui") || pkg.equals("com.android.settings")
                || pkg.endsWith(".permissioncontroller") || pkg.endsWith(".packageinstaller");
    }

    static void handle(AssistSession source, String type, JSONObject data) throws JSONException {
        GuidanceService service = instance.get();
        if (service == null || service.session != source || AssistSession.current != source) return;
        if (service.getSystemService(KeyguardManager.class).isKeyguardLocked()) {
            source.end("手机已锁屏，协助已结束");
            return;
        }
        try {
            service.apply(type, data);
        } catch (RuntimeException e) {
            source.end("系统无法执行指引，协助已停止");
        }
    }

    @SuppressWarnings("deprecation")
    private void apply(String type, JSONObject data) throws JSONException {
        if (session.mode == AssistSession.Mode.VIEW) return;
        Point screen = new Point();
        windows.getDefaultDisplay().getRealSize(screen);
        if ("point".equals(type)) {
            showPoint(coordinate(data, "x", screen.x), coordinate(data, "y", screen.y));
            return;
        }
        if (session.mode != AssistSession.Mode.CONTROL) return;
        switch (type) {
            case "home" -> performGlobalAction(GLOBAL_ACTION_HOME);
            case "back" -> performGlobalAction(GLOBAL_ACTION_BACK);
            case "tap", "swipe" -> {
                if (sensitiveWindow) return;
                Path path = new Path();
                path.moveTo(coordinate(data, "x", screen.x), coordinate(data, "y", screen.y));
                int duration = 65;
                if ("swipe".equals(type)) {
                    path.lineTo(coordinate(data, "toX", screen.x), coordinate(data, "toY", screen.y));
                    duration = data.getInt("duration");
                    if (duration < 100 || duration > 1500) return;
                }
                GestureDescription gesture = new GestureDescription.Builder()
                        .addStroke(new GestureDescription.StrokeDescription(path, 0, duration)).build();
                dispatchGesture(gesture, null, null);
            }
        }
    }

    private static int coordinate(JSONObject data, String key, int size) throws JSONException {
        double value = data.getDouble(key);
        if (!(value >= 0 && value <= 1)) throw new JSONException("Invalid coordinate");
        return (int) Math.round(value * (size - 1));
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    @SuppressLint("RtlHardcoded") // Android gesture coordinates always originate at the physical left edge.
    private WindowManager.LayoutParams overlay(int w, int h, int flags) {
        WindowManager.LayoutParams params = new WindowManager.LayoutParams(w, h,
                WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | flags, PixelFormat.TRANSLUCENT);
        params.gravity = Gravity.TOP | Gravity.LEFT;
        return params;
    }

    private void showStop(AssistSession active) {
        session = active;
        stop = new TextView(this);
        stop.setText("■  结束协助");
        stop.setTextSize(15);
        stop.setTextColor(Color.WHITE);
        stop.setGravity(Gravity.CENTER);
        stop.setPadding(dp(14), 0, dp(14), 0);
        GradientDrawable pill = new GradientDrawable();
        pill.setCornerRadius(dp(24));
        pill.setColor(0xF5B42336);
        stop.setBackground(pill);
        stop.setOnClickListener(view -> active.end("你已结束协助"));
        WindowManager.LayoutParams params = overlay(-2, dp(46), 0);
        params.gravity = Gravity.TOP | Gravity.END;
        params.y = dp(10);
        params.x = dp(8);
        // Long press moves the button if it covers an app control.
        stop.setOnLongClickListener(view -> {
            params.gravity = Gravity.TOP | (params.gravity == (Gravity.TOP | Gravity.END)
                    ? Gravity.START : Gravity.END);
            windows.updateViewLayout(stop, params);
            return true;
        });
        windows.addView(stop, params);
    }

    private void showPoint(int x, int y) {
        main.removeCallbacks(clearPoint);
        remove(marker);
        marker = new View(this);
        GradientDrawable circle = new GradientDrawable();
        circle.setShape(GradientDrawable.OVAL);
        circle.setColor(0x25FF4610);
        circle.setStroke(dp(5), 0xFFFF4610);
        marker.setBackground(circle);
        int radius = dp(28);
        WindowManager.LayoutParams params = overlay(2 * radius, 2 * radius,
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS);
        if (Build.VERSION.SDK_INT >= 30) {
            params.setFitInsetsTypes(0);
            params.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        }
        params.x = x - radius;
        params.y = y - radius;
        windows.addView(marker, params);
        main.postDelayed(clearPoint, 2200);
    }
}
