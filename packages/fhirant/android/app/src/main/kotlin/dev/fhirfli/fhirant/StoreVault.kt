package dev.fhirfli.fhirant

import android.app.Activity
import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.security.keystore.UserNotAuthenticatedException
import androidx.biometric.BiometricManager.Authenticators.DEVICE_CREDENTIAL
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.spec.MGF1ParameterSpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.spec.OAEPParameterSpec
import javax.crypto.spec.PSource

/**
 * The phone's half of the store lock (Dart: lib/src/services/store_vault.dart).
 *
 * One RSA-2048 key pair in the Android Keystore, held in StrongBox where the
 * phone has it and in the TEE otherwise. Its private key decrypts only right
 * after the person confirms the phone's screen lock, every time:
 * setUserAuthenticationParameters(0, AUTH_DEVICE_CREDENTIAL), the
 * confirmation bound to the one decryption through BiometricPrompt's
 * CryptoObject (API 30 and later). Below API 30 that binding does not exist
 * for the screen lock, so the key there may be used for 30 seconds after the
 * screen lock is confirmed (setUserAuthenticationValidityDurationSeconds),
 * the confirmation asked by KeyguardManager.
 *
 * A key pair, not scarab's AES key (scarab KeyVault.kt), because the server
 * locks the store key again whenever an administrator's password is proven
 * or changed, which may happen from another device with nobody at this
 * phone: the public key encrypts with no confirmation, and only opening
 * needs the person.
 *
 * RSA-OAEP with SHA-256, MGF1 with SHA-1: the Keystore's RSA keys take SHA-1
 * as the MGF1 digest unless told otherwise, and the setting to change it
 * (setMgf1Digests) exists only from API 34; both sides name it explicitly.
 *
 * Removing or resetting the phone's screen lock destroys the key
 * ("irreversibly invalidated once the secure lock screen is disabled",
 * KeyGenParameterSpec.Builder.setUserAuthenticationRequired).
 */
class StoreVault(private val activity: FragmentActivity) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "fhirant/store_vault"
        private const val ALIAS = "fhirant_store_vault"
        private const val PROBE = "fhirant_store_vault_probe"
        private const val TRANSFORMATION = "RSA/ECB/OAEPWithSHA-256AndMGF1Padding"
        private const val CONFIRM_REQUEST = 0x5354
        private const val LEGACY_SECONDS = 30
        private val OAEP = OAEPParameterSpec(
            "SHA-256",
            "MGF1",
            MGF1ParameterSpec.SHA1,
            PSource.PSpecified.DEFAULT,
        )
    }

    private val keyStore: KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    /** The decryption waiting for the screen lock below API 30. */
    private var waiting: (() -> Unit)? = null
    private var waitingResult: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "status" -> result.success(status())
                "seal" -> result.success(seal(call.argument<ByteArray>("secret")!!))
                "open" -> open(
                    call.argument<ByteArray>("sealed")!!,
                    call.argument<String>("title") ?: "Open FHIR ANT",
                    call.argument<String>("subtitle") ?: "Use the code that unlocks this phone",
                    call.argument<String>("retry") ?: "That took too long. Please try again.",
                    result,
                )
                else -> result.notImplemented()
            }
        } catch (e: KeyPermanentlyInvalidatedException) {
            result.error("invalidated", e.message, null)
        } catch (e: Exception) {
            result.error("failure", "${e.javaClass.simpleName}: ${e.message}", null)
        }
    }

    private fun status(): Map<String, Any> {
        val keyguard = activity.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        val lockSet = keyguard.isDeviceSecure
        // A key needing the screen lock cannot be made without one. The
        // level is read from the vault key if it exists, otherwise from a
        // probe key made the same way and deleted at once: making the vault
        // key here would hide that an earlier one was destroyed.
        val level = when {
            !lockSet -> "none"
            keyStore.containsAlias(ALIAS) -> securityLevel(privateKey(ALIAS)!!)
            else -> try {
                generateEither(PROBE)
                securityLevel(privateKey(PROBE)!!)
            } finally {
                keyStore.deleteEntry(PROBE)
            }
        }
        return mapOf(
            "screenLockSet" to lockSet,
            "securityLevel" to level,
            "keyExists" to keyStore.containsAlias(ALIAS),
            "platform" to "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})",
        )
    }

    /** [secret] encrypted to the vault's public key; no confirmation. */
    private fun seal(secret: ByteArray): ByteArray {
        if (!keyStore.containsAlias(ALIAS)) generateEither(ALIAS)
        val certificate = keyStore.getCertificate(ALIAS)
        // A software copy of the public key: public-key operations need no
        // confirmation and are done outside the Keystore.
        val public = KeyFactory.getInstance("RSA")
            .generatePublic(X509EncodedKeySpec(certificate.publicKey.encoded))
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, public, OAEP)
        return cipher.doFinal(secret)
    }

    private fun open(sealed: ByteArray, title: String, subtitle: String, retry: String, result: MethodChannel.Result) {
        // Something was sealed but the key is gone: Android deletes a
        // screen-lock-bound key when the screen lock is removed.
        val key = privateKey(ALIAS)
        if (key == null) {
            result.error("invalidated", "vault key missing", null)
            return
        }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        if (perUse(key)) {
            val fresh = { Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.DECRYPT_MODE, key, OAEP) } }
            confirm(fresh, title, subtitle, retry, result) { c -> c.doFinal(sealed) }
            return
        }
        // Below API 30 (or a key made there): confirm first, then use the
        // key within its window.
        val decrypt = {
            try {
                cipher.init(Cipher.DECRYPT_MODE, key, OAEP)
                result.success(cipher.doFinal(sealed))
            } catch (e: KeyPermanentlyInvalidatedException) {
                result.error("invalidated", e.message, null)
            } catch (e: UserNotAuthenticatedException) {
                result.error("cancelled", e.message, null)
            } catch (e: Exception) {
                result.error("failure", "${e.javaClass.simpleName}: ${e.message}", null)
            }
        }
        val keyguard = activity.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        @Suppress("DEPRECATION")
        val intent = keyguard.createConfirmDeviceCredentialIntent(title, subtitle)
        if (intent == null) {
            result.error("noScreenLock", "no screen lock is set", null)
            return
        }
        waitingResult?.error("cancelled", "replaced by another request", null)
        waiting = decrypt
        waitingResult = result
        @Suppress("DEPRECATION")
        activity.startActivityForResult(intent, CONFIRM_REQUEST)
    }

    /** Called by the activity with the screen-lock confirmation's answer. */
    fun onActivityResult(requestCode: Int, resultCode: Int): Boolean {
        if (requestCode != CONFIRM_REQUEST) return false
        val run = waiting
        val result = waitingResult
        waiting = null
        waitingResult = null
        if (resultCode == Activity.RESULT_OK && run != null) {
            run()
        } else {
            result?.error("cancelled", "screen lock not confirmed", null)
        }
        return true
    }

    /**
     * Asks for the screen lock, then runs [use] with the unlocked cipher.
     *
     * The decryption starts when [fresh] makes the cipher, before the prompt,
     * because the confirmation is bound to that one operation. A StrongBox
     * drops an operation left open too long: on a OnePlus CPH2749 (NXP SN220,
     * Android 16) this key's shape decrypted after a 20 s wait and failed
     * after 30 s and 40 s with INVALID_OPERATION_HANDLE, while the TEE worked
     * at 40 s (measured 2026-12-09; scarab PR #23 found the same for its AES
     * key, 20 s ok, 25 s and more failing). NXP's StrongBox closes its session
     * 20 s after an operation begins (react-native-biometrics PR #111, merged
     * 2026-10-21). So when the operation is found dropped after a
     * confirmation, a fresh one is made and the prompt shown once more with
     * [retry], as that library does; a second drop is a failure.
     */
    private fun confirm(
        fresh: () -> Cipher,
        title: String,
        subtitle: String,
        retry: String,
        result: MethodChannel.Result,
        retried: Boolean = false,
        use: (Cipher) -> ByteArray,
    ) {
        val cipher = fresh()
        var answered = false
        fun answer(block: () -> Unit) {
            if (answered) return
            answered = true
            block()
        }
        val prompt = BiometricPrompt(
            activity,
            ContextCompat.getMainExecutor(activity),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) = answer {
                    try {
                        result.success(use(r.cryptoObject!!.cipher!!))
                    } catch (e: Exception) {
                        when {
                            !dropped(e) -> result.error("failure", "${e.javaClass.simpleName}: ${e.message}", null)
                            retried -> result.error("failure", "the phone dropped the decryption twice", null)
                            // After the first prompt has closed (500 ms, as the
                            // library found the second prompt needs).
                            else -> android.os.Handler(activity.mainLooper).postDelayed({
                                try {
                                    confirm(fresh, title, retry, retry, result, retried = true, use = use)
                                } catch (e2: KeyPermanentlyInvalidatedException) {
                                    result.error("invalidated", e2.message, null)
                                } catch (e2: Exception) {
                                    result.error("failure", "${e2.javaClass.simpleName}: ${e2.message}", null)
                                }
                            }, 500)
                        }
                    }
                }

                override fun onAuthenticationError(code: Int, message: CharSequence) = answer {
                    when (code) {
                        BiometricPrompt.ERROR_USER_CANCELED,
                        BiometricPrompt.ERROR_NEGATIVE_BUTTON,
                        BiometricPrompt.ERROR_CANCELED -> result.error("cancelled", message.toString(), null)
                        BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL -> result.error("noScreenLock", message.toString(), null)
                        else -> result.error("failure", "prompt error $code: $message", null)
                    }
                }
            },
        )
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(title)
            .setSubtitle(subtitle)
            .setAllowedAuthenticators(DEVICE_CREDENTIAL)
            .build()
        prompt.authenticate(info, BiometricPrompt.CryptoObject(cipher))
    }

    /** Whether [e] says the Keystore had dropped the operation (seen as "Invalid operation handle"). */
    private fun dropped(e: Throwable): Boolean =
        generateSequence(e) { it.cause }.any {
            it.message?.contains("INVALID_OPERATION_HANDLE") == true ||
                it.message?.contains("invalid operation handle", ignoreCase = true) == true
        }

    private fun privateKey(alias: String): PrivateKey? = keyStore.getKey(alias, null) as PrivateKey?

    /** Whether each use of [key] needs its own confirmation (API 30 and later). */
    private fun perUse(key: PrivateKey): Boolean {
        if (Build.VERSION.SDK_INT < 30) return false
        val info = KeyFactory.getInstance(key.algorithm, "AndroidKeyStore")
            .getKeySpec(key, KeyInfo::class.java)
        return info.userAuthenticationValidityDurationSeconds == 0
    }

    private fun generateEither(alias: String) {
        if (Build.VERSION.SDK_INT >= 28) {
            try {
                generate(alias, strongBox = true)
                return
            } catch (e: StrongBoxUnavailableException) {
                // No StrongBox on this phone: the TEE.
            }
        }
        generate(alias, strongBox = false)
    }

    private fun generate(alias: String, strongBox: Boolean) {
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setKeySize(2048)
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_OAEP)
            .setUserAuthenticationRequired(true)
            .apply {
                if (Build.VERSION.SDK_INT >= 30) {
                    setUserAuthenticationParameters(0, KeyProperties.AUTH_DEVICE_CREDENTIAL)
                } else {
                    @Suppress("DEPRECATION")
                    setUserAuthenticationValidityDurationSeconds(LEGACY_SECONDS)
                }
                if (Build.VERSION.SDK_INT >= 28) setIsStrongBoxBacked(strongBox)
                // Unusable while the phone is locked. Available from API 28,
                // used from API 35 as scarab does (KeyVault.kt): reported
                // broken on Android 12-14 and fixed in 15 (secondary source;
                // unmeasured here).
                if (Build.VERSION.SDK_INT >= 35) setUnlockedDeviceRequired(true)
            }
            .build()
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, "AndroidKeyStore")
            .apply { initialize(spec) }
            .generateKeyPair()
    }

    private fun securityLevel(key: PrivateKey): String {
        val info = KeyFactory.getInstance(key.algorithm, "AndroidKeyStore")
            .getKeySpec(key, KeyInfo::class.java)
        if (Build.VERSION.SDK_INT >= 31) {
            return when (info.securityLevel) {
                KeyProperties.SECURITY_LEVEL_STRONGBOX -> "strongbox"
                KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT -> "tee"
                KeyProperties.SECURITY_LEVEL_SOFTWARE -> "software"
                // "in secure hardware" with the kind not reported.
                KeyProperties.SECURITY_LEVEL_UNKNOWN_SECURE -> "tee"
                else -> "unknown"
            }
        }
        @Suppress("DEPRECATION")
        return if (info.isInsideSecureHardware) "tee" else "software"
    }
}
