package me.matsumo.recoder.poc

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat

class StickyAudioPocActivity : ComponentActivity() {
    private lateinit var sessionStatus: TextView
    private var player: MediaPlayer? = null
    private var baselineStatus = ""

    private val permissionRequest = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        updateBaseline("Permission response received")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(content())
        updateBaseline("Ready")
    }

    override fun onResume() {
        super.onResume()
        if (::sessionStatus.isInitialized) updateSession()
    }

    private fun content(): View = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(32, 48, 32, 48)
        addView(TextView(context).apply { text = "Sticky audio restart PoC" })
        sessionStatus = TextView(context).also(::addView)
        addView(TextView(context).apply { text = "Output: ${PocStateStore.root(this@StickyAudioPocActivity)}" })
        addView(Button(context).apply {
            text = "Start"
            setOnClickListener { startFromVisibleUserAction() }
        })
        addView(
            Button(context).apply {
                text = "Stop"
                setOnClickListener {
                    startService(
                        Intent(this@StickyAudioPocActivity, StickyAudioPocService::class.java)
                            .setAction(StickyAudioPocService.ACTION_STOP),
                    )
                    sessionStatus.postDelayed(::updateSession, 500)
                }
            },
        )
        addView(
            Button(context).apply {
                text = "Play latest"
                setOnClickListener { playLatest() }
            },
        )
    }

    override fun onDestroy() {
        player?.release()
        player = null
        super.onDestroy()
    }

    private fun startFromVisibleUserAction() {
        val required = buildList {
            add(Manifest.permission.RECORD_AUDIO)
            if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
        }
        val missing = required.filter { ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isNotEmpty()) {
            permissionRequest.launch(missing.toTypedArray())
            return
        }
        if (!notificationBaseline()) {
            updateBaseline("Notification permission or channel is disabled")
            return
        }
        val intent = Intent(this, StickyAudioPocService::class.java).setAction(StickyAudioPocService.ACTION_START)
        ContextCompat.startForegroundService(this, intent)
        updateBaseline("Start requested by user")
        sessionStatus.postDelayed(::updateSession, 500)
    }

    private fun updateBaseline(prefix: String) {
        createChannel()
        baselineStatus = "$prefix\n${baselineText()}"
        updateSession()
    }

    private fun updateSession() {
        val stored = PocStateStore.read(this).getOrNull()
        val stateText = stored?.let { "Session: ${it.sessionId}, active=${it.active}" } ?: "Session: none"
        sessionStatus.text = "$baselineStatus\n$stateText"
    }

    private fun playLatest() {
        val state = PocStateStore.read(this).getOrNull()
        val latest = state?.sessionDir(this)?.listFiles()?.toList()?.let(::finalizedWavs)
            ?.maxByOrNull { it.lastModified() }
        if (latest == null) {
            updateBaseline("No finalized recording")
            return
        }

        player?.release()
        player = runCatching {
            MediaPlayer.create(this, Uri.fromFile(latest)).apply {
                setOnCompletionListener(::releasePlayer)
                start()
            }
        }.getOrNull()
        updateBaseline(if (player == null) "Playback failed" else "Playing ${latest.name}")
    }

    private fun releasePlayer(completed: MediaPlayer) {
        completed.release()
        if (player === completed) player = null
    }

    private fun baselineText(): String {
        val microphone = ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val notificationPermission = Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        return "microphone=$microphone, notification=$notificationPermission, channel=${notificationBaseline()}"
    }

    private fun notificationBaseline(): Boolean {
        val manager = getSystemService(NotificationManager::class.java)
        val permission = Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        return permission && manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(StickyAudioPocService.CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    private fun createChannel() = getSystemService(NotificationManager::class.java).createNotificationChannel(
        NotificationChannel(
            StickyAudioPocService.CHANNEL_ID,
            "Sticky audio PoC",
            NotificationManager.IMPORTANCE_DEFAULT,
        ),
    )
}
