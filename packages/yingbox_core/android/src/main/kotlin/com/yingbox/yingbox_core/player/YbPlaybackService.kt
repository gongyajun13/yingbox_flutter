package com.yingbox.yingbox_core.player

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.media3.common.ForwardingSimpleBasePlayer
import androidx.media3.common.Player
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture

/** Media3 控制播放页原有的 ExoPlayer，选集仍由 Flutter 队列处理。 */
internal class YbSessionPlayer(
    player: Player,
    private val skip: (Int) -> Unit,
) : ForwardingSimpleBasePlayer(player) {
    private var previous = false
    private var next = false

    fun updateQueue(previous: Boolean, next: Boolean) {
        this.previous = previous
        this.next = next
        invalidateState()
    }

    override fun getState(): State {
        val state = super.getState()
        val commands = state.availableCommands.buildUpon()
            .remove(Player.COMMAND_SEEK_TO_PREVIOUS)
            .remove(Player.COMMAND_SEEK_TO_NEXT)
        if (previous) commands.add(Player.COMMAND_SEEK_TO_PREVIOUS)
        if (next) commands.add(Player.COMMAND_SEEK_TO_NEXT)
        return state.buildUpon().setAvailableCommands(commands.build()).build()
    }

    override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
        when (seekCommand) {
            Player.COMMAND_SEEK_TO_PREVIOUS -> skip(-1)
            Player.COMMAND_SEEK_TO_NEXT -> skip(1)
            else -> return super.handleSeek(mediaItemIndex, positionMs, seekCommand)
        }
        return Futures.immediateVoidFuture()
    }
}

class YbPlaybackService : MediaSessionService() {
    private var session: MediaSession? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        updateSession()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        if (owner == null) stopSelf(startId)
        return START_NOT_STICKY
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

    private fun updateSession() {
        session?.let {
            removeSession(it)
            it.release()
        }
        session = owner?.let { player ->
            val builder = MediaSession.Builder(this, player)
            packageManager.getLaunchIntentForPackage(packageName)?.let { launch ->
                launch.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
                builder.setSessionActivity(
                    PendingIntent.getActivity(this, 0, launch, PendingIntent.FLAG_IMMUTABLE)
                )
            }
            builder.build().also { addSession(it) }
        }
    }

    override fun onDestroy() {
        session?.let {
            removeSession(it)
            it.release()
        }
        session = null
        if (instance === this) instance = null
        super.onDestroy()
    }

    internal companion object {
        private var instance: YbPlaybackService? = null
        private var owner: YbSessionPlayer? = null

        fun attach(context: Context, player: YbSessionPlayer): Boolean {
            if (owner === player) return true
            val previous = owner
            owner = player
            return try {
                context.startService(Intent(context, YbPlaybackService::class.java))
                instance?.updateSession()
                true
            } catch (_: IllegalStateException) {
                owner = previous
                false
            } catch (_: SecurityException) {
                owner = previous
                false
            }
        }

        fun detach(context: Context, player: YbSessionPlayer) {
            if (owner !== player) return
            owner = null
            instance?.updateSession()
            context.stopService(Intent(context, YbPlaybackService::class.java))
        }
    }
}
