package com.suda.yzune.class_schedule

import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    companion object {
        private const val TAG = "PlatformAi"
        private const val PLATFORM_AI_CHANNEL = "com.suda.yzune.class_schedule/platform_ai"
        private const val SYSTEM_SETTINGS_CHANNEL = "com.suda.yzune.class_schedule/system_settings"

        // ---- AndroidKeyStore AES-256-GCM ----
        private const val KEY_ALIAS = "simple_schedule_ai_secret_v1"
        private const val GCM_IV_LENGTH = 12
        private const val GCM_TAG_BITS = 128
        private const val GCM_TAG_BYTES = GCM_TAG_BITS / 8
        private const val MAX_SECRET_PLAIN_CHARS = 16 * 1024
        private const val MAX_SECRET_ENCODED_CHARS = 32 * 1024

        // ---- 分享接收（P1-19 #1/#2）----
        private const val SHARED_DIR_NAME = "shared_ai"
        private const val MAX_SHARED_FILES = 10
        /** 与 Dart 侧 DocumentExtractService.maxDocumentFileBytes(25 MB) 对齐 */
        private const val MAX_SINGLE_FILE_BYTES = 25L * 1024 * 1024
        private const val MAX_TOTAL_SHARE_BYTES = 60L * 1024 * 1024
        private const val SINGLE_COPY_TIMEOUT_MS = 20_000L
        private const val TOTAL_SHARE_TIMEOUT_MS = 45_000L
        private const val MAX_SHARED_TEXT_CHARS = 50_000
        private const val MAX_DISPLAY_NAME_CHARS = 80
        private const val COPY_BUFFER_BYTES = 64 * 1024
        private const val SHARED_CACHE_TTL_MS = 24L * 60 * 60 * 1000
        private const val SHARED_CACHE_MAX_BYTES = 100L * 1024 * 1024
        /** 容量淘汰时不动最近这段时间内生成的文件（可能正被 Dart 侧读取） */
        private const val SHARED_CACHE_RECENT_GRACE_MS = 10L * 60 * 1000
        /** 冷启动 getInitialSharedPayload 最多等待在途复制的时长 */
        private const val INITIAL_PAYLOAD_WAIT_MS = TOTAL_SHARE_TIMEOUT_MS + 5_000L
        private const val STATE_SHARE_HANDLED = "platform_ai_share_handled"

        // ---- PDF 渲染（P1-19 #4）----
        private const val MAX_RENDER_PAGES = 6
        private const val MAX_PDF_FILE_BYTES = 25L * 1024 * 1024
        private const val MAX_RENDER_WIDTH = 1440
        private const val MAX_RENDER_HEIGHT = 2048
        private const val MAX_PAGE_PIXELS = 1440L * 2048L
        private const val MAX_TOTAL_PIXELS = 3L * 1440L * 2048L
        /** 单页 JPEG 上限；3 页约 4.5 MB，base64 后约 6 MB，低于 ai-proxy 8 MB 限制（待与 Dart/服务端核实） */
        private const val MAX_JPEG_BYTES_PER_PAGE = 1536 * 1024
        private const val MAX_JPEG_BYTES_TOTAL = 4608 * 1024
        private val JPEG_QUALITY_STEPS = intArrayOf(85, 75, 65, 55, 45)

        private val ALLOWED_EXACT_MIME = setOf(
            "application/pdf",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        )
        private val ALLOWED_EXTENSIONS = setOf(
            "pdf", "docx", "pptx", "xlsx",
            "txt", "md", "csv", "json",
            "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp",
        )

        private fun namedFactory(prefix: String): ThreadFactory {
            val seq = AtomicInteger(1)
            return ThreadFactory { r ->
                Thread(r, "$prefix-${seq.getAndIncrement()}").apply {
                    isDaemon = true
                    priority = Thread.NORM_PRIORITY - 1
                }
            }
        }

        /** 分享复制：单线程 + 有界队列，保证顺序且不占 UI 线程；进程级复用，不随 Activity 泄漏。 */
        private val shareCopyExecutor = ThreadPoolExecutor(
            1, 1, 30L, TimeUnit.SECONDS,
            ArrayBlockingQueue(4), namedFactory("share-copy"),
        ).apply { allowCoreThreadTimeOut(true) }

        /** PDF 渲染：单线程 + 有界队列，取代每次 new Thread。 */
        private val pdfRenderExecutor = ThreadPoolExecutor(
            1, 1, 30L, TimeUnit.SECONDS,
            ArrayBlockingQueue(2), namedFactory("pdf-render"),
        ).apply { allowCoreThreadTimeOut(true) }

        /** Keystore 加解密：单线程串行，避免主线程阻塞与并发建钥。 */
        private val cryptoExecutor = ThreadPoolExecutor(
            1, 1, 30L, TimeUnit.SECONDS,
            ArrayBlockingQueue(16), namedFactory("keystore"),
        ).apply { allowCoreThreadTimeOut(true) }

        /** 复制超时看门狗：到点关闭输入流以打断阻塞的 read()。 */
        private val copyWatchdog: ScheduledExecutorService =
            Executors.newSingleThreadScheduledExecutor(namedFactory("share-watchdog"))

        private val keyLock = Any()
    }

    private class ShareLimitException(message: String) : Exception(message)

    private val mainHandler = Handler(Looper.getMainLooper())
    private var platformAiChannel: MethodChannel? = null
    private var systemSettingsChannel: MethodChannel? = null

    // ---- 以下分享状态只在主线程读写 ----
    /** 当前 Flutter 引擎代次；PDF/Keystore 的 Result 与 onSharedPayload 回调按代次判断是否过期。 */
    private var engineGeneration = 0
    /** Dart 是否已经拿过一次 getInitialSharedPayload（之后的载荷走 onSharedPayload）。 */
    private var dartReady = false
    /**
     * Dart 侧 PlatformShareService 是否已挂上 onSharedPayload 处理器。
     * 冷启动 getInitialSharedPayload 只在首页首帧后调用，此时处理器必已挂上；
     * 之后的热启动分享若处理器尚未挂上，invokeMethod 会得到 notImplemented。
     */
    private var shareListenerAttached = false
    private var inFlightShares = 0
    private val pendingPayloads = ArrayDeque<Map<String, Any>>()
    private var initialWaiter: MethodChannel.Result? = null
    private var initialWaiterTimeout: Runnable? = null
    private var destroyed = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 进程启动时顺手清理过期分享缓存（在复制线程上执行，与复制串行，不会误删在途文件）。
        submitCacheCleanup()
        val alreadyHandled = savedInstanceState?.getBoolean(STATE_SHARE_HANDLED, false) == true
        val fromHistory = ((intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (!alreadyHandled && !fromHistory) {
            enqueueShareIntent(intent)
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        // Activity 重建时不再重复处理同一个分享 Intent（防重复投递）。
        outState.putBoolean(STATE_SHARE_HANDLED, true)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        enqueueShareIntent(intent)
    }

    override fun onDestroy() {
        destroyed = true
        initialWaiterTimeout?.let { mainHandler.removeCallbacks(it) }
        initialWaiterTimeout = null
        // 避免 Dart 侧 consumeInitialPayload 的 Future 永远挂起
        initialWaiter?.let { waiter ->
            try {
                waiter.success(null)
            } catch (_: Exception) {
            }
        }
        initialWaiter = null
        pendingPayloads.clear()
        platformAiChannel?.setMethodCallHandler(null)
        platformAiChannel = null
        systemSettingsChannel?.setMethodCallHandler(null)
        systemSettingsChannel = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLATFORM_AI_CHANNEL)
        platformAiChannel = channel
        engineGeneration += 1
        // 新的 Dart isolate 尚未取过冷启动载荷，也尚未挂上 onSharedPayload 处理器
        dartReady = false
        shareListenerAttached = false

        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialSharedPayload" -> handleGetInitialSharedPayload(result)

                "renderPdfPages" -> {
                    val path = call.argument<String>("path")
                    // Dart int 可能以 Int 或 Long 传入
                    val maxPages = ((call.argument<Any>("maxPages") as? Number)?.toInt() ?: 3)
                        .coerceIn(1, MAX_RENDER_PAGES)
                    if (path.isNullOrBlank()) {
                        result.success(emptyList<ByteArray>())
                        return@setMethodCallHandler
                    }
                    val generation = engineGeneration
                    try {
                        pdfRenderExecutor.execute {
                            val outcome = renderPdfPagesToJpeg(path, maxPages)
                            postIfAlive(generation) {
                                if (outcome.pages.isEmpty() && outcome.errorCode != null) {
                                    // Dart 侧 renderPdfPages 捕获所有异常并返回空列表，属可恢复错误。
                                    result.error(outcome.errorCode, outcome.errorMessage, null)
                                } else {
                                    result.success(outcome.pages)
                                }
                            }
                        }
                    } catch (_: RejectedExecutionException) {
                        result.error("PDF_RENDER_BUSY", "PDF 渲染队列已满，请稍后重试", null)
                    }
                }

                "protectSecret" -> {
                    val plain = call.arguments as? String
                    if (plain == null) {
                        result.success(null)
                    } else {
                        runCrypto(result) { protectSecretKeystore(plain) }
                    }
                }

                "unprotectSecret" -> {
                    val encoded = call.arguments as? String
                    if (encoded == null) {
                        result.success(null)
                    } else {
                        runCrypto(result) { unprotectSecretKeystore(encoded) }
                    }
                }

                else -> result.notImplemented()
            }
        }

        val settingsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SYSTEM_SETTINGS_CHANNEL,
        )
        systemSettingsChannel = settingsChannel
        settingsChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "openNotificationSettings" -> result.success(openAppNotificationSettings())
                "openExactAlarmSettings" -> result.success(openExactAlarmSettings())
                else -> result.notImplemented()
            }
        }
    }

    // =====================================================================
    // 系统设置跳转（通知权限 / Android 12+ 精确闹钟权限）
    // =====================================================================

    private fun openAppNotificationSettings(): Boolean {
        if (destroyed || isFinishing) return false
        val primary = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
        } else {
            Intent("android.settings.APP_NOTIFICATION_SETTINGS").apply {
                putExtra("app_package", packageName)
                putExtra("app_uid", applicationInfo.uid)
            }
        }
        if (tryStartActivity(primary)) return true
        val fallback = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", packageName, null),
        )
        return tryStartActivity(fallback)
    }

    private fun openExactAlarmSettings(): Boolean {
        if (destroyed || isFinishing) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val withPackage = Intent(
                Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                Uri.fromParts("package", packageName, null),
            )
            if (tryStartActivity(withPackage)) return true
            val generic = Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM)
            if (tryStartActivity(generic)) return true
        }
        return openAppNotificationSettings()
    }

    private fun tryStartActivity(intent: Intent): Boolean {
        return try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            Log.w(TAG, "Unable to resolve settings intent: ${intent.action}")
            false
        } catch (_: SecurityException) {
            Log.w(TAG, "SecurityException starting settings intent: ${intent.action}")
            false
        }
    }

    // =====================================================================
    // 线程辅助
    // =====================================================================

    private fun postIfAlive(generation: Int, block: () -> Unit) {
        mainHandler.post {
            if (!destroyed && generation == engineGeneration && platformAiChannel != null) {
                block()
            }
        }
    }

    private fun runCrypto(result: MethodChannel.Result, block: () -> String?) {
        val generation = engineGeneration
        try {
            cryptoExecutor.execute {
                val value = try {
                    block()
                } catch (_: Throwable) {
                    null
                }
                postIfAlive(generation) { result.success(value) }
            }
        } catch (_: RejectedExecutionException) {
            // 契约：失败返回 null，Dart 侧 fail-closed
            result.success(null)
        }
    }

    // =====================================================================
    // 分享接收：异步复制 + 冷/热启动投递状态机（P1-19 #1/#2/#3）
    // =====================================================================

    /** 主线程调用：只做轻量的 Intent 解析，真正的 IO 全部丢到 shareCopyExecutor。 */
    @Suppress("DEPRECATION")
    private fun enqueueShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val sharedText = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)
            ?.toString()?.trim().orEmpty()
            .let { if (it.length > MAX_SHARED_TEXT_CHARS) it.substring(0, MAX_SHARED_TEXT_CHARS) else it }

        val uris = mutableListOf<Uri>()
        if (action == Intent.ACTION_SEND) {
            val uri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (uri != null) uris.add(uri)
        } else {
            val list: List<Uri>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            list?.let { uris.addAll(it.take(MAX_SHARED_FILES)) }
        }
        val intentType = intent.type
        // 已消费，避免同一个 Intent 对象被二次处理
        intent.action = null

        if (sharedText.isEmpty() && uris.isEmpty()) return

        inFlightShares += 1
        try {
            shareCopyExecutor.execute {
                val payload = try {
                    buildSharePayload(sharedText, uris, intentType)
                } catch (t: Throwable) {
                    Log.w(TAG, "share copy failed: ${t.javaClass.simpleName}")
                    null
                }
                mainHandler.post { onShareCopyFinished(payload) }
            }
        } catch (_: RejectedExecutionException) {
            Log.w(TAG, "share copy queue full, drop attachments")
            // 文本不依赖 IO，队列满时仍投递文本；onShareCopyFinished 负责把 inFlight 计数减回并唤醒等待者
            val textOnly: Map<String, Any>? = if (sharedText.isNotEmpty()) {
                mapOf("text" to sharedText, "paths" to emptyList<String>())
            } else {
                null
            }
            onShareCopyFinished(textOnly)
        }
    }

    /**
     * 主线程：一次分享的复制结束（成功/失败/超限都会走到这里，保证 inFlight 计数回落）。
     * 不按 engineGeneration 丢弃：引擎重建（Activity 因内存回收重建、热重启）后，
     * 这份载荷仍应交给新引擎的 Dart（新引擎 dartReady=false，会进入待投递队列）。
     * Activity 已销毁时本实例的队列不会再有人读取，只能丢弃（见修改说明「已知局限」）。
     */
    private fun onShareCopyFinished(payload: Map<String, Any>?) {
        inFlightShares = (inFlightShares - 1).coerceAtLeast(0)
        if (destroyed) return
        if (payload != null) {
            if (dartReady && shareListenerAttached) {
                deliverViaOnShared(payload)
            } else {
                pendingPayloads.addLast(payload)
            }
        }
        resolveInitialWaiterIfIdle()
    }

    /** 主线程：Dart 取冷启动载荷。在途复制未完成时挂起 Result，完成后再回复，避免冷启动载荷丢失。 */
    private fun handleGetInitialSharedPayload(result: MethodChannel.Result) {
        // 仍有在途复制时不能直接回 null，否则复制完成后的载荷只能滞留在队列里
        if (dartReady && pendingPayloads.isEmpty() && inFlightShares == 0) {
            result.success(null)
            return
        }
        if (pendingPayloads.isNotEmpty() || inFlightShares == 0) {
            replyInitial(result)
            return
        }
        // 有在途复制：挂起等待；重复调用时先把旧的回复 null，保证每个 Result 只回复一次
        initialWaiter?.success(null)
        initialWaiterTimeout?.let { mainHandler.removeCallbacks(it) }
        initialWaiter = result
        val timeout = Runnable {
            initialWaiterTimeout = null
            val waiter = initialWaiter ?: return@Runnable
            initialWaiter = null
            replyInitial(waiter)
        }
        initialWaiterTimeout = timeout
        mainHandler.postDelayed(timeout, INITIAL_PAYLOAD_WAIT_MS)
    }

    private fun resolveInitialWaiterIfIdle() {
        val waiter = initialWaiter ?: return
        if (pendingPayloads.isEmpty() && inFlightShares > 0) return
        initialWaiter = null
        initialWaiterTimeout?.let { mainHandler.removeCallbacks(it) }
        initialWaiterTimeout = null
        replyInitial(waiter)
    }

    /** 把所有待投递载荷合并成一份返回给 getInitialSharedPayload，之后标记 dartReady。 */
    private fun replyInitial(result: MethodChannel.Result) {
        val merged = mergePayloads(pendingPayloads.toList())
        pendingPayloads.clear()
        dartReady = true
        // Dart 在 PlatformShareService 构造时先挂处理器、首页首帧后才调用 get，故 get 到达即视为已挂上
        shareListenerAttached = true
        result.success(merged)
    }

    private fun mergePayloads(payloads: List<Map<String, Any>>): Map<String, Any>? {
        if (payloads.isEmpty()) return null
        if (payloads.size == 1) return payloads.first()
        val texts = payloads.mapNotNull { (it["text"] as? String)?.takeIf { t -> t.isNotBlank() } }
        val paths = payloads.flatMap { (it["paths"] as? List<*>)?.filterIsInstance<String>().orEmpty() }
            .distinct()
            .take(MAX_SHARED_FILES)
        val text = texts.joinToString("\n\n").let {
            if (it.length > MAX_SHARED_TEXT_CHARS) it.substring(0, MAX_SHARED_TEXT_CHARS) else it
        }
        if (text.isEmpty() && paths.isEmpty()) return null
        return mapOf("text" to text, "paths" to paths)
    }

    /** 热启动投递；若 Dart 侧 handler 尚未注册（notImplemented），退回待投递队列，等 getInitialSharedPayload 取走。 */
    private fun deliverViaOnShared(payload: Map<String, Any>) {
        val channel = platformAiChannel
        if (channel == null) {
            pendingPayloads.addLast(payload)
            dartReady = false
            return
        }
        val generation = engineGeneration
        channel.invokeMethod("onSharedPayload", payload, object : MethodChannel.Result {
            override fun success(result: Any?) {}

            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                Log.w(TAG, "onSharedPayload error: $errorCode")
            }

            override fun notImplemented() {
                if (destroyed || generation != engineGeneration) return
                shareListenerAttached = false
                pendingPayloads.addLast(payload)
            }
        })
    }

    /** 后台线程：清理缓存 → 逐个复制（单文件/总量/超时受限）→ 生成载荷。 */
    private fun buildSharePayload(text: String, uris: List<Uri>, intentType: String?): Map<String, Any>? {
        val targetDir = File(cacheDir, SHARED_DIR_NAME).apply { mkdirs() }
        cleanSharedCache(targetDir)

        val shareDeadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(TOTAL_SHARE_TIMEOUT_MS)
        val paths = mutableListOf<String>()
        var totalBytes = 0L
        for (uri in uris) {
            val now = System.nanoTime()
            if (now >= shareDeadline) {
                Log.w(TAG, "share total timeout, stop copying")
                break
            }
            val remainingBudget = MAX_TOTAL_SHARE_BYTES - totalBytes
            if (remainingBudget <= 0) {
                Log.w(TAG, "share total size limit reached")
                break
            }
            val fileDeadline = minOf(
                shareDeadline,
                now + TimeUnit.MILLISECONDS.toNanos(SINGLE_COPY_TIMEOUT_MS),
            )
            val copied = copyUriToCache(targetDir, uri, intentType, remainingBudget, fileDeadline) ?: continue
            paths.add(copied.first)
            totalBytes += copied.second
        }
        if (text.isEmpty() && paths.isEmpty()) return null
        return mapOf("text" to text, "paths" to paths)
    }

    private fun isAcceptableShareUri(uri: Uri): Boolean {
        // 仅接受 content://，拒绝 file:// 等，防止被诱导复制本应用私有文件后上传
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) return false
        val rawAuthority = uri.authority ?: return false
        // AND-05：剥离 Android 多用户前缀（如 "0@authority"），防止绕过本应用自 Provider 校验
        val authority = rawAuthority.substringAfterLast('@').trim()
        if (authority.isEmpty()) return false
        return try {
            val provider = packageManager.resolveContentProvider(authority, 0)
            provider == null || provider.packageName != packageName
        } catch (_: Exception) {
            false
        }
    }

    private fun isAllowedType(mime: String?, extension: String?): Boolean {
        val m = mime?.lowercase()
        if (m != null) {
            if (m.startsWith("image/") || m.startsWith("text/") || m in ALLOWED_EXACT_MIME) return true
        }
        return extension != null && extension.lowercase() in ALLOWED_EXTENSIONS
    }

    /**
     * 返回 (绝对路径, 字节数)；任何失败/超限/超时返回 null 且删除半成品。
     * 先写入 .part，成功后再 rename，保证 Dart 侧永远看不到半成品。
     */
    private fun copyUriToCache(
        targetDir: File,
        uri: Uri,
        intentType: String?,
        remainingBudget: Long,
        deadlineNanos: Long,
    ): Pair<String, Long>? {
        if (!isAcceptableShareUri(uri)) {
            Log.w(TAG, "reject share uri scheme/authority")
            return null
        }
        val meta = queryNameAndSize(uri)
        val resolvedMime: String? = try {
            contentResolver.getType(uri)
        } catch (_: Exception) {
            null
        }
        val mime = resolvedMime ?: intentType?.takeIf { !it.contains('*') }

        var safeName = sanitizeDisplayName(meta.first ?: uri.lastPathSegment ?: "shared_file")
        var ext = safeName.substringAfterLast('.', "").takeIf { it.isNotEmpty() && it.length <= 8 }
        if (ext == null && mime != null) {
            MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)?.let {
                ext = it
                safeName = "$safeName.$it"
            }
        }
        if (!isAllowedType(mime, ext)) {
            Log.w(TAG, "reject share type")
            return null
        }
        val perFileLimit = minOf(MAX_SINGLE_FILE_BYTES, remainingBudget)
        val declaredSize = meta.second
        if (declaredSize != null && declaredSize > perFileLimit) {
            Log.w(TAG, "reject share: declared size over limit")
            return null
        }

        val prefix = UUID.randomUUID().toString().take(8)
        val partFile = File(targetDir, "${prefix}_$safeName.part")
        val outFile = File(targetDir, "${prefix}_$safeName")
        val inputRef = AtomicReference<InputStream?>(null)
        val timedOut = AtomicBoolean(false)
        var success = false
        val remainingMs = TimeUnit.NANOSECONDS.toMillis(deadlineNanos - System.nanoTime()).coerceAtLeast(1)
        val watchdog = copyWatchdog.schedule({
            timedOut.set(true)
            closeQuietly(inputRef.get())
        }, remainingMs, TimeUnit.MILLISECONDS)
        try {
            val input = contentResolver.openInputStream(uri) ?: return null
            inputRef.set(input)
            var total = 0L
            input.use { src ->
                FileOutputStream(partFile).use { out ->
                    val buf = ByteArray(COPY_BUFFER_BYTES)
                    while (true) {
                        if (timedOut.get() || System.nanoTime() >= deadlineNanos) {
                            throw ShareLimitException("copy timeout")
                        }
                        val n = src.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > perFileLimit) throw ShareLimitException("file too large")
                        out.write(buf, 0, n)
                    }
                    out.fd.sync()
                }
            }
            if (timedOut.get()) throw ShareLimitException("copy timeout")
            if (total == 0L) return null
            if (!partFile.renameTo(outFile)) return null
            success = true
            return outFile.absolutePath to total
        } catch (e: Exception) {
            Log.w(TAG, "share copy aborted: ${e.javaClass.simpleName}")
            return null
        } catch (e: OutOfMemoryError) {
            Log.w(TAG, "share copy OOM")
            return null
        } finally {
            watchdog.cancel(false)
            closeQuietly(inputRef.get())
            if (!success) {
                partFile.delete()
                outFile.delete()
            }
        }
    }

    private fun queryNameAndSize(uri: Uri): Pair<String?, Long?> {
        var name: String? = null
        var size: Long? = null
        try {
            contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
                null, null, null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIdx >= 0 && !cursor.isNull(nameIdx)) name = cursor.getString(nameIdx)
                    val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                        size = cursor.getLong(sizeIdx).takeIf { it >= 0 }
                    }
                }
            }
        } catch (_: Exception) {
        }
        return name to size
    }

    private fun sanitizeDisplayName(raw: String): String {
        var name = raw.substringAfterLast('/').substringAfterLast('\\')
            .replace(Regex("[^a-zA-Z0-9._\\-\\u4e00-\\u9fa5]"), "_")
            .trimStart('.')
        if (name.endsWith(".part", ignoreCase = true)) name = name.dropLast(5)
        if (name.isBlank()) name = "shared_file"
        if (name.length > MAX_DISPLAY_NAME_CHARS) {
            val ext = name.substringAfterLast('.', "").take(8)
            val base = name.take(MAX_DISPLAY_NAME_CHARS - ext.length - 1)
            name = if (ext.isNotEmpty()) "$base.$ext" else name.take(MAX_DISPLAY_NAME_CHARS)
        }
        return name
    }

    private fun submitCacheCleanup() {
        try {
            shareCopyExecutor.execute {
                try {
                    cleanSharedCache(File(cacheDir, SHARED_DIR_NAME))
                } catch (_: Throwable) {
                }
            }
        } catch (_: RejectedExecutionException) {
        }
    }

    /**
     * 只在 shareCopyExecutor（单线程）上调用，因此执行时不存在在途 .part：
     * 1) 删除所有 .part 半成品；2) 删除超过 TTL 的文件；3) 超过容量上限时按时间从旧到新淘汰（跳过最近 10 分钟内的文件）。
     */
    private fun cleanSharedCache(dir: File) {
        val files = dir.listFiles() ?: return
        val now = System.currentTimeMillis()
        val survivors = mutableListOf<File>()
        for (f in files) {
            if (!f.isFile) {
                f.deleteRecursively()
                continue
            }
            if (f.name.endsWith(".part") || now - f.lastModified() > SHARED_CACHE_TTL_MS) {
                f.delete()
            } else {
                survivors.add(f)
            }
        }
        var total = survivors.sumOf { it.length() }
        if (total <= SHARED_CACHE_MAX_BYTES) return
        for (f in survivors.sortedBy { it.lastModified() }) {
            if (total <= SHARED_CACHE_MAX_BYTES) break
            if (now - f.lastModified() < SHARED_CACHE_RECENT_GRACE_MS) continue
            val len = f.length()
            if (f.delete()) total -= len
        }
    }

    private fun closeQuietly(c: Closeable?) {
        try {
            c?.close()
        } catch (_: Exception) {
        }
    }

    // =====================================================================
    // PDF 扫描页渲染（P1-19 #4）
    // =====================================================================

    private class RenderOutcome(
        val pages: List<ByteArray>,
        val errorCode: String? = null,
        val errorMessage: String? = null,
    )

    /** 只允许渲染本应用私有目录下的文件（file_picker / shared_ai 都会复制到 cacheDir）。 */
    private fun isInsideAppPrivateDir(file: File): Boolean {
        val canonical = try {
            file.canonicalPath
        } catch (_: Exception) {
            return false
        }
        val roots = listOfNotNull(cacheDir, filesDir, codeCacheDir, externalCacheDir)
        return roots.any { root ->
            val rootPath = try {
                root.canonicalPath
            } catch (_: Exception) {
                null
            }
            rootPath != null && canonical.startsWith(rootPath + File.separator)
        }
    }

    private fun renderPdfPagesToJpeg(path: String, maxPages: Int): RenderOutcome {
        val file = File(path)
        if (!file.isFile) return RenderOutcome(emptyList(), "PDF_NOT_FOUND", "PDF 文件不存在")
        if (!isInsideAppPrivateDir(file)) {
            return RenderOutcome(emptyList(), "PDF_PATH_REJECTED", "仅允许渲染应用私有目录内的 PDF")
        }
        if (file.length() > MAX_PDF_FILE_BYTES) {
            return RenderOutcome(emptyList(), "PDF_TOO_LARGE", "PDF 超过 25 MB 上限")
        }

        val results = mutableListOf<ByteArray>()
        var pfd: ParcelFileDescriptor? = null
        var renderer: PdfRenderer? = null
        var totalPixels = 0L
        var totalJpegBytes = 0L
        var errorCode: String? = null
        var errorMessage: String? = null
        try {
            pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            renderer = PdfRenderer(pfd)
            val count = minOf(renderer.pageCount, maxPages)
            for (i in 0 until count) {
                val page = renderer.openPage(i)
                var bitmap: Bitmap? = null
                try {
                    val pw = page.width.coerceAtLeast(1)
                    val ph = page.height.coerceAtLeast(1)
                    var scale = minOf(
                        2.0f,
                        MAX_RENDER_WIDTH.toFloat() / pw,
                        MAX_RENDER_HEIGHT.toFloat() / ph,
                    )
                    val pixelScale = Math.sqrt(MAX_PAGE_PIXELS.toDouble() / (pw.toDouble() * ph.toDouble())).toFloat()
                    scale = minOf(scale, pixelScale)
                    val width = (pw * scale).toInt().coerceIn(1, MAX_RENDER_WIDTH)
                    val height = (ph * scale).toInt().coerceIn(1, MAX_RENDER_HEIGHT)
                    val pixels = width.toLong() * height.toLong()
                    if (pixels > MAX_PAGE_PIXELS || totalPixels + pixels > MAX_TOTAL_PIXELS) {
                        errorCode = "PDF_PIXEL_BUDGET"
                        errorMessage = "PDF 页面像素超出预算"
                        break
                    }
                    bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    Canvas(bitmap).drawColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    totalPixels += pixels

                    val remainingTotal = MAX_JPEG_BYTES_TOTAL - totalJpegBytes
                    val budget = minOf(MAX_JPEG_BYTES_PER_PAGE.toLong(), remainingTotal)
                    val jpeg = compressWithinBudget(bitmap, budget)
                    if (jpeg == null) {
                        errorCode = "PDF_JPEG_BUDGET"
                        errorMessage = "PDF 页面压缩后仍超出字节预算"
                        break
                    }
                    results.add(jpeg)
                    totalJpegBytes += jpeg.size
                } finally {
                    bitmap?.recycle()
                    page.close()
                }
            }
        } catch (e: OutOfMemoryError) {
            // Error 不是 Exception，必须单独捕获；已渲染的页照常返回
            errorCode = "PDF_RENDER_OOM"
            errorMessage = "内存不足，PDF 渲染已中止"
        } catch (e: SecurityException) {
            errorCode = "PDF_ENCRYPTED"
            errorMessage = "PDF 已加密或受保护，无法渲染"
        } catch (e: Exception) {
            errorCode = "PDF_RENDER_FAILED"
            errorMessage = "PDF 渲染失败：${e.javaClass.simpleName}"
        } finally {
            try {
                renderer?.close()
            } catch (_: Throwable) {
            }
            try {
                pfd?.close()
            } catch (_: Throwable) {
            }
        }
        return RenderOutcome(results, errorCode, errorMessage)
    }

    /** 逐级降低质量直到不超过字节预算；仍超出返回 null。 */
    private fun compressWithinBudget(bitmap: Bitmap, budget: Long): ByteArray? {
        if (budget <= 0) return null
        for (quality in JPEG_QUALITY_STEPS) {
            val out = ByteArrayOutputStream()
            if (!bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)) return null
            if (out.size() <= budget) return out.toByteArray()
        }
        return null
    }

    // =====================================================================
    // AndroidKeyStore AES-256-GCM（P1-19 #5）
    // 密文格式：Base64(NO_WRAP)( IV[12] || ciphertext || tag[16] )；Dart 侧再加 "enc:v1:" 前缀。
    // 任何失败返回 null（Dart 侧 fail-closed），不回退明文。
    // =====================================================================

    private fun getOrCreateAesKey(): SecretKey? {
        synchronized(keyLock) {
            return try {
                val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
                if (existing != null) return existing
                val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
                val spec = KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .setRandomizedEncryptionRequired(true)
                    .setUserAuthenticationRequired(false)
                    .build()
                keyGenerator.init(spec)
                keyGenerator.generateKey()
            } catch (_: Exception) {
                null
            }
        }
    }

    private fun protectSecretKeystore(plain: String): String? {
        if (plain.isEmpty()) return ""
        if (plain.length > MAX_SECRET_PLAIN_CHARS) return null
        val key = getOrCreateAesKey() ?: return null
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            // 不自带 IV，由 Keystore 生成随机 IV（randomizedEncryptionRequired）
            cipher.init(Cipher.ENCRYPT_MODE, key)
            val iv = cipher.iv
            if (iv == null || iv.size != GCM_IV_LENGTH) return null
            val encrypted = cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
            if (encrypted.size < GCM_TAG_BYTES) return null
            val combined = ByteArray(iv.size + encrypted.size)
            System.arraycopy(iv, 0, combined, 0, iv.size)
            System.arraycopy(encrypted, 0, combined, iv.size, encrypted.size)
            Base64.encodeToString(combined, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    private fun unprotectSecretKeystore(encoded: String): String? {
        if (encoded.isEmpty()) return ""
        if (encoded.length > MAX_SECRET_ENCODED_CHARS) return null
        val combined = try {
            Base64.decode(encoded, Base64.NO_WRAP)
        } catch (_: IllegalArgumentException) {
            return null
        }
        // 至少 IV + 完整 tag；空明文的密文正好是 IV + tag
        if (combined.size < GCM_IV_LENGTH + GCM_TAG_BYTES) return null
        val key = getOrCreateAesKey() ?: return null
        return try {
            val iv = combined.copyOfRange(0, GCM_IV_LENGTH)
            val ciphertext = combined.copyOfRange(GCM_IV_LENGTH, combined.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
            String(cipher.doFinal(ciphertext), Charsets.UTF_8)
        } catch (_: Exception) {
            // 包括 AEADBadTagException（被篡改/换机后密钥不匹配）：返回 null，不删除密钥
            null
        }
    }
}
