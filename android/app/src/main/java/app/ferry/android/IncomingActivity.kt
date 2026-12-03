package app.ferry.android

import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.ferry.android.ui.FerryTheme
import app.ferry.android.ui.OfferContent

/** Full-screen-intent target: shows an incoming offer over the lock screen, like a call. */
class IncomingActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        enableEdgeToEdge()
        val key = intent.getIntExtra(EXTRA_KEY, -1)
        setContent {
            FerryTheme {
                val pending by Offers.pending.collectAsStateWithLifecycle()
                val p = pending.firstOrNull { it.key == key } ?: pending.firstOrNull()
                LaunchedEffect(p == null) { if (p == null) finish() }
                Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.55f)).safeDrawingPadding(), contentAlignment = Alignment.BottomCenter) {
                    if (p != null) Surface(
                        shape = RoundedCornerShape(28.dp), color = MaterialTheme.colorScheme.surfaceContainerLow,
                        tonalElevation = 6.dp, modifier = Modifier.padding(12.dp).widthIn(max = 560.dp).fillMaxWidth(),
                    ) { OfferContent(p) }
                }
            }
        }
    }

    companion object {
        private const val EXTRA_KEY = "key"
        fun intent(ctx: Context, key: Int) = Intent(ctx, IncomingActivity::class.java)
            .putExtra(EXTRA_KEY, key)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_USER_ACTION)
    }
}
