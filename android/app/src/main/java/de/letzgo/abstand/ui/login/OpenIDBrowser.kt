package de.letzgo.abstand.ui.login

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import de.letzgo.abstand.data.OpenIDSignInError
import de.letzgo.abstand.data.SignInMethod
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Anmeldeseite im Browser-Tab über der App (iOS: `ASWebAuthenticationSession`). [OpenIDBrowserActivity] liegt
 * unsichtbar unter dem Tab: Kommt die Rückadresse, räumt sie ihn weg; kehrt der Nutzer ohne sie zurück, gilt
 * die Anmeldung als abgebrochen.
 */
object OpenIDBrowser {
    private var pending: CompletableDeferred<String>? = null

    fun method(context: Context): SignInMethod = SignInMethod.OpenID { url -> open(context, url) }

    private suspend fun open(context: Context, url: String): String = withContext(Dispatchers.Main.immediate) {
        val answer = CompletableDeferred<String>()
        pending?.cancel()
        pending = answer
        try {
            context.startActivity(Intent(context, OpenIDBrowserActivity::class.java).putExtra(OpenIDBrowserActivity.EXTRA_URL, url))
            answer.await()
        } finally {
            if (pending === answer) pending = null
        }
    }

    internal fun finish(callback: String) {
        pending?.complete(callback)
    }

    internal fun cancel() {
        pending?.cancel()
    }

    internal fun fail() {
        pending?.completeExceptionally(OpenIDSignInError.CannotOpen())
    }
}

/** Durchsichtige Klammer um den Browser-Tab; siehe [OpenIDBrowser]. */
class OpenIDBrowserActivity : Activity() {
    private var browserStarted = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        browserStarted = savedInstanceState?.getBoolean(KEY_STARTED) ?: false
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // Neue Anmeldung, während eine alte Klammer noch lag.
        if (intent.hasExtra(EXTRA_URL)) browserStarted = false
    }

    override fun onResume() {
        super.onResume()
        val callback = intent?.data
        val url = intent?.getStringExtra(EXTRA_URL)
        when {
            callback != null -> {
                OpenIDBrowser.finish(callback.toString())
                finish()
            }
            browserStarted || url == null -> {
                OpenIDBrowser.cancel()
                finish()
            }
            else -> {
                browserStarted = true
                try {
                    startActivity(browserIntent(url))
                } catch (_: ActivityNotFoundException) {
                    OpenIDBrowser.fail()
                    finish()
                }
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(KEY_STARTED, browserStarted)
    }

    /** Custom Tab, wenn der Browser es kann (Session-Extra genügt dafür), sonst ein normales Browserfenster. */
    private fun browserIntent(url: String): Intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
        addCategory(Intent.CATEGORY_BROWSABLE)
        putExtras(Bundle().apply { putBinder(EXTRA_CUSTOM_TABS_SESSION, null) })
    }

    companion object {
        internal const val EXTRA_URL = "url"
        private const val KEY_STARTED = "browserStarted"
        private const val EXTRA_CUSTOM_TABS_SESSION = "android.support.customtabs.extra.SESSION"
    }
}

/** Nimmt `abstand://oauth` vom Browser an und reicht die Antwort an die wartende Klammer weiter. */
class OpenIDRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent?.data?.let { callback ->
            startActivity(
                Intent(this, OpenIDBrowserActivity::class.java)
                    .setData(callback)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            )
        }
        finish()
    }
}
