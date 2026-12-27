// apps/mobile/android/app/src/main/kotlin/io/github/lixuedenon/localroll_mobile/OwnerKey.kt
package io.github.lixuedenon.localroll_mobile

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.UserNotAuthenticatedException
import android.util.Base64
import androidx.activity.result.contract.ActivityResultContracts
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_WEAK
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.UnrecoverableKeyException
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executors

/**
 * The key that signs only after the phone's owner confirmed, kept in the
 * phone's secure hardware (see lib/services/owner_key.dart; the iPhone's is
 * in AppDelegate.swift). Channel: localroll/owner.
 *
 * Android 11+: every signature needs its own confirmation. Before, Android
 * cannot tie one to the lock code: the key works for a few seconds after a
 * confirmation, which is asked for before every signature all the same.
 */
class OwnerKey(private val activity: FlutterFragmentActivity) {
    private val work = Executors.newSingleThreadExecutor()
    private var waiting: Asked? = null

    private class Asked(val data: ByteArray, val result: MethodChannel.Result)

    /** The lock screen itself, where the prompt's answer did not open the key. */
    private val lockScreen =
        activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
            val a = waiting
            waiting = null
            if (a != null) {
                if (r.resultCode == android.app.Activity.RESULT_OK) signNow(a, false) else a.result.error("refused", "not confirmed", null)
            }
        }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "localroll/owner").setMethodCallHandler { call, result ->
            when (call.method) {
                "public" -> work.execute {
                    val der = try {
                        if (!locked()) null
                        else {
                            key()
                            Base64.encodeToString(store().getCertificate(ALIAS).publicKey.encoded, Base64.NO_WRAP)
                        }
                    } catch (e: Exception) {
                        null
                    }
                    activity.runOnUiThread { result.success(der) }
                }
                "sign" -> {
                    val data = call.argument<ByteArray>("data")
                    when {
                        data == null -> result.success(null)
                        !locked() -> result.error("no_lock", null, null)
                        else -> ask(Asked(data, result), call.argument<String>("reason") ?: "Keepnear")
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun guard() = activity.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager

    private fun locked() = guard().isDeviceSecure

    private fun store() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    /** The key; made anew when there is none. */
    private fun key(): PrivateKey {
        (store().getKey(ALIAS, null) as? PrivateKey)?.let { return it }
        val b = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setUserAuthenticationRequired(true)
        if (EACH) {
            b.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL)
        } else {
            @Suppress("DEPRECATION")
            b.setUserAuthenticationValidityDurationSeconds(15)
        }
        return KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").run {
            initialize(b.build())
            generateKeyPair().private
        }
    }

    private fun signature() = Signature.getInstance("SHA256withECDSA").apply { initSign(key()) }

    private fun ask(a: Asked, reason: String) {
        val crypto = if (!EACH) null else try {
            BiometricPrompt.CryptoObject(signature())
        } catch (e: Exception) {
            return failed(a, e)
        }
        val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(activity), object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                val s = r.cryptoObject?.signature
                if (s == null) return signNow(a, true)
                work.execute {
                    try {
                        s.update(a.data)
                        done(a, s.sign())
                    } catch (e: Exception) {
                        activity.runOnUiThread { failed(a, e) }
                    }
                }
            }

            override fun onAuthenticationError(code: Int, text: CharSequence) {
                if (code == BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL) a.result.error("no_lock", null, null)
                else a.result.error("refused", "$code $text", null)
            }
        })
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(reason)
            .setAllowedAuthenticators((if (EACH) BIOMETRIC_STRONG else BIOMETRIC_WEAK) or DEVICE_CREDENTIAL)
            .build()
        try {
            if (crypto != null) prompt.authenticate(info, crypto) else prompt.authenticate(info)
        } catch (e: Exception) {
            a.result.error("refused", e.toString(), null)
        }
    }

    /** Before Android 11: right after the confirmation. */
    private fun signNow(a: Asked, again: Boolean) {
        work.execute {
            try {
                done(a, signature().run {
                    update(a.data)
                    sign()
                })
            } catch (e: UserNotAuthenticatedException) {
                // (A face check too weak for keys.)
                activity.runOnUiThread { if (again) byLockScreen(a) else failed(a, e) }
            } catch (e: Exception) {
                activity.runOnUiThread { failed(a, e) }
            }
        }
    }

    private fun byLockScreen(a: Asked) {
        @Suppress("DEPRECATION")
        val i = guard().createConfirmDeviceCredentialIntent("Keepnear", null)
        if (i == null) return a.result.error("no_lock", null, null)
        waiting?.result?.error("refused", "asked again", null)
        waiting = a
        lockScreen.launch(i)
    }

    private fun done(a: Asked, sig: ByteArray) {
        val s = Base64.encodeToString(sig, Base64.NO_WRAP)
        activity.runOnUiThread { a.result.success(s) }
    }

    /** The lock code was taken away meanwhile: that key is gone for good. A
     *  new one is made; PCs learn it when met in the same network. */
    private fun failed(a: Asked, e: Exception) {
        if (e is KeyPermanentlyInvalidatedException || e is UnrecoverableKeyException) {
            try {
                store().deleteEntry(ALIAS)
            } catch (_: Exception) {
            }
            a.result.error("unset", e.toString(), null)
        } else {
            a.result.error("refused", e.toString(), null)
        }
    }

    private companion object {
        const val ALIAS = "keepnear_owner"
        val EACH = Build.VERSION.SDK_INT >= 30
    }
}
