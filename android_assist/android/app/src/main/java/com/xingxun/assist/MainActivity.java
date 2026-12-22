package com.xingxun.assist;

import android.Manifest;
import android.app.Activity;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.media.projection.MediaProjectionConfig;
import android.media.projection.MediaProjectionManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import com.xingxun.assist.AssistSession.Mode;
import com.xingxun.assist.AssistSession.Phase;

public final class MainActivity extends Activity {
    private static final int NOTIFICATIONS = 1, PROJECTION = 2;
    private static final int INK = 0xFF192448, BLUE = 0xFF3348BC, MUTED = 0xFF535F7B,
            TINT = 0xFFE7EBFF, RED = 0xFFB42336;
    private LinearLayout page;
    private ScrollView scroll;
    private EditText server, code;
    private AssistSession consent;
    private boolean debug;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (Build.VERSION.SDK_INT >= 33) setRecentsScreenshotEnabled(false);
        debug = (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
        scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        if (Build.VERSION.SDK_INT >= 29) scroll.setForceDarkAllowed(false);
        page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(dp(24), dp(24), dp(24), dp(32));
        page.setFocusableInTouchMode(true);
        scroll.addView(page, new FrameLayout.LayoutParams(-1, -2, Gravity.CENTER_HORIZONTAL));
        scroll.setOnApplyWindowInsetsListener((v, insets) -> {
            if (Build.VERSION.SDK_INT >= 30) {
                var edges = insets.getInsets(WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                int margin = Math.max(0, (v.getWidth() - dp(520)) / 2);
                v.setPadding(edges.left + margin, edges.top, edges.right + margin, edges.bottom);
            }
            return insets;
        });
        if (Build.VERSION.SDK_INT >= 30) getWindow().setDecorFitsSystemWindows(false);
        setContentView(scroll);
        if (state != null) {
            if (AssistSession.current != null && state.getBoolean("awaitingResult")
                    && AssistSession.current.phase == Phase.CONSENT) consent = AssistSession.current;
            if (AssistSession.current == null) {
                render();
                server.setText(state.getString("server"));
                code.setText(state.getString("code"));
            }
        } else {
            readLink(getIntent());
        }
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putBoolean("awaitingResult", consent != null && consent == AssistSession.current);
        if (server != null) {
            state.putString("server", server.getText().toString());
            state.putString("code", code.getText().toString());
        }
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        readLink(intent);
    }

    private void readLink(Intent intent) {
        if (AssistSession.current != null || !Intent.ACTION_VIEW.equals(intent.getAction())
                || (intent.getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return;
        Uri url = intent.getData();
        if (url == null || !"xingxun-assist".equals(url.getScheme()) || !"join".equals(url.getHost())) return;
        try {
            fill(Invitation.of(url.getQueryParameter("server"), url.getQueryParameter("code"), debug));
        } catch (IllegalArgumentException error) {
            hint("邀请链接不正确，请对方重新发送");
        }
    }

    @Override protected void onStart() {
        super.onStart();
        AssistSession.observer = this::render;
        if (server == null || AssistSession.current != null) render();
    }

    @Override protected void onStop() {
        AssistSession.observer = null;
        super.onStop();
    }

    @Override protected void onDestroy() {
        AssistSession active = AssistSession.current;
        if (isFinishing() && active != null && active.phase != Phase.SHARING) active.end("已取消协助");
        super.onDestroy();
    }

    private void render() {
        page.removeAllViews();
        server = null;
        code = null;
        scroll.scrollTo(0, 0);
        TextView brand = label("星巡   手机协助", 18, BLUE, 0);
        brand.setTypeface(Typeface.DEFAULT_BOLD);
        var icon = getDrawable(R.drawable.ic_assist);
        icon.setBounds(0, 0, dp(36), dp(36));
        brand.setCompoundDrawables(icon, null, null, null);
        brand.setCompoundDrawablePadding(dp(10));
        brand.setGravity(Gravity.CENTER_VERTICAL);
        AssistSession active = AssistSession.current;
        if (active == null) {
            entry();
        } else if (active.phase == Phase.REQUEST) {
            request(active);
        } else if (active.phase == Phase.SHARING) {
            title("正在共享整个屏幕");
            label(active.name + " " + switch (active.mode) {
                case VIEW -> "可以看到你的屏幕。";
                case POINT -> "可以看屏幕、画圈指引，不能替你点击。";
                case CONTROL -> "可以看到并操作你的手机。";
            }, 19, INK, 20);
            label("现在可以打开需要帮助的应用。请勿输入密码、验证码或付款。", 17, MUTED, 18);
            button("结束协助", RED, 32, v -> active.end("你已结束协助"));
            label("锁屏立即结束。" + (ShareService.notificationsVisible(this)
                    ? "也可在通知中点「结束协助」。" : "") +
                    (active.mode == Mode.VIEW ? "" : "长按红色悬浮按钮可换边。"), 16, MUTED, 16);
        } else {
            title(active.phase == Phase.CONNECTING ? "正在连接…" : "等待系统确认…");
            label(active.invite.origin, 17, MUTED, 16);
            button("取消", TINT, 32, v -> active.end("已取消协助"));
        }
    }

    private void entry() {
        title("接收协助");
        if (!AssistSession.message.isEmpty()) label(AssistSession.message, 17, RED, 12);
        label("请让信任的人发来邀请链接。复制后点下方按钮，或手动填写。", 17, MUTED, 12);
        button("粘贴邀请链接", TINT, 24, view -> {
            var clip = getSystemService(ClipboardManager.class).getPrimaryClip();
            try {
                if (clip == null || clip.getItemCount() == 0 || clip.getItemAt(0).getText() == null)
                    throw new IllegalArgumentException();
                fill(Invitation.link(clip.getItemAt(0).getText().toString(), debug));
            } catch (IllegalArgumentException e) {
                hint("请先复制完整的协助链接");
            }
        });
        server = field("协助地址", "例如 help.example.com",
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        code = field("8 位邀请码", "输入邀请码", InputType.TYPE_CLASS_NUMBER);
        button("下一步", BLUE, 28, view -> {
            try {
                AssistSession.join(Invitation.of(server.getText().toString(), code.getText().toString().trim(), debug));
            } catch (IllegalArgumentException e) {
                hint("请核对协助地址和 8 位数字邀请码");
            }
        });
        label("下一步先核对对方信息。未经你同意，对方看不到屏幕。", 15, MUTED, 16);
    }

    private void fill(Invitation invite) {
        AssistSession.message = "";
        render();
        server.setText(invite.origin);
        code.setText(invite.code);
        page.requestFocus();
    }

    private void request(AssistSession active) {
        title("选择协助方式");
        label("协助人  " + active.name, 20, INK, 16);
        label("中转服务  " + active.invite.origin, 15, MUTED, 4);
        label("昵称由对方填写，请先电话核实身份和地址。对方和中转服务都能看到整个屏幕。", 16, MUTED, 12);
        choice(active, Mode.VIEW, "只看屏幕", "对方可以看，你来操作");
        choice(active, Mode.POINT, "圈点指引", "对方画圈告诉你点哪里");
        choice(active, Mode.CONTROL, "允许代操作", "对方也能点击、滑动、返回和回到桌面");
        boolean needAccess = active.mode != Mode.VIEW && !GuidanceService.available();
        if (needAccess) {
            label("请在无障碍设置中开启「星巡指引与操作」，然后返回这里。本次协助结束后会自动关闭。", 16, MUTED, 16);
            button("去无障碍设置", BLUE, 18, view -> {
                try {
                    startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS));
                } catch (RuntimeException e) {
                    hint("请手动打开系统无障碍设置");
                }
            });
        } else {
            label("共享时请勿付款或输入密码。锁屏立即结束。", 15, RED, 16);
            button(active.mode == Mode.CONTROL ? "同意共享并允许代操作" : "同意共享屏幕",
                    BLUE, 18, v -> confirm(active));
        }
        button("拒绝", TINT, 12, v -> active.end("已拒绝协助"));
    }

    private void choice(AssistSession active, Mode mode, String name, String detail) {
        RadioButton item = new RadioButton(this);
        item.setText(getString(R.string.mode_choice, name, detail));
        item.setTextSize(16);
        item.setChecked(active.mode == mode);
        item.setTextColor(item.isChecked() ? BLUE : INK);
        item.setPadding(dp(8), dp(10), dp(8), dp(10));
        item.setBackground(box(item.isChecked() ? TINT : Color.WHITE, item.isChecked() ? BLUE : 0xFFD7DBEA));
        item.setFilterTouchesWhenObscured(true);
        item.setOnClickListener(v -> {
            active.mode = mode;
            if (mode == Mode.VIEW) GuidanceService.finish(active);
            render();
        });
        add(item, 12);
    }

    private void confirm(AssistSession active) {
        if (AssistSession.current != active || active.phase != Phase.REQUEST) return;
        consent = active;
        active.phase = Phase.CONSENT;
        render();
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, NOTIFICATIONS);
        } else {
            askProjection();
        }
    }

    @Override public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(request, permissions, results);
        if (request == NOTIFICATIONS) askProjection();
    }

    private void askProjection() {
        if (consent == null || consent != AssistSession.current || consent.phase != Phase.CONSENT) return;
        try {
            MediaProjectionManager manager = getSystemService(MediaProjectionManager.class);
            Intent request = Build.VERSION.SDK_INT >= 34
                    ? manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                    : manager.createScreenCaptureIntent();
            startActivityForResult(request, PROJECTION);
        } catch (RuntimeException e) {
            consent.end("此手机无法启动屏幕共享");
        }
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != PROJECTION || consent == null || consent != AssistSession.current) return;
        AssistSession active = consent;
        consent = null;
        if (result == RESULT_OK && data != null) active.approve(this, data);
        else active.end("未同意录屏，协助已取消");
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private void add(View child, int top) {
        var params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(top);
        page.addView(child, params);
    }

    private void title(String text) {
        label(text, 28, INK, 28).setTypeface(Typeface.DEFAULT_BOLD);
    }

    private TextView label(String text, int size, int color, int margin) {
        TextView view = new TextView(this);
        view.setText(text);
        view.setTextSize(size);
        view.setTextColor(color);
        view.setLineSpacing(dp(3), 1);
        add(view, margin);
        return view;
    }

    private GradientDrawable box(int color, int border) {
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(color);
        shape.setCornerRadius(dp(14));
        shape.setStroke(dp(1), border);
        return shape;
    }

    private EditText field(String name, String example, int inputType) {
        TextView label = label(name, 16, INK, 20);
        EditText field = new EditText(this);
        field.setId(View.generateViewId());
        label.setLabelFor(field.getId());
        field.setBackground(box(Color.WHITE, 0xFFD0D6E8));
        field.setHint(example);
        field.setSingleLine();
        field.setTextSize(18);
        field.setTextColor(INK);
        field.setHintTextColor(0xFF717D96);
        field.setInputType(inputType);
        field.setPadding(dp(16), dp(14), dp(16), dp(14));
        add(field, 8);
        return field;
    }

    private void button(String text, int background, int margin, View.OnClickListener action) {
        Button button = new Button(this);
        button.setText(text);
        button.setTextSize(18);
        button.setTypeface(Typeface.DEFAULT_BOLD);
        button.setMinHeight(dp(56));
        button.setTextColor(background == TINT ? BLUE : Color.WHITE);
        button.setBackground(box(background, background));
        button.setStateListAnimator(null);
        button.setFilterTouchesWhenObscured(true);
        button.setOnClickListener(action);
        add(button, margin);
    }

    private void hint(String text) {
        Toast.makeText(this, text, Toast.LENGTH_LONG).show();
    }
}
