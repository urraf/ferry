package app.ferry.android

import android.app.Activity
import android.app.DownloadManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import android.widget.Toast

/** Invisible trampoline that opens received files / the Ferry folder / a URL with fallbacks. */
class OpenActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val url = intent.getStringExtra(EXTRA_URL)
        val uris = androidx.core.content.IntentCompat.getParcelableArrayListExtra(intent, EXTRA_URIS, Uri::class.java).orEmpty()
        val mimes = intent.getStringArrayListExtra(EXTRA_MIMES).orEmpty()
        when {
            url != null -> tryStart(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
            uris.size == 1 -> openFile(this, uris[0], mimes.firstOrNull())
            else -> openFolder(this)
        }
        finish()
    }

    private fun tryStart(i: Intent): Boolean = try {
        startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); true
    } catch (e: Exception) { false }

    companion object {
        private const val EXTRA_URL = "url"
        private const val EXTRA_URIS = "uris"
        private const val EXTRA_MIMES = "mimes"

        fun urlIntent(ctx: Context, url: String) = Intent(ctx, OpenActivity::class.java)
            .putExtra(EXTRA_URL, url).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        fun filesIntent(ctx: Context, uris: List<Uri>, mimes: List<String?>) = Intent(ctx, OpenActivity::class.java)
            .putParcelableArrayListExtra(EXTRA_URIS, ArrayList(uris))
            .putStringArrayListExtra(EXTRA_MIMES, ArrayList(mimes.map { it ?: "*/*" }))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            .setData(Uri.parse("ferry://open/${System.nanoTime()}"))

        fun openFile(ctx: Context, uri: Uri, mime: String?) {
            val type = mime?.takeIf { it != "*/*" } ?: ctx.contentResolver.getType(uri) ?: "*/*"
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, type)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                ctx.startActivity(view)
            } catch (e: Exception) {
                openFolder(ctx)
            }
        }

        fun openFolder(ctx: Context) {
            val doc = DocumentsContract.buildDocumentUri("com.android.externalstorage.documents", "primary:Download/Ferry")
            val tries = listOf(
                Intent(Intent.ACTION_VIEW).setDataAndType(doc, DocumentsContract.Document.MIME_TYPE_DIR),
                Intent(Intent.ACTION_VIEW).setDataAndType(doc, "vnd.android.document/directory")
                    .setPackage("com.google.android.documentsui"),
                Intent(DownloadManager.ACTION_VIEW_DOWNLOADS),
            )
            for (i in tries) {
                try {
                    ctx.startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION))
                    return
                } catch (_: Exception) {}
            }
            Toast.makeText(ctx, "Files are in Download/Ferry", Toast.LENGTH_LONG).show()
        }
    }
}
