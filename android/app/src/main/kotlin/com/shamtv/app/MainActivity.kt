package com.shamtv.landscape

import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    private val knownPackages = setOf(
        "com.guoshi.httpcanary",
        "com.guoshi.httpcanary.premium",
        "com.reqable.android",
        "com.emanuelef.remote_capture",
        "tech.httptoolkit.android.v1",
        "app.greyshirts.sslcapture",
        "jp.co.taosoftware.android.packetcapture",
        "jp.co.taosoftware.android.packetcapturepro",
        "com.minhui.networkcapture"
    )
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "shamtv/network_protection")
            .setMethodCallHandler { call, result ->
                if (call.method != "inspect") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // No installed-app inventory is collected or sent anywhere.
                val packages = call.argument<List<String>>("packages").orEmpty().filter { it in knownPackages }
                val monitor = packages.any { id ->
                    try {
                        @Suppress("DEPRECATION")
                        packageManager.getPackageInfo(id, 0)
                        true
                    } catch (_: PackageManager.NameNotFoundException) {
                        false
                    } catch (_: SecurityException) {
                        false
                    }
                }
                val checkVpn = call.argument<Boolean>("checkVpn") == true
                val vpn = if (!checkVpn) false else try {
                    val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                    val caps = cm.getNetworkCapabilities(cm.activeNetwork)
                    caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
                } catch (_: Exception) { false }
                result.success(mapOf("monitorInstalled" to monitor, "vpnActive" to vpn))
            }
    }
}
