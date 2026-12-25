package com.relaydrop.relaydrop_client

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * token 等凭证的安全存储（T08 要求 4）。
 *
 * 等效 EncryptedSharedPreferences 的手写实现，避免引入已弃用的
 * androidx.security:security-crypto 依赖：
 * - AES-256-GCM 密钥生成在 AndroidKeyStore 里，密钥材料不出安全硬件/
 *   系统进程，App 只能请系统加解密；
 * - 密文（IV + ciphertext，Base64）存 MODE_PRIVATE 的 SharedPreferences；
 * - AndroidManifest 里 allowBackup=false + dataExtractionRules 全排除，
 *   密文与密钥都不进云备份/设备迁移（密钥本来也导不出来）。
 *
 * 解密失败（密钥被系统失效、数据损坏）时删掉该条目并返回 null，
 * 上层按「未绑定」处理让用户重新绑定，不崩溃、不把坏数据当凭证用。
 * 日志永不打印键值内容。
 */
class SecureKeyValueStore(context: Context) {

    private val prefs: SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    fun read(key: String): String? {
        val stored = prefs.getString(prefKey(key), null) ?: return null
        return try {
            val parts = stored.split(":", limit = 2)
            if (parts.size != 2) throw IllegalStateException("bad format")
            val iv = Base64.decode(parts[0], Base64.NO_WRAP)
            val ciphertext = Base64.decode(parts[1], Base64.NO_WRAP)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                secretKey(),
                GCMParameterSpec(GCM_TAG_BITS, iv),
            )
            // AAD 绑定键名：密文被挪到别的键下也解不开。
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            String(cipher.doFinal(ciphertext), Charsets.UTF_8)
        } catch (e: Exception) {
            // 密钥失效/密文损坏：清掉坏条目，视为没有存过。
            prefs.edit().remove(prefKey(key)).apply()
            null
        }
    }

    @Synchronized
    fun write(key: String, value: String) {
        val stored = try {
            encrypt(key, value)
        } catch (e: Exception) {
            // 密钥被系统永久失效（如锁屏凭据变更触发）时，
            // 删掉旧密钥重试一次；旧密文随之作废，上层按未绑定处理，
            // 不能让写入从此永远失败。
            deleteKeyAlias()
            encrypt(key, value)
        }
        // commit 而非 apply：绑定成功后进程立刻被杀也不能丢 token。
        check(prefs.edit().putString(prefKey(key), stored).commit()) {
            "secure storage write failed"
        }
    }

    @Synchronized
    fun delete(key: String) {
        prefs.edit().remove(prefKey(key)).commit()
    }

    private fun encrypt(key: String, value: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" +
            Base64.encodeToString(ciphertext, Base64.NO_WRAP)
    }

    private fun deleteKeyAlias() {
        try {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            if (keyStore.containsAlias(KEY_ALIAS)) keyStore.deleteEntry(KEY_ALIAS)
            // 旧密文全部作废，避免新密钥下解出乱码被当凭证。
            prefs.edit().clear().commit()
        } catch (_: Exception) {
            // 删不掉就让上层拿到原始写入异常，不掩盖。
        }
    }

    private fun prefKey(key: String): String = "v1_$key"

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (keyStore.getEntry(KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.let {
            return it.secretKey
        }
        val generator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE,
        )
        generator.init(
            KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                // 不绑定生物识别/锁屏凭据：换锁屏方式不应让 token 失效；
                // 安全性来自 Keystore + 应用私有目录 + 不进备份。
                .build(),
        )
        return generator.generateKey()
    }

    private companion object {
        const val PREFS_NAME = "relaydrop_secure"
        const val KEY_ALIAS = "relaydrop_secure_storage"
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val GCM_TAG_BITS = 128
    }
}
