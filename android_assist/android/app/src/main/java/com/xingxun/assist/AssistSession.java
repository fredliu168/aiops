package com.xingxun.assist;

import android.app.Activity;
import android.app.KeyguardManager;
import android.content.Context;
import android.content.Intent;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.os.Handler;
import android.os.Looper;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import okhttp3.WebSocket;
import okhttp3.WebSocketListener;
import okio.ByteString;

/** A single in-memory invitation. All state transitions run on the main thread. */
final class AssistSession extends WebSocketListener implements ScreenCapture.Listener {
    enum Phase { CONNECTING, REQUEST, CONSENT, STARTING, SHARING }
    enum Mode { VIEW, POINT, CONTROL }

    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final OkHttpClient CLIENT = new OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false)
            .pingInterval(10, TimeUnit.SECONDS)
            .connectTimeout(10, TimeUnit.SECONDS).build();

    static AssistSession current;
    static String message = "";
    static Runnable observer;
    final Invitation invite;
    String name;
    Phase phase = Phase.CONNECTING;
    Mode mode = Mode.VIEW;

    private final Runnable timeout = () -> end("协助已超时，请对方重新邀请");
    private final AtomicInteger queued = new AtomicInteger();
    private final WebSocket socket;
    private volatile boolean sending;
    private ShareService service;
    private ScreenCapture capture;
    private Intent projectionData;

    private AssistSession(Invitation invite) {
        this.invite = invite;
        Request request = new Request.Builder().url(invite.origin + "/ws").build();
        socket = CLIENT.newWebSocket(request, this);
        MAIN.postDelayed(timeout, 15000);
    }

    static void join(Invitation invitation) {
        if (current != null) return;
        message = "";
        current = new AssistSession(invitation);
        changed();
    }

    static void changed() {
        if (observer != null) observer.run();
    }

    @Override public void onOpen(WebSocket ws, Response response) {
        ws.send("{\"type\":\"join\",\"code\":\"" + invite.code + "\"}");
    }

    @Override public void onMessage(WebSocket ws, String text) {
        if (text.length() > 1024 || queued.incrementAndGet() > 16) {
            ws.cancel();
            return;
        }
        MAIN.post(() -> {
            queued.decrementAndGet();
            if (current != this) return;
            try {
                receive(new JSONObject(text));
            } catch (JSONException | IllegalArgumentException e) {
                end("收到无效消息，协助已结束");
            }
        });
    }

    private void receive(JSONObject data) throws JSONException {
        String type = data.getString("type");
        if (type.equals("ended") || type.equals("stop")) {
            end("对方已结束协助");
        } else if (type.equals("error")) {
            // Never show arbitrary instructions from a server supplied by a deep link.
            end(phase == Phase.CONNECTING ? "邀请无效或已过期，请对方重新邀请" : "连接中断，请重新邀请");
        } else if (type.equals("request") && phase == Phase.CONNECTING) {
            name = data.getString("name").replaceAll("[\\p{C}\\p{Zl}\\p{Zp}]", "").trim();
            if (name.isEmpty() || name.codePointCount(0, name.length()) > 24) {
                throw new JSONException("Invalid helper");
            }
            MAIN.removeCallbacks(timeout);
            MAIN.postDelayed(timeout, 5 * 60000);
            phase = Phase.REQUEST;
            changed();
        } else if (phase == Phase.SHARING && mode != Mode.VIEW && capture.inputReady()) {
            GuidanceService.handle(this, type, data);
        }
    }

    @Override public void onMessage(WebSocket ws, ByteString data) {
        ws.cancel(); // The helper never sends binary data.
    }

    @Override public void onClosing(WebSocket ws, int code, String reason) {
        MAIN.post(() -> end("对方已结束协助"));
    }

    @Override public void onFailure(WebSocket ws, Throwable error, Response response) {
        MAIN.post(() -> end("连接已断开，请检查网络和协助地址"));
    }

    void approve(Context context, Intent data) {
        if (current != this || phase != Phase.CONSENT) return;
        phase = Phase.STARTING;
        projectionData = data;
        try {
            context.startForegroundService(new Intent(context, ShareService.class));
            changed();
        } catch (RuntimeException error) {
            end("系统未能启动屏幕共享，请重新连接");
        }
    }

    void start(ShareService owner) {
        if (current != this || phase != Phase.STARTING) return;
        service = owner;
        try {
            if (owner.getSystemService(KeyguardManager.class).isKeyguardLocked()) {
                end("手机已锁屏，协助已取消");
                return;
            }
            MediaProjection projection = owner.getSystemService(MediaProjectionManager.class)
                    .getMediaProjection(Activity.RESULT_OK, projectionData);
            projectionData = null;
            if (projection == null) throw new IllegalStateException();
            capture = new ScreenCapture(owner, projection, this);
            if (mode != Mode.VIEW && !GuidanceService.begin(this)) {
                end("指引服务不可用，请重新连接");
                return;
            }
            if (!socket.send("{\"type\":\"ready\",\"control\":" + (mode == Mode.CONTROL)
                    + ",\"point\":" + (mode != Mode.VIEW) + "}")) {
                end("连接已断开");
                return;
            }
            phase = Phase.SHARING;
            sending = true;
            capture.start();
            MAIN.removeCallbacks(timeout);
            MAIN.postDelayed(timeout, 30 * 60000);
            changed();
        } catch (RuntimeException e) {
            end("无法共享屏幕，请重新连接并允许录屏");
        }
    }

    @Override public boolean canSend() {
        return sending && socket.queueSize() == 0;
    }

    @Override public void frame(byte[] jpeg) {
        if (sending && !socket.send(ByteString.of(jpeg))) MAIN.post(() -> end("连接已断开"));
    }

    @Override public void ended(String reason) {
        end(reason);
    }

    void end(String reason) {
        if (current != this) return;
        sending = false;
        current = null;
        projectionData = null;
        MAIN.removeCallbacks(timeout);
        GuidanceService.finish(this);
        if (capture != null) capture.stop();
        // Cancel instead of draining queued screen data after local revocation.
        socket.cancel();
        if (service != null) service.stopSelf();
        message = reason;
        changed();
    }
}
