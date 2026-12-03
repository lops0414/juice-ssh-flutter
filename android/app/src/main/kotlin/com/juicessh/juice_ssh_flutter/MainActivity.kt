package com.juicessh.juice_ssh_flutter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 宿主 Activity：只多做一件事 —— 端口转发的常驻通知。
 *
 * 原版 JuiceSSH 每条活动转发都会挂一个通知（`gi0.smali` 里
 * `NotificationCompat.Builder.setUsesChronometer(true)` + 一个
 * `addAction(...)` 的停止动作，文案是 `@string/disconnect`），而
 * `PortForward.openInBrowser` 决定点开通知时去哪：为真就
 * `ACTION_VIEW http://localhost:<localPort>`，否则回到应用本体。
 * 这里用框架 API（minSdk 26，不需要 androidx）复刻同一套行为。
 */
class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null

    /** 音量键改字号：原版终端页里 keycode 24/25 = 字号 +1 / -1，且事件被吃掉。 */
    private var keyChannel: MethodChannel? = null
    private var volumeKeysActive = false

    /**
     * 终端长按菜单：**用 Android 原生 ContextMenu**（原版就是
     * `registerForContextMenu(TerminalView)` + `openContextMenu`）。
     *
     * 为什么必须走原生而不是 Flutter Overlay：IME 是系统层窗口
     * （`TYPE_INPUT_METHOD`），Flutter 的 Overlay 画不到它上面；而系统 ContextMenu
     * 是 Activity 的子窗口，在 ColorOS 上与 IME 的相对层级和原版一致 ——
     * 原版实拍里菜单就是压在输入键盘上沿、键盘仍弹着。
     */
    private var pendingMenuResult: MethodChannel.Result? = null
    private var menuDimView: android.view.View? = null
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    private fun showNativeContextMenu(
        title: String,
        labels: List<String>,
        result: MethodChannel.Result,
    ) {
        // 只允许一个菜单在途：上一个直接按"取消"收尾。
        pendingMenuResult?.success(null)
        pendingMenuResult = result

        val decor = window?.decorView
        if (decor == null) {
            pendingMenuResult = null
            result.success(null)
            return
        }
        val context = this
        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()

        val panel = android.widget.LinearLayout(context).apply {
            orientation = android.widget.LinearLayout.VERTICAL
            setBackgroundColor(android.graphics.Color.parseColor("#FAFAFA"))
            setPadding(0, dp(8), 0, dp(8))
        }
        if (title.isNotEmpty()) {
            panel.addView(android.widget.TextView(context).apply {
                text = title
                setTextColor(android.graphics.Color.parseColor("#D5BA31"))
                textSize = 16f
                setPadding(dp(24), dp(14), dp(24), dp(14))
            })
        }
        labels.forEachIndexed { index, label ->
            panel.addView(android.widget.TextView(context).apply {
                text = label
                setTextColor(android.graphics.Color.parseColor("#333333"))
                textSize = 16f
                setPadding(dp(24), dp(14), dp(24), dp(14))
                isClickable = true
                setOnClickListener {
                    val r = pendingMenuResult
                    pendingMenuResult = null
                    r?.success(index)
                    dismissMenuPopup()
                }
            })
        }

        // 全屏遮罩 + 居中面板：原版弹出菜单时**底下整体变暗**（模态观感，
        // 用户实测反馈"弹出菜单底下整体变暗"）。遮罩与面板放在同一个
        // PopupWindow 里，才能一起显示在输入法键盘之上。
        val dim = android.widget.FrameLayout(context).apply {
            setBackgroundColor(android.graphics.Color.parseColor("#52000000"))
            isClickable = true
            setOnClickListener {
                val r = pendingMenuResult
                pendingMenuResult = null
                r?.success(null)
                dismissMenuPopup()
            }
            // 窗口是 focusable（FLAG_ALT_FOCUSABLE_IM），BACK 先到本窗口；
            // 面板自身没有输入框，必须在这里消费返回键，否则 BACK 会被丢弃
            // （实测按了没反应）。
            setOnKeyListener { _, keyCode, event ->
                if (keyCode == android.view.KeyEvent.KEYCODE_BACK) {
                    if (event.action == android.view.KeyEvent.ACTION_UP) {
                        val r = pendingMenuResult
                        pendingMenuResult = null
                        r?.success(null)
                        dismissMenuPopup()
                    }
                    true
                } else {
                    false
                }
            }
        }
        val width = (resources.displayMetrics.widthPixels * 0.86f).toInt()
        dim.addView(
            panel,
            android.widget.FrameLayout.LayoutParams(
                width,
                android.view.ViewGroup.LayoutParams.WRAP_CONTENT,
                android.view.Gravity.CENTER,
            ),
        )

        android.util.Log.i("JuiceSshMenu", "show overlay items=${labels.size}")
        // 不用 PopupWindow：它的窗口被限制在状态栏/导航栏以内，遮罩顶部会
        // 露出一条没变暗的区域（用户实测观感不合格）。直接用 WindowManager
        // 加一个应用子窗口，`FLAG_LAYOUT_IN_SCREEN | FLAG_LAYOUT_NO_LIMITS`
        // 让它铺满整个屏幕（含状态栏）：遮罩、面板一起显示在输入法键盘之上，
        // 键盘保持弹着（`FLAG_NOT_FOCUSABLE` 不抢焦点）。
        val wm = getSystemService(android.content.Context.WINDOW_SERVICE)
            as android.view.WindowManager
        val params = android.view.WindowManager.LayoutParams(
            android.view.ViewGroup.LayoutParams.MATCH_PARENT,
            android.view.ViewGroup.LayoutParams.MATCH_PARENT,
            android.view.WindowManager.LayoutParams.TYPE_APPLICATION_PANEL,
            // 保持 NOT_FOCUSABLE：窗口不抢输入法焦点，键盘弹着时菜单照常显示。
            //
            // 已知限制（2050/2051 实测）：为了让**第一次**返回就关菜单，试过
            // `FLAG_ALT_FOCUSABLE_IM`（窗口可聚焦、不隐藏 IME）并给遮罩层加了
            // OnKeyListener + requestFocus，但 BACK 到不了该 View（panel 窗口
            // 没有 Activity 的 Window.Callback），按键被直接丢弃。可选的另一条路
            // 是 focusable=true，但实测会让输入法收起（键盘状态被改变）。
            // 当前取舍：保住键盘状态；菜单打开时返回键不会跳去弹退出对话框，
            // 首次返回可能被输入法吃掉（收键盘），再次返回才关菜单。
            android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            android.graphics.PixelFormat.TRANSLUCENT,
        ).apply {
            token = window?.decorView?.windowToken
        }
        // 出场过渡（对齐原版：遮罩是渐显的，不是瞬间出现）：
        // 遮罩 0 → 1 淡入，面板同时轻微放大 + 淡入。
        dim.alpha = 0f
        panel.alpha = 0f
        panel.scaleX = 0.96f
        panel.scaleY = 0.96f
        try {
            wm.addView(dim, params)
        } catch (e: Exception) {
            android.util.Log.e("JuiceSshMenu", "addView failed: $e")
            val r = pendingMenuResult
            pendingMenuResult = null
            r?.success(null)
            return
        }
        menuDimView = dim
        // 让面板里的这层 View 拿到窗口焦点，才能收到 BACK（OnKeyListener）。
        dim.isFocusable = true
        dim.requestFocus()
        // 状态栏区域：系统状态栏窗口始终压在最上层，应用子窗口即使铺到 y=0
        // 也盖不住它（实测状态栏仍是终端底色 (37,78,89)）。所以直接把系统
        // 状态栏底色刷成与遮罩相同的半透明黑，视觉上与遮罩连成一片；关闭时
        // 恢复透明（终端页本身就是 transparent，由 Flutter 内容铺满）。
        window?.statusBarColor = 0x52000000
        dim.animate().alpha(1f).setDuration(160).start()
        panel.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(160).start()
    }

    private fun dismissMenuPopup() {
        val dim = menuDimView
        menuDimView = null
        // 恢复状态栏：终端页状态栏本来就是透明（内容铺满），菜单期间临时
        // 刷成遮罩色，关闭菜单必须还原，否则状态栏会一直暗着。
        window?.statusBarColor = android.graphics.Color.TRANSPARENT
        if (dim == null) return
        val wm = getSystemService(android.content.Context.WINDOW_SERVICE)
            as android.view.WindowManager
        // 出场淡出（120ms），与出场渐显对称；结束再真正移除窗口。
        // 用主线程 Handler 延时移除（`withEndAction` 在窗口动画被打断时可能不执行，
        // 实测返回键关闭时遮罩淡出但面板还留在屏幕上）。
        dim.animate().alpha(0f).setDuration(120).start()
        mainHandler.postDelayed({
            try {
                wm.removeViewImmediate(dim)
            } catch (_: Exception) {
                // 窗口已被系统移除等情况，忽略。
            }
        }, 130)
    }

    override fun onCreateContextMenu(
        menu: android.view.ContextMenu,
        v: android.view.View,
        menuInfo: android.view.ContextMenu.ContextMenuInfo?,
    ) {
        super.onCreateContextMenu(menu, v, menuInfo)
    }

    override fun onBackPressed() {
        // 菜单（原生窗口）打开时，返回键只关菜单；菜单关掉后再次返回才走
        // Flutter 侧的"你想让会话在后台运行吗"对话框。和 Flutter 的对话框
        // 一样，浮层与对话框按"从最顶层往下关"处理。
        if (menuDimView != null) {
            val r = pendingMenuResult
            pendingMenuResult = null
            r?.success(null)
            dismissMenuPopup()
            return
        }
        super.onBackPressed()
    }

    override fun dispatchKeyEvent(event: android.view.KeyEvent): Boolean {
        // 返回键的浮层优先：菜单打开时返回键只关菜单，不能漏到 Flutter 侧。
        if (event.keyCode == android.view.KeyEvent.KEYCODE_BACK && menuDimView != null) {
            if (event.action == android.view.KeyEvent.ACTION_UP) {
                val r = pendingMenuResult
                pendingMenuResult = null
                r?.success(null)
                dismissMenuPopup()
            }
            return true
        }
        if (volumeKeysActive &&
            event.action == android.view.KeyEvent.ACTION_DOWN &&
            (event.keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP ||
                event.keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN)
        ) {
            val delta = if (event.keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP) 1 else -1
            android.util.Log.i("JuiceSshVolume", "volume key delta=$delta")
            keyChannel?.invokeMethod("volumeKey", delta)
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    /** 通知上的「停止」动作：把转发 id 送回 Dart 侧去真正断开。 */
    private val stopReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val id = intent?.getIntExtra(EXTRA_FORWARD_ID, -1) ?: -1
            if (id >= 0) {
                android.util.Log.i("JuiceSshForward", "stop action id=$id")
                channel?.invokeMethod("onStopForward", id)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // **不要在这里建通知渠道**（第 350 轮）。
        //
        // 本应用 targetSdk=29（与原版 3.2.2 对齐，见 build.gradle.kts 的注释）。Android 13+
        // 对 targetSdk<33 的应用，**创建首个通知渠道的那一刻**系统会自动弹出通知授权框。
        // 放在启动路径上，就意味着每次冷启动都糊一个系统弹窗：它抢焦点、盖住触摸注入，
        // 集成测试里表现为"测试刚开始就有一个没人认领的窗口"。
        //
        // 所以渠道一律**按需**创建，就在本页真正要发通知之前（见 showNotification 与
        // showBell），授权也在同一刻请求 —— 与原版"用到通知时才打扰用户"一致。

        keyChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.juicessh.juice_ssh_flutter/hardware_keys",
        )
        keyChannel?.setMethodCallHandler { call, result ->
            if (call.method == "setActive") {
                volumeKeysActive = call.argument<Boolean>("active") ?: false
                android.util.Log.i("JuiceSshVolume", "active=$volumeKeysActive")
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        // 状态栏底色：Flutter 侧的 SystemUiOverlayStyle.statusBarColor 在本机
        // （API 36 + Flutter 3.47.7）不生效（Flutter 默认 edgeToEdge），直接设窗口属性则有效。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "juicessh/system_ui",
        ).setMethodCallHandler { call, result ->
            if (call.method == "setStatusBar") {
                // Dart 的 int 超过 32 位时会按 Long 编码（0xFFRRGGBB 必然超），
                // 所以必须按 Number 取再截断 —— 用 argument<Int> 会拿到 null。
                val color = (call.argument<Any>("color") as? Number)?.toInt() ?: 0
                val lightIcons = call.argument<Boolean>("lightIcons") ?: false
                android.util.Log.i(
                    "JuiceSshStatusBar",
                    "setStatusBar color=" + Integer.toHexString(color) + " light=" + lightIcons,
                )
                if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
                    val mask = android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                    window?.insetsController?.setSystemBarsAppearance(
                        if (lightIcons) mask else 0,
                        mask,
                    )
                } else {
                    @Suppress("DEPRECATION")
                    window?.decorView?.systemUiVisibility =
                        if (lightIcons) android.view.View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR else 0
                }
                // 接管状态栏绘制：状态栏保持透明，由 Flutter 内容自己铺到屏幕顶端。
                // 首页的黄头、终端页的底色、连接页的黑色都会自然延伸进状态栏区域，
                // 不再靠"给状态栏刷一块同色"来遮掩。
                @Suppress("DEPRECATION")
                window?.statusBarColor = android.graphics.Color.TRANSPARENT
                @Suppress("DEPRECATION")
                android.util.Log.i(
                    "JuiceSshStatusBar",
                    "after set: window.statusBarColor=" +
                        Integer.toHexString(window?.statusBarColor ?: 0),
                )
                result.success(null)
            } else if (call.method == "showContextMenu") {
                // 终端长按菜单：交给 Android 原生 ContextMenu 渲染，
                // 样式与层级才和原版一致（见 showNativeContextMenu 的注释）。
                val title = call.argument<String>("title") ?: ""
                val labels =
                    call.argument<List<Any>>("items")?.map { it.toString() } ?: emptyList()
                showNativeContextMenu(title, labels, result)
            } else if (call.method == "imeVisible") {                // 输入法此刻是否真的可见。终端页的 Toggle Keyboard 键靠它决定
                // 该弹出还是收起 —— Dart 侧自己记账会在系统手势收起键盘后失配，
                // 表现就是"点了没反应"。
                val insets = window?.decorView?.rootWindowInsets
                val visible = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    insets?.isVisible(android.view.WindowInsets.Type.ime()) ?: false
                } else {
                    @Suppress("DEPRECATION")
                    (insets?.systemWindowInsetBottom ?: 0) > 0
                }
                android.util.Log.i("JuiceSshIme", "imeVisible=$visible")
                result.success(visible)
            } else {
                result.notImplemented()
            }
        }

        // 会话保活：前台服务 + 电池优化白名单。
        //
        // 为什么需要：真机实测连上后按 HOME，ColorOS 会把进程压成 cached 直接杀掉
        // （Killing ... (adj 910): stop ... due to o-stop(40)，
        // reason=13 (OTHER KILLS BY SYSTEM)），会话随之消失。前台服务的常驻通知
        // 让系统不把本进程当可回收缓存 —— 原版 JuiceSSH「保持后台」同理。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "juicessh/keepalive",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val intent = Intent(this, TerminalKeepAliveService::class.java).apply {
                        putExtra(
                            TerminalKeepAliveService.EXTRA_TITLE,
                            call.argument<String>("title"),
                        )
                        putExtra(
                            TerminalKeepAliveService.EXTRA_TEXT,
                            call.argument<String>("text"),
                        )
                    }
                    startForegroundService(intent)
                    // 常驻通知需要 POST_NOTIFICATIONS；缺权限时系统会静默丢弃通知，
                    // 但前台服务本身仍然生效。
                    requestNotificationPermission()
                    result.success(null)
                }
                "stop" -> {
                    stopService(Intent(this, TerminalKeepAliveService::class.java))
                    result.success(null)
                }
                "ignoringBatteryOptimizations" -> {
                    val pm = getSystemService(android.os.PowerManager::class.java)
                    result.success(pm?.isIgnoringBatteryOptimizations(packageName) ?: false)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    result.success(requestIgnoreBatteryOptimizations())
                }
                "openBatterySettings" -> {
                    result.success(openAppDetailSettings())
                }
                else -> result.notImplemented()
            }
        }

        val methodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL_NAME,
        )
        channel = methodChannel
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "show" -> {
                    val id = call.argument<Int>("id")
                    if (id == null) {
                        result.error("bad_args", "id is required", null)
                    } else {
                        showNotification(
                            id,
                            call.argument<String>("title") ?: "Port forward",
                            call.argument<String>("text") ?: "",
                            call.argument<String>("url"),
                            call.argument<String>("disconnectLabel") ?: "Disconnect",
                        )
                        result.success(null)
                    }
                }

                "cancel" -> {
                    call.argument<Int>("id")?.let {
                        android.util.Log.i("JuiceSshForward", "cancel id=$it")
                        getSystemService(NotificationManager::class.java).cancel(it)
                    }
                    result.success(null)
                }
                // 终端响铃（`terminal:bell_mode = 2`，见 zi0.smali / Config.smali）。
                "bell" -> {
                    showBell(
                        call.argument<String>("title") ?: "Terminal Bell",
                        call.argument<String>("text") ?: "Terminal bell received!",
                    )
                    result.success(null)
                }

                "requestPermission" -> {
                    requestNotificationPermission()
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        }

        val filter = IntentFilter(ACTION_STOP)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(stopReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(stopReceiver, filter)
        }
    }

    override fun onDestroy() {
        try {
            unregisterReceiver(stopReceiver)
        } catch (_: IllegalArgumentException) {
            // 没注册成功时忽略。
        }
        channel = null
        super.onDestroy()
    }

    private fun createNotificationChannel(
        id: String = CHANNEL_ID,
        name: String = "Port forwards",
        description: String = "Active SSH port forwards",
    ) {
        val manager = getSystemService(NotificationManager::class.java)
        // 渠道的重要性创建之后不可修改，定义变了要先删掉再建。
        val existing = manager.getNotificationChannel(id)
        if (existing != null &&
            existing.importance == NotificationManager.IMPORTANCE_DEFAULT
        ) {
            return
        }
        if (existing != null) {
            manager.deleteNotificationChannel(id)
        }
        val channel = NotificationChannel(
            id,
            name,
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            this.description = description
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    // 响铃通知用固定 id：连续响铃是在**更新同一条**通知，对应原版那条
    // `x_terminal_bells` = "%d terminal bells"（多条时换成计数文案）。
    private val bellChannelId = "terminal_bell"
    private val bellNotificationId = 9001

    /// @brief 申请忽略电池优化（系统弹「允许应用在后台运行？」）。
    ///
    /// ColorOS 的「完全允许后台行为」对第三方应用就是这道授权；拿不到时退回到
    /// 应用详情页，由用户手动改（见 openAppDetailSettings）。
    private fun requestIgnoreBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        val pm = getSystemService(android.os.PowerManager::class.java) ?: return false
        if (pm.isIgnoringBatteryOptimizations(packageName)) return true
        val intent = Intent(
            android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
        ).setData(Uri.parse("package:" + packageName))
        return try {
            startActivity(intent)
            true
        } catch (_: Exception) {
            openAppDetailSettings()
        }
    }

    /// @brief 打开本应用的系统详情页（电池/自启动等开关都在它的下一级）。
    private fun openAppDetailSettings(): Boolean {
        return try {
            startActivity(
                Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                    .setData(Uri.parse("package:" + packageName))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun showBell(title: String, text: String) {
        // 按需建渠道 + 请求授权（原因见 configureFlutterEngine 里的注释）。
        requestNotificationPermission()
        createNotificationChannel(
            bellChannelId,
            "Terminal bell",
            "Terminal bell received while connected",
        )
        val intent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val notification = Notification.Builder(this, bellChannelId)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setAutoCancel(true)
            .setColor(0xFFD5BA31.toInt())
            .setContentIntent(
                PendingIntent.getActivity(
                    this,
                    0,
                    intent,
                    PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .build()
        android.util.Log.i("JuiceSshForward", "bell title=$title text=$text")
        getSystemService(NotificationManager::class.java)
            .notify(bellNotificationId, notification)
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        if (!granted) {
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 4711)
        }
    }

    private fun showNotification(
        id: Int,
        title: String,
        text: String,
        url: String?,
        disconnectLabel: String,
    ) {
        // 按需建渠道 + 请求授权（原因见 configureFlutterEngine 里的注释）。
        createNotificationChannel()
        requestNotificationPermission()
        // 点开通知的去向由 `PortForward.openInBrowser` 决定（原版 `gi0.smali`）。
        val contentIntent = if (url != null) {
            PendingIntent.getActivity(
                this,
                id,
                Intent(Intent.ACTION_VIEW).setData(Uri.parse(url)).setFlags(0x40080000),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        } else {
            PendingIntent.getActivity(
                this,
                id,
                Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val stopIntent = PendingIntent.getBroadcast(
            this,
            id,
            Intent(ACTION_STOP)
                .setPackage(packageName)
                .putExtra(EXTRA_FORWARD_ID, id),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // 便于验证：原版 `openInBrowser` 决定的就是这个值，打出来以便
        // `adb logcat` 核对（为真时应是 http://localhost:<localPort>）。
        android.util.Log.i(
            "JuiceSshForward",
            "notification id=$id title=$title url=$url",
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(contentIntent)
            .setUsesChronometer(true)
            .setOngoing(true)
            .setAutoCancel(false)
            .setColor(ACCENT_COLOR)
            .addAction(
                Notification.Action.Builder(
                    Icon.createWithResource(this, R.mipmap.ic_launcher),
                    disconnectLabel,
                    stopIntent,
                ).build(),
            )
            .build()
        try {
            getSystemService(NotificationManager::class.java).notify(id, notification)
        } catch (_: SecurityException) {
            // 没有 POST_NOTIFICATIONS 权限时静默失败，不影响转发本身。
        }
    }

    companion object {
        private const val CHANNEL_NAME = "com.juicessh.juice_ssh_flutter/port_forwards"
        private const val CHANNEL_ID = "port_forwards"
        private const val ACTION_STOP = "com.juicessh.juice_ssh_flutter.STOP_FORWARD"
        private const val EXTRA_FORWARD_ID = "forward_id"

        /** 品牌黄 `@color/accent_bold`，与原版通知的 `setColor` 一致。 */
        private const val ACCENT_COLOR = 0xFFD5BA31.toInt()
    }
}
