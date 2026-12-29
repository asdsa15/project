package com.lifeos.lifeos_app

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Bundle

/**
 * 「分享文本到 LifeOS 音乐」专用透明承接页：
 * 在系统分享面板中显示为「LifeOS 音乐」，接收识曲/短视频 App 分享的歌名文本后，
 * 写入独立 SharedPreferences（不进入收集箱草稿队列），再拉起 MainActivity 直达音乐搜索。
 */
class MusicShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val shared = intent?.getStringExtra(Intent.EXTRA_TEXT)?.toString()
            ?: intent?.clipData?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (!shared.isNullOrBlank()) {
            val prefs = getSharedPreferences(MUSIC_SHARE_PREFS, Context.MODE_PRIVATE)
            prefs.edit()
                .putString(MUSIC_SHARE_TEXT_KEY, shared.trim())
                .putLong(MUSIC_SHARE_TS_KEY, System.currentTimeMillis())
                .commit()
        }
        val launch = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        startActivity(launch)
        finish()
        overridePendingTransition(0, 0)
    }

    companion object {
        const val MUSIC_SHARE_PREFS = "lifeos_music_share"
        const val MUSIC_SHARE_TEXT_KEY = "pending_music_text"
        const val MUSIC_SHARE_TS_KEY = "pending_music_ts"
    }
}
