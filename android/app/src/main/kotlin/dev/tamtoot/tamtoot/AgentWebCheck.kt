package dev.tamtoot.tamtoot

import android.annotation.SuppressLint
import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.view.View
import android.webkit.*
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream

/** No JavaScript bridge, network, file access or shared browsing origin. */
class AgentWebCheck(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "dev.tamtoot/agent_web")
    private val handler = Handler(Looper.getMainLooper())
    private var browser: WebView? = null
    private var pending: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "check") return@setMethodCallHandler result.notImplemented()
            val html = call.argument<String>("html")
            val width = call.argument<Int>("width") ?: 0
            if (html == null || width !in 240..2560 || pending != null) {
                result.error("WEB_CHECK", "Invalid request or WebView already busy", null)
            } else {
                pending = result
                try { start(html, width) }
                catch (e: Exception) { finish(null, e.message ?: "WebView unavailable") }
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun start(html: String, width: Int) {
        val view = WebView(activity)
        browser = view
        view.settings.apply {
            blockNetworkLoads = true
            allowFileAccess = false
            allowContentAccess = false
            domStorageEnabled = false
            javaScriptCanOpenWindowsAutomatically = false
            javaScriptEnabled = true
        }
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(v: WebView, r: WebResourceRequest) = true
            override fun shouldInterceptRequest(v: WebView, r: WebResourceRequest): WebResourceResponse? {
                if (r.url.scheme in listOf("data", "about")) return null
                return WebResourceResponse("text/plain", "UTF-8", ByteArrayInputStream(byteArrayOf()))
            }
            override fun onRenderProcessGone(v: WebView, detail: RenderProcessGoneDetail): Boolean {
                if (browser === v) finish(null, "WebView renderer stopped")
                return true
            }
        }
        view.webChromeClient = object : WebChromeClient() {
            override fun onReceivedTitle(v: WebView, title: String?) {
                if (title != null && title.startsWith("{")) {
                    handler.post { if (browser === v) finish(title, "") }
                }
            }
        }
        view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(900, View.MeasureSpec.EXACTLY))
        view.layout(0, 0, width, 900)
        handler.postDelayed({ if (browser === view) finish(null, "WebView timed out") }, 12000)
        view.loadData(Base64.encodeToString(html.toByteArray(), Base64.NO_WRAP), "text/html; charset=utf-8", "base64")
    }

    private fun finish(title: String?, error: String) {
        val result = pending ?: return
        pending = null
        handler.removeCallbacksAndMessages(null)
        val view = browser
        browser = null
        view?.destroy()
        if (title == null) result.error("WEB_CHECK", error, null) else result.success(title)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        finish(null, "Preview closed")
    }
}
