package app.ferry.android

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import android.graphics.Bitmap
import android.graphics.Canvas
import android.util.LruCache
import java.io.File

/**
 * Installed apps for the Send picker's Apps tab.
 * full flavor: every installed app (QUERY_ALL_PACKAGES). play flavor: apps with a launcher icon only
 * (MAIN/LAUNCHER <queries> entry in src/play/AndroidManifest.xml), since Play restricts QUERY_ALL_PACKAGES.
 */
data class AppEntry(
    val pkg: String,
    val label: String,
    val version: String,
    val size: Long,
    val system: Boolean,
    val sourceDir: String,
    val splits: List<String>,
)

object Apps {
    private val icons = LruCache<String, Bitmap>(200)

    fun load(ctx: Context): List<AppEntry> {
        val pm = ctx.packageManager
        val pkgs = if (BuildConfig.PLAY_BUILD) launchablePackages(pm) else allPackages(pm)
        return pkgs.mapNotNull { pi ->
            val ai = pi.applicationInfo ?: return@mapNotNull null
            val src = ai.sourceDir ?: return@mapNotNull null
            if (!File(src).canRead()) return@mapNotNull null
            val splits = ai.splitSourceDirs?.toList().orEmpty()
            val size = (listOf(src) + splits).sumOf { runCatching { File(it).length() }.getOrDefault(0L) }
            AppEntry(
                pkg = pi.packageName,
                label = runCatching { ai.loadLabel(pm).toString() }.getOrDefault(pi.packageName).ifBlank { pi.packageName },
                version = pi.versionName ?: pi.longVersionCode.toString(),
                size = size,
                system = (ai.flags and ApplicationInfo.FLAG_SYSTEM) != 0,
                sourceDir = src,
                splits = splits,
            )
        }.sortedBy { it.label.lowercase() }
    }

    /** full flavor only: needs QUERY_ALL_PACKAGES (not declared in the Play build, which never calls this). */
    @SuppressLint("QueryPermissionsNeeded")
    private fun allPackages(pm: PackageManager): List<PackageInfo> = runCatching {
        if (Build.VERSION.SDK_INT >= 33) pm.getInstalledPackages(PackageManager.PackageInfoFlags.of(0))
        else @Suppress("DEPRECATION") pm.getInstalledPackages(0)
    }.getOrElse { emptyList() }

    /** Packages with a launcher activity, visible through the MAIN/LAUNCHER <queries> intent. */
    private fun launchablePackages(pm: PackageManager): List<PackageInfo> {
        val launcher = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val names = runCatching {
            if (Build.VERSION.SDK_INT >= 33) pm.queryIntentActivities(launcher, PackageManager.ResolveInfoFlags.of(0))
            else @Suppress("DEPRECATION") pm.queryIntentActivities(launcher, 0)
        }.getOrElse { emptyList() }.mapNotNull { it.activityInfo?.packageName }.toSet()
        return names.mapNotNull { pkg ->
            runCatching {
                if (Build.VERSION.SDK_INT >= 33) pm.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
                else @Suppress("DEPRECATION") pm.getPackageInfo(pkg, 0)
            }.getOrNull()
        }
    }

    fun icon(ctx: Context, pkg: String, px: Int): Bitmap? {
        icons.get(pkg)?.let { return it }
        val d = runCatching { ctx.packageManager.getApplicationIcon(pkg) }.getOrNull() ?: return null
        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        d.setBounds(0, 0, px, px)
        d.draw(c)
        icons.put(pkg, bmp)
        return bmp
    }

    private fun safe(s: String) = s.map { if (it == '/' || it == '\\' || it == ':' || it.code < 0x20 || it in "*?\"<>|") '_' else it }
        .joinToString("").trim().ifBlank { "app" }

    /** "<Label> <version>.apk", or a "<Label> <version>/" folder with base.apk + every split APK. */
    fun sources(a: AppEntry): List<SendSource> {
        val base = safe("${a.label} ${a.version}")
        if (a.splits.isEmpty()) return listOf(SendSource.LocalFile(a.sourceDir, "$base.apk"))
        return listOf(SendSource.LocalFile(a.sourceDir, "$base/base.apk")) +
            a.splits.map { SendSource.LocalFile(it, "$base/${File(it).name}") }
    }

    /** Ferry's own APK as "Ferry-<versionName>.apk". */
    fun selfSource(ctx: Context): SendSource.LocalFile {
        val pm = ctx.packageManager
        val ai = pm.getApplicationInfo(ctx.packageName, 0)
        val ver = runCatching { pm.getPackageInfo(ctx.packageName, 0).versionName }.getOrNull() ?: "1.0"
        return SendSource.LocalFile(ai.sourceDir, "Ferry-$ver.apk")
    }
}
