package org.anoya.vpn

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

class QuickTileService : TileService() {

    private val main = Handler(Looper.getMainLooper())
    private val onStatus: (String) -> Unit = { main.post { refresh() } }

    override fun onStartListening() {
        super.onStartListening()
        TunnelState.addListener(onStatus)
        refresh()
    }

    override fun onStopListening() {
        TunnelState.removeListener(onStatus)
        super.onStopListening()
    }

    override fun onClick() {
        super.onClick()
        when (TunnelState.status) {
            TunnelState.CONNECTED, TunnelState.CONNECTING -> startService(
                Intent(this, MihomoVpnService::class.java)
                    .setAction(MihomoVpnService.ACTION_TILE_STOP))
            else -> connect()
        }
    }

    private fun connect() {
        if (!TunnelFiles.config(this).exists() || VpnService.prepare(this) != null) {
            openApp()
            return
        }
        try {
            startForegroundService(
                Intent(this, MihomoVpnService::class.java)
                    .setAction(MihomoVpnService.ACTION_TILE_START))
        } catch (e: IllegalStateException) {
            openApp()
        }
    }

    @SuppressLint("StartActivityAndCollapseDeprecated")
    private fun openApp() {
        val intent = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(PendingIntent.getActivity(
                this, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }

    private fun refresh() {
        val tile = qsTile ?: return
        val notice = TunnelFiles.notice(this)
        tile.state = when (TunnelState.status) {
            TunnelState.CONNECTED, TunnelState.CONNECTING -> Tile.STATE_ACTIVE
            else -> Tile.STATE_INACTIVE
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle = notice["server"]?.takeIf { it.isNotEmpty() }
                ?: notice["configuration"]?.takeIf { it.isNotEmpty() }
        }
        tile.updateTile()
    }
}
