package me.matsumo.recoder.poc

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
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
    private lateinit var protocolStatus: TextView
    private lateinit var sessionStatus: TextView
    private lateinit var startButton: Button
    private var protocol: PocProtocol? = null
    private var baselineStatus = ""

    private val permissionRequest = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        updateBaseline("Permission response received")
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        protocol = readProtocol()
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
        protocolStatus = TextView(context).also(::addView)
        sessionStatus = TextView(context).also(::addView)
        addView(TextView(context).apply { text = "Output: ${PocStateStore.root(this@StickyAudioPocActivity)}" })
        startButton = Button(context).apply {
            text = "Start"
            setOnClickListener { startFromVisibleUserAction() }
        }.also(::addView)
        addView(
            Button(context).apply {
                text = "Stop"
                setOnClickListener {
                    startService(
                        Intent(this@StickyAudioPocActivity, StickyAudioPocService::class.java)
                            .setAction(StickyAudioPocService.ACTION_STOP),
                    )
                }
            },
        )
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
        val frozen = protocol ?: return
        val intent = Intent(this, StickyAudioPocService::class.java).setAction(StickyAudioPocService.ACTION_START)
        frozen.normalized().lineSequence().filter(String::isNotEmpty).forEach { line ->
            val (key, value) = line.split('=', limit = 2)
            intent.putExtra(key, value)
        }
        ContextCompat.startForegroundService(this, intent)
        updateBaseline("Start requested by user")
        sessionStatus.postDelayed(::updateSession, 500)
    }

    private fun updateBaseline(prefix: String) {
        createChannel()
        val frozen = protocol
        protocolStatus.text = if (frozen == null) {
            "Protocol invalid: exact typed extras are required"
        } else {
            "Protocol hash: ${frozen.sha256()}\n${frozen.normalized()}"
        }
        startButton.isEnabled = frozen != null
        baselineStatus = "$prefix\n${baselineText()}"
        updateSession()
    }

    private fun updateSession() {
        val stored = PocStateStore.read(this).getOrNull()
        val stateText = stored?.let { "Session: ${it.sessionId}, active=${it.active}" } ?: "Session: none"
        sessionStatus.text = "$baselineStatus\n$stateText"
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

    private fun readProtocol(): PocProtocol? {
        val extras = intent.extras ?: return null
        if (extras.keySet() != PocProtocol.keys) return null
        val values = PocProtocol.keys.associateWith { key -> extras.getString(key).orEmpty() }
        return PocProtocol.parse(values).getOrNull()
    }
}
